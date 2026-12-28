const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const fs = @import("fs_compat");
const log = @import("logging").scoped(.tls);
const printReport = @import("logging").report;

/// TLS client using BoringSSL memory BIOs.
///
/// BoringSSL never touches sockets directly. Instead:
/// - Received ciphertext (from io_uring recv) is fed into the read BIO
/// - BoringSSL processes TLS records, producing plaintext and outbound ciphertext
/// - Outbound ciphertext is extracted from the write BIO and sent via io_uring send
///
/// This keeps all network I/O on io_uring while BoringSSL handles crypto/protocol.
pub const TlsStream = if (build_options.tls_backend != .none)
    TlsStreamImpl
else
    TlsStreamStub;

pub const TrustStore = TlsStream.Trust;

pub const TlsHandshakeResult = enum {
    complete,
    want_read,
    want_write,
};

pub const TlsStreamError = error{
    TlsInitFailed,
    TlsSslFailed,
    TlsHandshakeFailed,
    TlsReadFailed,
    TlsWriteFailed,
    TlsBioWriteFailed,
    TlsNotAvailable,
    TlsCertVerifyFailed,
    CertificateLoadFailed,
};

/// Stub for builds without TLS support.
const TlsStreamStub = struct {
    pub fn init(_: std.mem.Allocator, _: []const u8) TlsStreamError!TlsStreamStub {
        return error.TlsNotAvailable;
    }
    pub fn initWithCaFile(_: std.mem.Allocator, _: []const u8, _: []const u8) TlsStreamError!TlsStreamStub {
        return error.TlsNotAvailable;
    }
    pub const Trust = struct {
        pub fn init(_: std.mem.Allocator) TlsStreamError!Trust {
            return error.TlsNotAvailable;
        }
        pub fn initWithCaFile(_: std.mem.Allocator, _: []const u8) TlsStreamError!Trust {
            return error.TlsNotAvailable;
        }
        pub fn deinit(_: Trust) void {}
        pub fn verified_stream(_: Trust, _: []const u8) TlsStreamError!TlsStreamStub {
            return error.TlsNotAvailable;
        }
    };
    pub fn read_plaintext_or_eof(_: *TlsStreamStub, _: []u8) TlsStreamError!?usize {
        return error.TlsNotAvailable;
    }
    pub fn deinit(_: *TlsStreamStub) void {}
    pub fn feedRecv(_: *TlsStreamStub, _: []const u8) TlsStreamError!void {
        return error.TlsNotAvailable;
    }
    pub fn readPlaintext(_: *TlsStreamStub, _: []u8) TlsStreamError!usize {
        return error.TlsNotAvailable;
    }
    pub fn writePlaintext(_: *TlsStreamStub, _: []const u8) TlsStreamError!usize {
        return error.TlsNotAvailable;
    }
    pub fn pendingSend(_: *TlsStreamStub, _: []u8) TlsStreamError!usize {
        return 0;
    }
    pub fn doHandshake(_: *TlsStreamStub) TlsStreamError!HandshakeResult {
        return error.TlsNotAvailable;
    }

    pub const HandshakeResult = TlsHandshakeResult;
};

