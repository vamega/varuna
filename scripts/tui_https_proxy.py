#!/usr/bin/env python3
"""Minimal HTTPS reverse proxy for varuna-tui tests.

Terminates TLS with a test certificate and forwards requests to a Varuna
daemon's HTTP WebAPI, optionally under a path prefix. It can listen on several
loopback addresses so the tests can check certificate name verification.

Usage:
    python3 scripts/tui_https_proxy.py --port 8443 \
        --backend 127.0.0.1:8080 --prefix /varuna \
        --cert testdata/tls/test-leaf.pem --key testdata/tls/test-leaf-key.pem
"""

import argparse
import http.client
import ssl
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOP_BY_HOP = {
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailer",
    "transfer-encoding",
    "upgrade",
}


class ProxyHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    backend = ("127.0.0.1", 8080)
    prefix = ""
    request_log = ""

    def do_GET(self):
        self._forward()

    def do_POST(self):
        self._forward()

    def do_HEAD(self):
        self._forward()

    def do_PUT(self):
        self._forward()

    def do_DELETE(self):
        self._forward()

    def handle(self):
        # One request per connection keeps a TLS handshake failure from turning
        # into a read of the next request on the same socket.
        self.close_connection = True
        self.handle_one_request()

    def _forward(self):
        if self.prefix:
            if self.path == self.prefix:
                path = "/"
            elif self.path.startswith(self.prefix + "/"):
                path = self.path[len(self.prefix):]
            else:
                self.send_error(404, "missing path prefix")
                self.close_connection = True
                return
        else:
            path = self.path

        if self.request_log:
            with open(self.request_log, "a", encoding="utf-8") as f:
                f.write(f"REQ {self.command} {self.path}\n")
        print(f"REQ {self.command} {self.path}", file=sys.stderr, flush=True)

        try:
            length = int(self.headers.get("Content-Length", "0") or "0")
        except ValueError:
            self.send_error(400, "bad content length")
            self.close_connection = True
            return
        body = self.rfile.read(length) if length > 0 else None

        headers = {}
        for name, value in self.headers.items():
            lower = name.lower()
            if lower in HOP_BY_HOP or lower in ("host", "content-length", "accept-encoding"):
                continue
            headers[name] = value

        conn = http.client.HTTPConnection(self.backend[0], self.backend[1], timeout=30)
        try:
            conn.request(self.command, path, body=body, headers=headers)
            response = conn.getresponse()
            data = response.read()
            self.send_response(response.status, response.reason)
            for name, value in response.getheaders():
                lower = name.lower()
                if lower in HOP_BY_HOP or lower in ("content-length", "server", "date"):
                    continue
                self.send_header(name, value)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Connection", "close")
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(data)
        except OSError as exc:
            print(f"BACKEND_ERROR {type(exc).__name__}: {exc}", file=sys.stderr, flush=True)
            self.send_error(502, "backend request failed")
        finally:
            conn.close()
            self.close_connection = True

    def log_message(self, format, *args):
        # Keep the test logs focused on explicit REQ and TLS_ERROR lines.
        pass


class TLSHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True

    def get_request(self):
        sock, addr = super().get_request()
        try:
            tls_sock = self.ssl_context.wrap_socket(sock, server_side=True)
            return tls_sock, addr
        except Exception as exc:
            sock.close()
            print(f"TLS_ERROR {type(exc).__name__}: {exc}", file=sys.stderr, flush=True)
            raise

    def handle_error(self, request, client_address):
        # Client-side TLS rejections and closed connections are expected.
        pass


def main():
    parser = argparse.ArgumentParser(description="HTTPS reverse proxy for varuna-tui tests")
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--bind", action="append", default=None)
    parser.add_argument("--backend", required=True, help="host:port of the HTTP daemon")
    parser.add_argument("--prefix", default="")
    parser.add_argument("--cert", required=True)
    parser.add_argument("--key", required=True)
    parser.add_argument("--request-log", default="")
    args = parser.parse_args()

    backend_host, backend_port = args.backend.rsplit(":", 1)
    ProxyHandler.backend = (backend_host, int(backend_port))
    ProxyHandler.prefix = args.prefix.rstrip("/")
    ProxyHandler.request_log = args.request_log

    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain(certfile=args.cert, keyfile=args.key)

    binds = args.bind or ["127.0.0.1"]
    servers = []
    for bind in binds:
        server = TLSHTTPServer((bind, args.port), ProxyHandler)
        server.ssl_context = context
        servers.append(server)
    print(f"tui https proxy: {', '.join(binds)}:{args.port} -> {args.backend}", flush=True)
    for server in servers[1:]:
        threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        servers[0].serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        for server in servers:
            server.server_close()


if __name__ == "__main__":
    main()
