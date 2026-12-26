//! An HTTP tracker for systems that opentracker does not support, such as macOS.
//! It tells every client about all others, and forgets a client only when it stops.

const std = @import("std");
const printReport = @import("logging").report;
const net = @import("net_compat");
const posix = @import("posix_compat");

const Client = struct { hash: [20]u8, address: [6]u8, seeds: bool };

const Tracker = struct {
    gpa: std.mem.Allocator,
    clients: std.ArrayList(Client) = .empty,

    /// The body of the answer to a request such as `/announce?info_hash=...`.
    fn answer(self: *Tracker, target: []const u8, ip: [4]u8, body: *std.Io.Writer) !void {
        const mark = std.mem.indexOfScalar(u8, target, '?') orelse return error.BadRequest;
        const query = target[mark + 1 ..];
        var buf: [64]u8 = undefined;
        const hash_text = param(query, "info_hash") orelse return error.BadRequest;
        if (hash_text.len > buf.len) return error.BadRequest;
        const decoded = std.Uri.percentDecodeBackwards(&buf, hash_text);
        if (decoded.len != 20) return error.BadRequest;
        const hash = decoded[0..20].*;

        if (std.mem.eql(u8, target[0..mark], "/scrape")) {
            const seeds, const others = self.count(hash);
            try body.print("d5:filesd20:{s}d8:completei{d}e10:downloadedi0e10:incompletei{d}eeee", .{ &hash, seeds, others });
            return;
        }
        if (!std.mem.eql(u8, target[0..mark], "/announce")) return error.BadRequest;

        const port = try std.fmt.parseInt(u16, param(query, "port") orelse return error.BadRequest, 10);
        var address: [6]u8 = undefined;
        address[0..4].* = ip;
        std.mem.writeInt(u16, address[4..], port, .big);
        for (self.clients.items, 0..) |client, i| {
            if (!std.mem.eql(u8, &client.hash, &hash) or !std.mem.eql(u8, &client.address, &address)) continue;
            _ = self.clients.swapRemove(i);
            break;
        }
        const stopped = if (param(query, "event")) |event| std.mem.eql(u8, event, "stopped") else false;
        const left = param(query, "left") orelse "";
        if (!stopped) try self.clients.append(self.gpa, .{ .hash = hash, .address = address, .seeds = std.mem.eql(u8, left, "0") });

        const seeds, const others = self.count(hash);
        const peers = seeds + others - @intFromBool(!stopped);
        try body.print("d8:completei{d}e10:incompletei{d}e8:intervali1800e5:peers{d}:", .{ seeds, others, peers * 6 });
        for (self.clients.items) |client| {
            if (std.mem.eql(u8, &client.hash, &hash) and !std.mem.eql(u8, &client.address, &address)) try body.writeAll(&client.address);
        }
        try body.writeAll("e");
    }

    fn count(self: *const Tracker, hash: [20]u8) struct { usize, usize } {
        var seeds: usize = 0;
        var others: usize = 0;
        for (self.clients.items) |client| {
            if (!std.mem.eql(u8, &client.hash, &hash)) continue;
            if (client.seeds) seeds += 1 else others += 1;
        }
        return .{ seeds, others };
    }
};

fn param(query: []const u8, name: []const u8) ?[]const u8 {
    var parts = std.mem.splitScalar(u8, query, '&');
    while (parts.next()) |part| {
        if (part.len > name.len and part[name.len] == '=' and std.mem.startsWith(u8, part, name)) return part[name.len + 1 ..];
    }
    return null;
}

/// Serves until it is killed.
pub fn run(gpa: std.mem.Allocator, port: u16) !void {
    var tracker: Tracker = .{ .gpa = gpa };
    const listener = try posix.socket(posix.AF.INET, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
    const one: c_int = 1;
    try posix.setsockopt(listener, posix.SOL.SOCKET, posix.SO.REUSEADDR, std.mem.asBytes(&one));
    const address = net.Address.initIp4(.{ 127, 0, 0, 1 }, port);
    try posix.bind(listener, &address.any, address.getOsSockLen());
    try posix.listen(listener, 64);
    while (true) {
        var from: net.Address = undefined;
        var len: posix.socklen_t = @sizeOf(net.Address);
        const fd = try posix.accept(listener, &from.any, &len, posix.SOCK.CLOEXEC);
        defer posix.close(fd);
        serve(&tracker, fd, @bitCast(from.in.sa.addr)) catch |err| printReport("request failed: {t}\n", .{err});
    }
}

fn serve(tracker: *Tracker, fd: posix.fd_t, ip: [4]u8) !void {
    var request: [4096]u8 = undefined;
    var len: usize = 0;
    while (std.mem.indexOf(u8, request[0..len], "\r\n\r\n") == null) {
        if (len == request.len) return error.RequestTooLong;
        const n = try posix.recv(fd, request[len..], 0);
        if (n == 0) return;
        len += n;
    }
    var words = std.mem.tokenizeAny(u8, request[0..len], " \r\n");
    if (!std.mem.eql(u8, words.next() orelse "", "GET")) return error.BadRequest;
    var body: std.Io.Writer.Allocating = .init(tracker.gpa);
    defer body.deinit();
    try tracker.answer(words.next() orelse return error.BadRequest, ip, &body.writer);
    var reply: std.Io.Writer.Allocating = .init(tracker.gpa);
    defer reply.deinit();
    try reply.writer.print("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.written().len, body.written() });
    var sent: usize = 0;
    while (sent < reply.written().len) sent += try posix.send(fd, reply.written()[sent..], posix.MSG.NOSIGNAL);
}

test "clients learn of each other until they stop" {
    const gpa = std.testing.allocator;
    var tracker: Tracker = .{ .gpa = gpa };
    defer tracker.clients.deinit(gpa);
    const hash = "%00%01%02%03%04%05%06%07%08%09abcdefghij";
    const steps = [_]struct { []const u8, []const u8 }{
        .{ "/announce?info_hash=" ++ hash ++ "&port=258&left=0&event=started", "d8:completei1e10:incompletei0e8:intervali1800e5:peers0:e" },
        .{ "/announce?info_hash=" ++ hash ++ "&port=772&left=9", "d8:completei1e10:incompletei1e8:intervali1800e5:peers6:\x7f\x00\x00\x01\x01\x02e" },
        .{ "/announce?info_hash=" ++ hash ++ "&port=258&left=0&event=stopped", "d8:completei0e10:incompletei1e8:intervali1800e5:peers6:\x7f\x00\x00\x01\x03\x04e" },
        .{ "/scrape?info_hash=" ++ hash, "d5:filesd20:\x00\x01\x02\x03\x04\x05\x06\x07\x08\x09abcdefghijd8:completei0e10:downloadedi0e10:incompletei1eeee" },
    };
    for (steps) |step| {
        var body: std.Io.Writer.Allocating = .init(gpa);
        defer body.deinit();
        try tracker.answer(step[0], .{ 127, 0, 0, 1 }, &body.writer);
        try std.testing.expectEqualStrings(step[1], body.written());
    }
}