/// Full TLS implementation backed by BoringSSL.
const TlsStreamImpl = struct {
    const ssl_c = struct {
        pub const SSL_CTX = opaque {};
        pub const SSL = opaque {};
        pub const BIO = opaque {};
        pub const BIO_METHOD = opaque {};
        pub const SSL_METHOD = opaque {};

        pub const SSL_VERIFY_PEER: c_int = 0x01;
        pub const SSL_ERROR_WANT_READ: c_int = 2;
        pub const SSL_ERROR_WANT_WRITE: c_int = 3;
        pub const SSL_ERROR_ZERO_RETURN: c_int = 6;
        pub const X509_V_OK: c_long = 0;

        pub extern "c" fn TLS_method() ?*const SSL_METHOD;
        pub extern "c" fn SSL_CTX_new(method: ?*const SSL_METHOD) ?*SSL_CTX;
        pub extern "c" fn SSL_CTX_free(ctx: *SSL_CTX) void;
        pub extern "c" fn SSL_CTX_set_default_verify_paths(ctx: *SSL_CTX) c_int;
        pub extern "c" fn SSL_CTX_load_verify_locations(ctx: *SSL_CTX, cafile: ?[*:0]const u8, capath: ?[*:0]const u8) c_int;
        pub extern "c" fn SSL_CTX_set_verify(ctx: *SSL_CTX, mode: c_int, callback: ?*const anyopaque) void;
        pub extern "c" fn SSL_new(ctx: *SSL_CTX) ?*SSL;
        pub extern "c" fn SSL_free(ssl: *SSL) void;
        pub extern "c" fn SSL_set1_host(ssl: *SSL, hostname: [*:0]const u8) c_int;
        pub extern "c" fn SSL_get0_param(ssl: *SSL) *anyopaque;
        pub extern "c" fn X509_VERIFY_PARAM_set1_ip_asc(param: *anyopaque, address: [*:0]const u8) c_int;
        pub extern "c" fn SSL_set_connect_state(ssl: *SSL) void;
        pub extern "c" fn SSL_set_tlsext_host_name(ssl: *SSL, name: [*:0]const u8) c_int;
        pub extern "c" fn BIO_s_mem() ?*const BIO_METHOD;
        pub extern "c" fn BIO_new(method: ?*const BIO_METHOD) ?*BIO;
        pub extern "c" fn BIO_free(bio: *BIO) c_int;
        pub extern "c" fn SSL_set_bio(ssl: *SSL, rbio: *BIO, wbio: *BIO) void;
        pub extern "c" fn BIO_write(bio: *BIO, data: *const anyopaque, len: c_int) c_int;
        pub extern "c" fn SSL_do_handshake(ssl: *SSL) c_int;
        pub extern "c" fn SSL_get_error(ssl: *const SSL, ret_code: c_int) c_int;
        pub extern "c" fn SSL_get_verify_result(ssl: *const SSL) c_long;
        pub extern "c" fn ERR_peek_error() u32;
        pub extern "c" fn ERR_reason_error_string(packed_error: u32) ?[*:0]const u8;
        pub extern "c" fn SSL_read(ssl: *SSL, buf: *anyopaque, num: c_int) c_int;
        pub extern "c" fn SSL_write(ssl: *SSL, buf: *const anyopaque, num: c_int) c_int;
        pub extern "c" fn BIO_ctrl_pending(bio: *const BIO) usize;
        pub extern "c" fn BIO_read(bio: *BIO, data: *anyopaque, len: c_int) c_int;
    };

    ssl: *ssl_c.SSL,
    /// Read BIO: we write received ciphertext here, BoringSSL reads from it.
    internal_bio: *ssl_c.BIO,
    /// Write BIO: BoringSSL writes ciphertext here, we read from it to send.
    network_bio: *ssl_c.BIO,

    pub const HandshakeResult = TlsHandshakeResult;

    pub const Error = TlsStreamError;

    /// Preload CA certificates before serving asynchronous requests.
    pub const Trust = struct {
        ctx: *ssl_c.SSL_CTX,

        pub fn init(allocator: std.mem.Allocator) (Error || error{OutOfMemory})!Trust {
            return init_with_paths(allocator, false, null);
        }

        /// Trust the default roots and the CA bundle in `ca_file`.
        pub fn initWithCaFile(allocator: std.mem.Allocator, ca_file: []const u8) (Error || error{OutOfMemory})!Trust {
            return init_with_paths(allocator, true, ca_file);
        }

        fn init_with_paths(allocator: std.mem.Allocator, use_default_paths: bool, ca_file: ?[]const u8) (Error || error{OutOfMemory})!Trust {
            const ctx = ssl_c.SSL_CTX_new(ssl_c.TLS_method()) orelse return error.TlsInitFailed;
            errdefer ssl_c.SSL_CTX_free(ctx);
            if (!(try loadVerifyPaths(allocator, ctx, use_default_paths, ca_file))) return error.TlsInitFailed;
            ssl_c.SSL_CTX_set_verify(ctx, ssl_c.SSL_VERIFY_PEER, null);
            return .{ .ctx = ctx };
        }

        pub fn deinit(self: Trust) void {
            ssl_c.SSL_CTX_free(self.ctx);
        }

        pub fn verified_stream(self: Trust, identity: []const u8) Error!TlsStreamImpl {
            return init_on_context(self.ctx, identity);
        }
    };

    /// Create a new TLS client stream. The server must have a certificate for
    /// `hostname`, which may be an IP address.
    pub fn init(allocator: std.mem.Allocator, hostname: []const u8) (Error || error{OutOfMemory})!TlsStreamImpl {
        const trust = try Trust.init_with_paths(allocator, true, null);
        defer trust.deinit();
        return init_on_context(trust.ctx, hostname);
    }

    /// Create a new TLS client stream that also trusts the CA bundle in
    /// `ca_file`. Certificate and host name verification stay enabled.
    pub fn initWithCaFile(allocator: std.mem.Allocator, hostname: []const u8, ca_file: []const u8) (Error || error{OutOfMemory})!TlsStreamImpl {
        const trust = try Trust.init_with_paths(allocator, true, ca_file);
        defer trust.deinit();
        return init_on_context(trust.ctx, hostname);
    }

    fn init_on_context(ctx: *ssl_c.SSL_CTX, hostname: []const u8) Error!TlsStreamImpl {
        const ssl = ssl_c.SSL_new(ctx) orelse
            return error.TlsSslFailed;
        errdefer ssl_c.SSL_free(ssl);

        ssl_c.SSL_set_connect_state(ssl);

        // Set SNI hostname -- BoringSSL needs a null-terminated string without embedded NULs.
        var hostname_buf: [253:0]u8 = undefined;
        if (hostname.len == 0 or hostname.len > 253 or std.mem.indexOfScalar(u8, hostname, 0) != null)
            return error.TlsInitFailed;
        @memcpy(hostname_buf[0..hostname.len], hostname);
        hostname_buf[hostname.len] = 0;

        const identity = hostname_buf[0..hostname.len :0].ptr;
        const numeric = if (@import("net_compat").Address.parseIp(hostname, 0)) |_| true else |_| false;
        if (numeric) {
            if (ssl_c.X509_VERIFY_PARAM_set1_ip_asc(ssl_c.SSL_get0_param(ssl), identity) != 1)
                return error.TlsInitFailed;
        } else {
            if (ssl_c.SSL_set_tlsext_host_name(ssl, identity) != 1) return error.TlsInitFailed;
            if (ssl_c.SSL_set1_host(ssl, identity) != 1) return error.TlsInitFailed;
        }

        const internal_bio = ssl_c.BIO_new(ssl_c.BIO_s_mem()) orelse
            return error.TlsInitFailed;
        errdefer _ = ssl_c.BIO_free(internal_bio);

        const network_bio = ssl_c.BIO_new(ssl_c.BIO_s_mem()) orelse
            return error.TlsInitFailed;
        errdefer _ = ssl_c.BIO_free(network_bio);

        // SSL_set_bio takes ownership of both memory BIOs.
        ssl_c.SSL_set_bio(ssl, internal_bio, network_bio);

        return .{
            .ssl = ssl,
            .internal_bio = internal_bio,
            .network_bio = network_bio,
        };
    }

    fn loadVerifyPaths(
        allocator: std.mem.Allocator,
        ctx: *ssl_c.SSL_CTX,
        use_default_paths: bool,
        ca_file: ?[]const u8,
    ) error{ OutOfMemory, CertificateLoadFailed }!bool {
        var loaded = use_default_paths and ssl_c.SSL_CTX_set_default_verify_paths(ctx) == 1;

        const env_names = [_][]const u8{
            "SSL_CERT_FILE",
            "NIX_SSL_CERT_FILE",
        };
        for (env_names) |name| {
            const value = getEnvVarOwned(allocator, name) catch |err| switch (err) {
                error.EnvironmentVariableNotFound => continue,
                error.OutOfMemory => return error.OutOfMemory,
            };
            defer allocator.free(value);
            loaded = loadVerifyFile(ctx, value) or loaded;
        }

        const common_files = [_][]const u8{
            "/etc/ssl/certs/ca-certificates.crt",
            "/etc/pki/tls/certs/ca-bundle.crt",
            "/etc/ssl/cert.pem",
        };
        for (common_files) |path| {
            loaded = loadVerifyFile(ctx, path) or loaded;
        }

        if (ca_file) |path| {
            if (!loadVerifyFile(ctx, path)) return error.CertificateLoadFailed;
            loaded = true;
        }

        return loaded;
    }

    fn loadVerifyFile(ctx: *ssl_c.SSL_CTX, path: []const u8) bool {
        if (path.len == 0 or path.len >= fs.max_path_bytes) return false;
        var path_buf: [fs.max_path_bytes:0]u8 = undefined;
        @memcpy(path_buf[0..path.len], path);
        path_buf[path.len] = 0;
        return ssl_c.SSL_CTX_load_verify_locations(ctx, path_buf[0..path.len :0].ptr, null) == 1;
    }

    pub fn deinit(self: *TlsStreamImpl) void {
        // SSL_free frees both BIOs that were set via SSL_set_bio.
        ssl_c.SSL_free(self.ssl);
    }

    /// Feed received ciphertext from the network into BoringSSL.
    /// Call this after io_uring recv returns data.
    pub fn feedRecv(self: *TlsStreamImpl, data: []const u8) Error!void {
        var written: usize = 0;
        while (written < data.len) {
            const remaining = data.len - written;
            const chunk: c_int = @intCast(@min(remaining, std.math.maxInt(c_int)));
            const n = ssl_c.BIO_write(self.internal_bio, data.ptr + written, chunk);
            if (n <= 0) return error.TlsBioWriteFailed;
            written += @intCast(n);
        }
    }

    /// Drive the TLS handshake state machine.
    /// Returns .complete when the handshake is finished.
    /// Returns .want_read when more ciphertext is needed (call feedRecv then retry).
    /// Returns .want_write when outbound ciphertext is ready (call pendingSend).
    pub fn doHandshake(self: *TlsStreamImpl) Error!HandshakeResult {
        const ret = ssl_c.SSL_do_handshake(self.ssl);
        if (ret == 1) return .complete;

        const err = ssl_c.SSL_get_error(self.ssl, ret);
        return switch (err) {
            ssl_c.SSL_ERROR_WANT_READ => .want_read,
            ssl_c.SSL_ERROR_WANT_WRITE => .want_write,
            else => {
                const verify_result = ssl_c.SSL_get_verify_result(self.ssl);
                if (verify_result != ssl_c.X509_V_OK) {
                    return error.TlsCertVerifyFailed;
                }
                const err_code = ssl_c.ERR_peek_error();
                const reason_ptr = ssl_c.ERR_reason_error_string(err_code);
                const reason = if (reason_ptr) |ptr| std.mem.span(ptr) else "unknown";
                log.warn("TLS handshake failed", .{ .ssl_error = err, .verify = verify_result, .code = err_code, .reason = reason });
                return error.TlsHandshakeFailed;
            },
        };
    }

    /// Read decrypted plaintext from BoringSSL.
    /// Returns the number of bytes read, or 0 if no plaintext is available yet.
    pub fn readPlaintext(self: *TlsStreamImpl, buf: []u8) Error!usize {
        return (try self.read_plaintext_or_eof(buf)) orelse 0;
    }

    pub fn read_plaintext_or_eof(self: *TlsStreamImpl, buf: []u8) Error!?usize {
        const n = ssl_c.SSL_read(self.ssl, buf.ptr, @intCast(@min(buf.len, std.math.maxInt(c_int))));
        if (n > 0) return @as(usize, @intCast(n));

        const err = ssl_c.SSL_get_error(self.ssl, n);
        return switch (err) {
            ssl_c.SSL_ERROR_WANT_READ, ssl_c.SSL_ERROR_WANT_WRITE => 0,
            ssl_c.SSL_ERROR_ZERO_RETURN => null,
            else => error.TlsReadFailed,
        };
    }

    /// Encrypt plaintext data for sending. Returns number of bytes consumed.
    /// After calling this, use pendingSend() to get the ciphertext to send.
    pub fn writePlaintext(self: *TlsStreamImpl, data: []const u8) Error!usize {
        const n = ssl_c.SSL_write(self.ssl, data.ptr, @intCast(@min(data.len, std.math.maxInt(c_int))));
        if (n > 0) return @intCast(n);

        const err = ssl_c.SSL_get_error(self.ssl, n);
        return switch (err) {
            ssl_c.SSL_ERROR_WANT_READ, ssl_c.SSL_ERROR_WANT_WRITE => 0,
            else => error.TlsWriteFailed,
        };
    }

    /// Extract pending outbound ciphertext that needs to be sent via io_uring.
    /// Returns the number of bytes written to buf, or 0 if nothing is pending.
    pub fn pendingSend(self: *TlsStreamImpl, buf: []u8) Error!usize {
        const pending = ssl_c.BIO_ctrl_pending(self.network_bio);
        if (pending == 0) return 0;

        const to_read: c_int = @intCast(@min(buf.len, @min(pending, std.math.maxInt(c_int))));
        const n = ssl_c.BIO_read(self.network_bio, buf.ptr, to_read);
        if (n <= 0) return 0;
        return @intCast(n);
    }
};

