//! Sends the requests of `model.State` to the daemon from worker threads, so a
//! slow answer never stops the screen. Three workers: the list, the details of
//! one torrent, and actions. Each keeps its own order.
const std = @import("std");
const api = @import("tui").api;
const http_text = @import("varuna").net.http_text;
const api_client = @import("ctl_api");

const Allocator = std.mem.Allocator;
const max_torrent_file = 32 << 20;
/// The daemon is ours, and the first list of a daemon with many torrents is
/// large: about 1.5 KiB for each.
const max_answer_mib = 256;

pub const Net = struct {
    gpa: Allocator,
    io: std.Io,
    scheme: api_client.Scheme = .http,
    host: []const u8,
    port: u16,
    base_path: []const u8 = "",
    ca_file: ?[]const u8 = null,
    home: []const u8,
    context: *anyopaque,
    /// Takes ownership of the response. Called on a worker thread.
    deliver: *const fn (*anyopaque, api.Response) void,

    mutex: std.Io.Mutex = .init,
    sid: [128]u8 = undefined,
    sid_len: usize = 0,
    queues: [3]Queue = @splat(.{}),

    const Queue = struct {
        items: std.ArrayList(api.Request) = .empty,
        ready: std.Io.Condition = .init,
    };

    pub fn start(self: *Net) !void {
        for (0..self.queues.len) |i| {
            // They end with the process. A request can take 30 seconds, and
            // quitting must not wait for that.
            (try std.Thread.spawn(.{}, work, .{ self, i })).detach();
        }
    }

    /// Takes ownership of `request`.
    pub fn send(self: *Net, request: api.Request) Allocator.Error!void {
        const q = &self.queues[
            switch (request.kind) {
                .login, .sync, .warnings => 0,
                .general, .files, .trackers, .peers => 1,
                .action, .preferences, .set_preferences, .export_torrent, .magnet, .delete_preview, .move_preview => 2,
            }
        ];
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try q.items.append(self.gpa, request);
        q.ready.signal(self.io);
    }

    fn work(self: *Net, i: usize) void {
        const q = &self.queues[i];
        while (true) {
            const request = blk: {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                while (q.items.items.len == 0) q.ready.waitUncancelable(self.io, &self.mutex);
                break :blk q.items.orderedRemove(0);
            };
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            const result: api.Result = self.perform(arena.allocator(), request) catch |err| .{ .offline = reason(err) };
            self.deliver(self.context, .{ .request = request, .arena = arena.state, .result = result });
        }
    }

    fn perform(self: *Net, arena: Allocator, request: api.Request) !api.Result {
        var body = request.body;
        var content_type: []const u8 = "application/x-www-form-urlencoded";
        if (request.file) |name| {
            const path = if (std.mem.startsWith(u8, name, "~/")) try std.fs.path.join(arena, &.{ self.home, name[2..] }) else name;
            const data = std.Io.Dir.cwd().readFileAlloc(self.io, path, arena, .limited(max_torrent_file)) catch |err|
                return .{ .refused = try std.fmt.allocPrint(arena, "cannot read {s} ({t})", .{ path, err }) };
            const m = try api.multipart(arena, request.fields, std.fs.path.basename(path), data);
            body = m.body;
            content_type = m.content_type;
        }
        var response = try self.exchange(arena, request, request.path, body, content_type);
        if (response.status == 404) if (request.old_path) |old| {
            // A missing endpoint and a missing torrent both answer 404. The old
            // name then gives the same answer again, so this is safe.
            response = try self.exchange(arena, request, old, body, content_type);
        };
        const result = try api.decode(arena, request.kind, response.status, response.body);
        if (request.kind == .export_torrent and result == .done) {
            const media = http_text.findHeader(response.headers, "content-type") orelse "";
            if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, std.mem.sliceTo(media, ';'), " \t"), "application/x-bittorrent"))
                return .{ .refused = "The daemon did not return a .torrent file." };
            const path = request.export_path.?;
            self.save_export(arena, path, response.body) catch |err| {
                const why = if (err == error.PathAlreadyExists) "destination already exists" else @errorName(err);
                return .{ .refused = try std.fmt.allocPrint(arena, "cannot save {s} ({s})", .{ path, why }) };
            };
        }
        if (result == .login_ok) {
            const sid = api_client.sidFromSetCookie(response.headers) orelse return .{ .login_failed = "The daemon sent no session." };
            if (sid.len > self.sid.len) return .{ .login_failed = "The daemon sent a session that is too long." };
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            @memcpy(self.sid[0..sid.len], sid);
            self.sid_len = sid.len;
        }
        return result;
    }

    fn save_export(self: *Net, arena: Allocator, name: []const u8, bytes: []const u8) !void {
        const path = if (std.mem.startsWith(u8, name, "~/")) try std.fs.path.join(arena, &.{ self.home, name[2..] }) else name;
        // Metainfo can contain private tracker passkeys. Publish the complete
        // file with owner-only permissions and preserve any existing path.
        var file = try std.Io.Dir.cwd().createFileAtomic(self.io, path, .{ .permissions = .fromMode(0o600) });
        defer file.deinit(self.io);
        try file.file.writeStreamingAll(self.io, bytes);
        try file.link(self.io);
    }

    fn exchange(self: *Net, arena: Allocator, request: api.Request, path: []const u8, body: []const u8, content_type: []const u8) !api_client.Response {
        var client: api_client.Client = .{
            .arena = arena,
            .scheme = self.scheme,
            .host = self.host,
            .port = self.port,
            .base_path = self.base_path,
            .ca_file = self.ca_file,
            .max_response_size = max_answer_mib << 20,
        };
        if (request.kind != .login) {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.sid_len > 0) client.sid = try arena.dupe(u8, self.sid[0..self.sid_len]);
        }
        const reply = try client.send(.{
            .method = if (request.method == .POST) .POST else .GET,
            .path = path,
            .body = body,
            .content_type = if (request.method == .POST) content_type else null,
        });
        return switch (reply) {
            inline else => |response| response,
        };
    }
};

fn reason(err: anyerror) []const u8 {
    return switch (err) {
        error.ConnectionRefused => "connection refused",
        error.ConnectionClosed, error.SocketClosed, error.UnexpectedEndOfStream => "the connection was closed",
        error.RequestTimedOut => "no answer within 30 seconds",
        error.DnsResolutionFailed => "the host name is unknown",
        error.SocketCreateFailed => "the host cannot be reached",
        error.TlsCertVerifyFailed => "the daemon's TLS certificate could not be verified",
        error.TlsHandshakeFailed => "the TLS handshake with the daemon failed",
        error.TlsInitFailed, error.TlsSslFailed => "TLS could not be started",
        error.CertificateLoadFailed => "the CA certificate file could not be loaded",
        error.HttpsNotSupported, error.TlsNotAvailable => "this build does not support HTTPS",
        error.TlsReadFailed, error.TlsWriteFailed => "the encrypted connection failed",
        error.InvalidUrl, error.UrlTooLong => "the address is not valid",
        error.ResponseTooLarge => std.fmt.comptimePrint("the answer is larger than {d} MiB", .{max_answer_mib}),
        error.OutOfMemory => "out of memory",
        else => @errorName(err),
    };
}
