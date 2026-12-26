const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const fs = @import("fs_compat");
const log = std.log.scoped(.tls);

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

/// Stub for builds without TLS support.
const TlsStreamStub = struct {
    pub fn init(_: std.mem.Allocator, _: []const u8) !TlsStreamStub {
        return error.TlsNotAvailable;
    }
    pub const Trust = struct {
        pub fn init(_: std.mem.Allocator) !Trust {
            return error.TlsNotAvailable;
        }
        pub fn deinit(_: Trust) void {}
        pub fn verifiedStream(_: Trust, _: []const u8) !TlsStreamStub {
            return error.TlsNotAvailable;
        }
    };
    pub fn readPlaintextOrEof(_: *TlsStreamStub, _: []u8) !?usize {
        return error.TlsNotAvailable;
    }
    pub fn deinit(_: *TlsStreamStub) void {}
    pub fn feedRecv(_: *TlsStreamStub, _: []const u8) !void {
        return error.TlsNotAvailable;
    }
    pub fn readPlaintext(_: *TlsStreamStub, _: []u8) !usize {
        return error.TlsNotAvailable;
    }
    pub fn writePlaintext(_: *TlsStreamStub, _: []const u8) !usize {
        return error.TlsNotAvailable;
    }
    pub fn pendingSend(_: *TlsStreamStub, _: []u8) !usize {
        return 0;
    }
    pub fn doHandshake(_: *TlsStreamStub) !HandshakeResult {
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

    pub const Error = error{
        TlsInitFailed,
        TlsSslFailed,
        TlsHandshakeFailed,
        TlsReadFailed,
        TlsWriteFailed,
        TlsBioWriteFailed,
        TlsNotAvailable,
        TlsCertVerifyFailed,
    };

    /// Preload CA certificates before serving asynchronous requests.
    pub const Trust = struct {
        ctx: *ssl_c.SSL_CTX,

        pub fn init(allocator: std.mem.Allocator) (Error || error{OutOfMemory})!Trust {
            return initWithPaths(allocator, false);
        }

        fn initWithPaths(allocator: std.mem.Allocator, use_default_paths: bool) (Error || error{OutOfMemory})!Trust {
            const ctx = ssl_c.SSL_CTX_new(ssl_c.TLS_method()) orelse return error.TlsInitFailed;
            errdefer ssl_c.SSL_CTX_free(ctx);
            if (!(try loadVerifyPaths(allocator, ctx, use_default_paths))) return error.TlsInitFailed;
            ssl_c.SSL_CTX_set_verify(ctx, ssl_c.SSL_VERIFY_PEER, null);
            return .{ .ctx = ctx };
        }

        pub fn deinit(self: Trust) void {
            ssl_c.SSL_CTX_free(self.ctx);
        }

        pub fn verifiedStream(self: Trust, identity: []const u8) Error!TlsStreamImpl {
            return initOnContext(self.ctx, identity, true);
        }
    };

    /// Create a new TLS client stream configured for the given SNI hostname.
    pub fn init(allocator: std.mem.Allocator, hostname: []const u8) (Error || error{OutOfMemory})!TlsStreamImpl {
        const trust = try Trust.initWithPaths(allocator, true);
        defer trust.deinit();
        return initOnContext(trust.ctx, hostname, false);
    }

    fn initOnContext(ctx: *ssl_c.SSL_CTX, hostname: []const u8, verify_identity: bool) Error!TlsStreamImpl {
        const ssl = ssl_c.SSL_new(ctx) orelse
            return error.TlsSslFailed;
        errdefer ssl_c.SSL_free(ssl);

        ssl_c.SSL_set_connect_state(ssl);

        // Set SNI hostname -- BoringSSL needs a null-terminated string
        var hostname_buf: [253:0]u8 = undefined;
        if (hostname.len > 253) return error.TlsInitFailed;
        @memcpy(hostname_buf[0..hostname.len], hostname);
        hostname_buf[hostname.len] = 0;

        const identity = hostname_buf[0..hostname.len :0].ptr;
        const numeric = verify_identity and (if (@import("net_compat").Address.parseIp(hostname, 0)) |_| true else |_| false);
        if (numeric) {
            if (ssl_c.X509_VERIFY_PARAM_set1_ip_asc(ssl_c.SSL_get0_param(ssl), identity) != 1)
                return error.TlsInitFailed;
        } else {
            if (ssl_c.SSL_set_tlsext_host_name(ssl, identity) != 1) return error.TlsInitFailed;
            if (verify_identity and ssl_c.SSL_set1_host(ssl, identity) != 1) return error.TlsInitFailed;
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

    fn loadVerifyPaths(allocator: std.mem.Allocator, ctx: *ssl_c.SSL_CTX, use_default_paths: bool) error{OutOfMemory}!bool {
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
                log.warn("TLS handshake failed (ssl_error={d}, verify={d}, err=0x{x}, reason={s})", .{
                    err,
                    verify_result,
                    err_code,
                    reason,
                });
                return error.TlsHandshakeFailed;
            },
        };
    }

    /// Read decrypted plaintext from BoringSSL.
    /// Returns the number of bytes read, or 0 if no plaintext is available yet.
    pub fn readPlaintext(self: *TlsStreamImpl, buf: []u8) Error!usize {
        return (try self.readPlaintextOrEof(buf)) orelse 0;
    }

    pub fn readPlaintextOrEof(self: *TlsStreamImpl, buf: []u8) Error!?usize {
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

test "TlsStreamStub returns errors" {
    // Test the stub directly
    var stub = TlsStreamStub{};
    try std.testing.expectError(error.TlsNotAvailable, stub.doHandshake());
}