fn getEnvVarOwned(allocator: std.mem.Allocator, name: []const u8) error{ OutOfMemory, EnvironmentVariableNotFound }![]u8 {
    const environ: std.process.Environ = switch (builtin.os.tag) {
        .windows, .wasi => .{ .block = .global },
        else => .{ .block = .{ .slice = std.mem.span(std.c.environ) } },
    };
    return environ.getAlloc(allocator, name) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.EnvironmentVariableMissing => error.EnvironmentVariableNotFound,
        else => error.EnvironmentVariableNotFound,
    };
}

// ── Tests ─────────────────────────────────────────────────

test "TlsStream init and deinit with boringssl" {
    if (build_options.tls_backend == .none) return error.SkipZigTest;

    var stream = TlsStream.init(std.testing.allocator, "example.com") catch |err| {
        // If system CA certs are not available, skip
        if (err == error.TlsInitFailed) return error.SkipZigTest;
        return err;
    };
    defer stream.deinit();

    // After init, the handshake hasn't started yet. Drive it once --
    // it should want_write (ClientHello needs to be sent).
    const result = try stream.doHandshake();
    try std.testing.expect(result == .want_write or result == .want_read);
}

test "TlsStream produces ClientHello on handshake" {
    if (build_options.tls_backend == .none) return error.SkipZigTest;

    var stream = TlsStream.init(std.testing.allocator, "example.com") catch |err| {
        if (err == error.TlsInitFailed) return error.SkipZigTest;
        return err;
    };
    defer stream.deinit();

    // Drive handshake to generate ClientHello
    _ = try stream.doHandshake();

    // There should be pending ciphertext (the ClientHello)
    var buf: [4096]u8 = undefined;
    const n = try stream.pendingSend(&buf);
    try std.testing.expect(n > 0);

    // TLS record header: content type 0x16 (handshake), version 0x03 0x01 or 0x03 0x03
    try std.testing.expectEqual(@as(u8, 0x16), buf[0]);
    try std.testing.expectEqual(@as(u8, 0x03), buf[1]);
}

test "TlsStream feedRecv with garbage returns no plaintext" {
    if (build_options.tls_backend == .none) return error.SkipZigTest;

    var stream = TlsStream.init(std.testing.allocator, "example.com") catch |err| {
        if (err == error.TlsInitFailed) return error.SkipZigTest;
        return err;
    };
    defer stream.deinit();

    // Generate ClientHello first
    _ = try stream.doHandshake();
    var send_buf: [4096]u8 = undefined;
    _ = try stream.pendingSend(&send_buf);

    // Feed garbage data as if it were a server response
    const garbage = [_]u8{ 0x17, 0x03, 0x03, 0x00, 0x05, 0xaa, 0xbb, 0xcc, 0xdd, 0xee };
    try stream.feedRecv(&garbage);

    // Trying to continue handshake with garbage should fail
    const result = stream.doHandshake();
    // Either an error or want_read (BoringSSL may buffer partial records)
    if (result) |r| {
        try std.testing.expect(r == .want_read);
    } else |_| {
        // Expected: handshake fails with garbage input
    }
}

// Valid until 2120. The leaf is for `a.test`, 127.0.0.1 and ::1.
const test_ca_pem =
    \\-----BEGIN CERTIFICATE-----
    \\MIIBmTCCAT+gAwIBAgIUci5bNIbk9lEd2c32NgoU6X2H5jowCgYIKoZIzj0EAwIw
    \\GTEXMBUGA1UEAwwOdmFydW5hIHRlc3QgQ0EwIBcNMjAwMTAxMDAwMDAwWhgPMjEy
    \\MDAxMDEwMDAwMDBaMBkxFzAVBgNVBAMMDnZhcnVuYSB0ZXN0IENBMFkwEwYHKoZI
    \\zj0CAQYIKoZIzj0DAQcDQgAEe7PETxO6SC9Fmn3xtI4ybe+ecHEEBr/exAZJwuol
    \\u62hn6BILe158R+uxaaKwudRGd5BsTdhfXf5CbGnDtFJKaNjMGEwHQYDVR0OBBYE
    \\FCh8POvMUjCES/c61YVrojPRKHW7MB8GA1UdIwQYMBaAFCh8POvMUjCES/c61YVr
    \\ojPRKHW7MA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQDAgIEMAoGCCqGSM49
    \\BAMCA0gAMEUCIQDaNgZIw9YRq9e0zfc9a8cxmFsC7DSqSx2za90AOfyXHQIgdsVs
    \\FpshQnEa5w2X/IQyZqHCiGbTj/l1ZxSNc1OwKgg=
    \\-----END CERTIFICATE-----
;
const test_leaf_pem =
    \\-----BEGIN CERTIFICATE-----
    \\MIIBpDCCAUqgAwIBAgIBAjAKBggqhkjOPQQDAjAZMRcwFQYDVQQDDA52YXJ1bmEg
    \\dGVzdCBDQTAgFw0yMDAxMDEwMDAwMDBaGA8yMTIwMDEwMTAwMDAwMFowFjEUMBIG
    \\A1UEAwwLdW51c2VkLnRlc3QwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAASc20Ds
    \\VuHuhihqBL6TAXvWnsEBji2fu/ZnH0Oi++U1ziRBI/PbN2Zg3oCTG12UHHzxe2Dp
    \\jfkP/WDZ3DyNQRnlo4GDMIGAMCkGA1UdEQQiMCCCBmEudGVzdIcEfwAAAYcQAAAA
    \\AAAAAAAAAAAAAAAAATATBgNVHSUEDDAKBggrBgEFBQcDATAdBgNVHQ4EFgQUNBAW
    \\u8H6W2ZNaZKQT5WBSZIFpNUwHwYDVR0jBBgwFoAUKHw868xSMIRL9zrVhWuiM9Eo
    \\dbswCgYIKoZIzj0EAwIDSAAwRQIhAOu1QTZDtq1wOMuxfWpk6vpkAPRi+zxSCot5
    \\cZi2g35QAiB6nIMeg7VRYY8QXYI6sz4DwJ5OUzzXRTho1sHTb04O6Q==
    \\-----END CERTIFICATE-----
;
const test_leaf_key_pem =
    \\-----BEGIN PRIVATE KEY-----
    \\MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgxBEAmGRyTM3UdMxC
    \\eyqQK58hFBWCnmHQKXui6omjOFqhRANCAASc20DsVuHuhihqBL6TAXvWnsEBji2f
    \\u/ZnH0Oi++U1ziRBI/PbN2Zg3oCTG12UHHzxe2DpjfkP/WDZ3DyNQRnl
    \\-----END PRIVATE KEY-----
;

/// A server in memory for the certificate above, and a client that trusts its CA.
const TestServer = struct {
    const ssl_c = TlsStreamImpl.ssl_c;
    const X509 = opaque {};
    const PrivateKey = opaque {};

    extern "c" fn BIO_new_mem_buf(data: *const anyopaque, len: isize) ?*ssl_c.BIO;
    extern "c" fn PEM_read_bio_X509(bio: *ssl_c.BIO, out: ?*anyopaque, password: ?*const anyopaque, context: ?*anyopaque) ?*X509;
    extern "c" fn PEM_read_bio_PrivateKey(bio: *ssl_c.BIO, out: ?*anyopaque, password: ?*const anyopaque, context: ?*anyopaque) ?*PrivateKey;
    extern "c" fn X509_free(cert: *X509) void;
    extern "c" fn EVP_PKEY_free(key: *PrivateKey) void;
    extern "c" fn X509_STORE_add_cert(store: *anyopaque, cert: *X509) c_int;
    extern "c" fn SSL_CTX_get_cert_store(ctx: *ssl_c.SSL_CTX) *anyopaque;
    extern "c" fn SSL_CTX_use_certificate(ctx: *ssl_c.SSL_CTX, cert: *X509) c_int;
    extern "c" fn SSL_CTX_use_PrivateKey(ctx: *ssl_c.SSL_CTX, key: *PrivateKey) c_int;
    extern "c" fn SSL_set_accept_state(ssl: *ssl_c.SSL) void;

    server: *ssl_c.SSL_CTX,
    client: *ssl_c.SSL_CTX,

    fn init() !TestServer {
        const server = ssl_c.SSL_CTX_new(ssl_c.TLS_method()) orelse return error.TlsInitFailed;
        errdefer ssl_c.SSL_CTX_free(server);
        const client = ssl_c.SSL_CTX_new(ssl_c.TLS_method()) orelse return error.TlsInitFailed;
        errdefer ssl_c.SSL_CTX_free(client);

        const ca = try readCertificate(test_ca_pem);
        defer X509_free(ca);
        try std.testing.expectEqual(1, X509_STORE_add_cert(SSL_CTX_get_cert_store(client), ca));
        ssl_c.SSL_CTX_set_verify(client, ssl_c.SSL_VERIFY_PEER, null);

        const leaf = try readCertificate(test_leaf_pem);
        defer X509_free(leaf);
        try std.testing.expectEqual(1, SSL_CTX_use_certificate(server, leaf));
        const bio = BIO_new_mem_buf(test_leaf_key_pem, test_leaf_key_pem.len) orelse return error.TlsInitFailed;
        defer _ = ssl_c.BIO_free(bio);
        const key = PEM_read_bio_PrivateKey(bio, null, null, null) orelse return error.TlsInitFailed;
        defer EVP_PKEY_free(key);
        try std.testing.expectEqual(1, SSL_CTX_use_PrivateKey(server, key));
        return .{ .server = server, .client = client };
    }

    fn deinit(self: TestServer) void {
        ssl_c.SSL_CTX_free(self.server);
        ssl_c.SSL_CTX_free(self.client);
    }

    fn readCertificate(pem: [:0]const u8) !*X509 {
        const bio = BIO_new_mem_buf(pem.ptr, @intCast(pem.len)) orelse return error.TlsInitFailed;
        defer _ = ssl_c.BIO_free(bio);
        return PEM_read_bio_X509(bio, null, null, null) orelse error.TlsInitFailed;
    }

    /// What the client thinks of the server when it asked for `hostname`.
    fn handshake(self: TestServer, hostname: []const u8) !void {
        return self.handshakeOn(self.client, hostname);
    }

    fn handshakeOn(self: TestServer, client_ctx: *ssl_c.SSL_CTX, hostname: []const u8) !void {
        var client = try TlsStreamImpl.init_on_context(client_ctx, hostname);
        defer client.deinit();
        var server = try TlsStreamImpl.init_on_context(self.server, "unused");
        defer server.deinit();
        SSL_set_accept_state(server.ssl);
        for (0..8) |_| {
            const result = try client.doHandshake();
            try pump(&client, &server);
            if (result == .complete) return;
            _ = try server.doHandshake();
            try pump(&server, &client);
        }
        return error.HandshakeStalled;
    }

    fn pump(from: *TlsStreamImpl, to: *TlsStreamImpl) !void {
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = try from.pendingSend(&buf);
            if (n == 0) return;
            try to.feedRecv(buf[0..n]);
        }
    }
};

test "a server must have a certificate for the name or address in the URL" {
    if (build_options.tls_backend == .none) return error.SkipZigTest;
    const server = try TestServer.init();
    defer server.deinit();
    for ([_][]const u8{ "a.test", "A.TEST", "127.0.0.1", "::1" }) |name| {
        errdefer printReport("rejected: {s}\n", .{name});
        try server.handshake(name);
    }
    for ([_][]const u8{ "b.test", "sub.a.test", "unused.test", "127.0.0.2", "::2" }) |name| {
        errdefer printReport("accepted: {s}\n", .{name});
        try std.testing.expectError(error.TlsCertVerifyFailed, server.handshake(name));
    }
}

test "a name that BoringSSL would read as another one is refused" {
    if (build_options.tls_backend == .none) return error.SkipZigTest;
    const server = try TestServer.init();
    defer server.deinit();
    for ([_][]const u8{ "", "\x00", "a.test\x00", "a.test\x00.b.test", "127.0.0.1\x00.b.test" }) |name| {
        errdefer printReport("not refused: '{s}'\n", .{name});
        try std.testing.expectError(error.TlsInitFailed, server.handshake(name));
    }
}

test "a custom CA bundle file is trusted, but the name is still checked" {
    if (build_options.tls_backend == .none) return error.SkipZigTest;
    const server = try TestServer.init();
    defer server.deinit();
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "ca.pem", .data = test_ca_pem });
    var path_buf: [256]u8 = undefined;
    const ca_path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/ca.pem", .{tmp.sub_path});
    const trust = try TlsStreamImpl.Trust.initWithCaFile(std.testing.allocator, ca_path);
    defer trust.deinit();
    for ([_][]const u8{ "a.test", "A.TEST", "127.0.0.1", "::1" }) |name| {
        errdefer printReport("rejected: {s}\n", .{name});
        try server.handshakeOn(trust.ctx, name);
    }
    for ([_][]const u8{ "b.test", "sub.a.test", "127.0.0.2", "::2" }) |name| {
        errdefer printReport("accepted: {s}\n", .{name});
        try std.testing.expectError(error.TlsCertVerifyFailed, server.handshakeOn(trust.ctx, name));
    }
}

test "a missing custom CA bundle file fails closed" {
    if (build_options.tls_backend == .none) return error.SkipZigTest;
    try std.testing.expectError(
        error.CertificateLoadFailed,
        TlsStreamImpl.Trust.initWithCaFile(std.testing.allocator, "/nonexistent/varuna-test-ca.pem"),
    );
    try std.testing.expectError(
        error.CertificateLoadFailed,
        TlsStreamImpl.initWithCaFile(std.testing.allocator, "a.test", "/nonexistent/varuna-test-ca.pem"),
    );
}

test "TlsStreamStub returns errors" {
    // Test the stub directly
    var stub = TlsStreamStub{};
    try std.testing.expectError(error.TlsNotAvailable, stub.doHandshake());
}
