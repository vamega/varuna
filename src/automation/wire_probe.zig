//! A small hand-written BitTorrent peer that asks for things it should not get.
//! Varuna never sends such requests to itself, so no swarm of daemons tests this.

const std = @import("std");
const printReport = @import("logging").report;
const Shell = @import("shell.zig");
const Fixture = @import("fixture.zig");
const thread = @import("thread_compat");
const net = @import("net_compat");
const posix = @import("posix_compat");

const Message = struct { id: u8, payload: []const u8 };

const Probe = struct {
    stream: net.Stream,
    buf: [64 * 1024]u8 = undefined,

    fn connect(shell: *Shell, address: []const u8, port: u16, info_hash_hex: []const u8) !Probe {
        const stream = try net.tcpConnectToHost(shell.allocator, address, port);
        errdefer stream.close();
        const nodelay: c_int = 1;
        try posix.setsockopt(stream.handle, posix.IPPROTO.TCP, std.posix.TCP.NODELAY, std.mem.asBytes(&nodelay));
        const timeout: posix.timeval = .{ .sec = 1, .usec = 0 };
        try posix.setsockopt(stream.handle, posix.SOL.SOCKET, posix.SO.RCVTIMEO, std.mem.asBytes(&timeout));

        var handshake: [68]u8 = @splat(0);
        handshake[0] = 19;
        @memcpy(handshake[1..20], "BitTorrent protocol");
        _ = try std.fmt.hexToBytes(handshake[28..48], info_hash_hex);
        @memcpy(handshake[48..68], "-XX0001-wire-probe--");
        var self: Probe = .{ .stream = stream };
        try self.send(&handshake);
        try self.receiveAll(&handshake, Shell.nowSeconds() + 10);
        if (!std.mem.eql(u8, handshake[1..20], "BitTorrent protocol")) {
            printReport("the daemon answered the handshake with {x}\n", .{&handshake});
            return error.BadHandshake;
        }
        return self;
    }

    fn send(self: *Probe, bytes: []const u8) !void {
        var sent: usize = 0;
        while (sent < bytes.len) sent += try posix.write(self.stream.handle, bytes[sent..]);
    }

    fn encodeRequest(out: *[17]u8, piece: u32, offset: u32, length: u32) void {
        std.mem.writeInt(u32, out[0..4], 13, .big);
        out[4] = 6;
        std.mem.writeInt(u32, out[5..9], piece, .big);
        std.mem.writeInt(u32, out[9..13], offset, .big);
        std.mem.writeInt(u32, out[13..17], length, .big);
    }

    fn request(self: *Probe, piece: u32, offset: u32, length: u32) !void {
        var message: [17]u8 = undefined;
        encodeRequest(&message, piece, offset, length);
        try self.send(&message);
    }

    fn receiveAll(self: *Probe, out: []u8, deadline: f64) !void {
        var done: usize = 0;
        while (done < out.len) {
            if (Shell.nowSeconds() > deadline) return error.Timeout;
            const n = posix.read(self.stream.handle, out[done..]) catch |err| switch (err) {
                error.WouldBlock => continue,
                error.ConnectionResetByPeer => return error.Closed,
                else => return err,
            };
            if (n == 0) return error.Closed;
            done += n;
        }
    }

    fn receive(self: *Probe, deadline: f64) !Message {
        while (true) {
            var length_bytes: [4]u8 = undefined;
            try self.receiveAll(&length_bytes, deadline);
            const length = std.mem.readInt(u32, &length_bytes, .big);
            if (length == 0) continue;
            if (length > self.buf.len) return error.MessageTooLong;
            try self.receiveAll(self.buf[0..length], deadline);
            return .{ .id = self.buf[0], .payload = self.buf[1..length] };
        }
    }
};

/// Asks a node that has piece `have` but not piece `missing` for blocks that it
/// must not serve. The node may ignore such a request or close the connection.
pub fn expectOnlyValidBlocks(
    shell: *Shell,
    address: []const u8,
    port: u16,
    info_hash: []const u8,
    have: u32,
    missing: u32,
) !void {
    const cases = [_]struct { name: []const u8, piece: u32, offset: u32 }{
        .{ .name = "a piece it does not have", .piece = missing, .offset = 0 },
        .{ .name = "bytes after the end of a piece", .piece = have, .offset = Fixture.piece_length - 100 },
        .{ .name = "a piece after the last one", .piece = Fixture.piece_count, .offset = 0 },
    };
    if (!try serves(shell, address, port, info_hash, .{ have, 0 }, null)) {
        printReport("wire probe: the node did not serve a piece it has\n", .{});
        return error.WrongBlocksServed;
    }
    for (cases) |case| {
        if (!try serves(shell, address, port, info_hash, .{ case.piece, case.offset }, .{ have, 0 })) continue;
        printReport("wire probe: the node served {s}\n", .{case.name});
        return error.WrongBlocksServed;
    }
}

/// Reports whether the node answers a request for `block`. The request for
/// `next`, which the node must answer, ends the wait. No request is left open
/// when the connection closes.
fn serves(shell: *Shell, address: []const u8, port: u16, info_hash: []const u8, block: [2]u32, next: ?[2]u32) !bool {
    var probe = try Probe.connect(shell, address, port, info_hash);
    defer probe.stream.close();
    try probe.send(&.{ 0, 0, 0, 1, 2 }); // interested
    const deadline = Shell.nowSeconds() + 40;
    while ((try probe.receive(deadline)).id != 1) {}
    try probe.request(block[0], block[1], 16 * 1024);
    if (next) |after| try probe.request(after[0], after[1], 16 * 1024);
    while (true) {
        const message = probe.receive(deadline) catch |err| switch (err) {
            error.Closed => return false,
            else => return err,
        };
        if (message.id != 7 or message.payload.len < 8) continue;
        const piece = std.mem.readInt(u32, message.payload[0..4], .big);
        const offset = std.mem.readInt(u32, message.payload[4..8], .big);
        return piece == block[0] and offset == block[1];
    }
}

/// Leaves while the node reads blocks for it and connects again, many times. A
/// new connection must begin with a handshake, not with blocks for the last one.
pub fn expectNoLeftoverBlocks(shell: *Shell, address: []const u8, port: u16, info_hash: []const u8) !void {
    var connect_s: f64 = 0;
    var unchoke_s: f64 = 0;
    var request_s: f64 = 0;
    var close_s: f64 = 0;
    for (0..1200) |round| {
        const t0 = Shell.nowSeconds();
        var probe = try Probe.connect(shell, address, port, info_hash);
        const t1 = Shell.nowSeconds();
        connect_s += t1 - t0;
        {
            defer {
                const tc0 = Shell.nowSeconds();
                probe.stream.close();
                close_s += Shell.nowSeconds() - tc0;
            }
            try probe.send(&.{ 0, 0, 0, 1, 2 }); // interested
            const deadline = Shell.nowSeconds() + 40;
            while ((try probe.receive(deadline)).id != 1) {}
            const t2 = Shell.nowSeconds();
            unchoke_s += t2 - t1;
            // Alternate between distinct pieces (multiple in-flight disk reads)
            // and one piece (coalesced read followers + queued responses), all
            // in one write so the daemon sees the full batch before we close on
            // the first block.
            var batch: [8 * 17]u8 = undefined;
            for (0..8) |i| {
                const piece: u32 = if (round % 2 == 0)
                    @intCast((round * 8 + i) % Fixture.piece_count)
                else
                    @intCast((round * 8) % Fixture.piece_count);
                const offset: u32 = if (round % 2 == 0) 0 else @intCast(i * 1024);
                Probe.encodeRequest(batch[i * 17 ..][0..17], piece, offset, 1024);
            }
            try probe.send(&batch);
            while ((try probe.receive(deadline)).id != 7) {}
            request_s += Shell.nowSeconds() - t2;
        }
    }
    printReport(
        "reused-slot phases (1200 rounds): connect={d:.3}s unchoke={d:.3}s request={d:.3}s close={d:.3}s\n",
        .{ connect_s, unchoke_s, request_s, close_s },
    );
}

/// Asks for many blocks at once and reads slowly, so that the node can send only
/// a part of what it wants to. Every block must still arrive whole.
pub fn expectBlocksForSlowReader(shell: *Shell, address: []const u8, port: u16, fixture: Fixture) !void {
    const payload = try fixture.readAll(shell);
    var probe = try Probe.connect(shell, address, port, fixture.info_hash);
    defer probe.stream.close();
    const small: c_int = 32 * 1024;
    try posix.setsockopt(probe.stream.handle, posix.SOL.SOCKET, posix.SO.RCVBUF, std.mem.asBytes(&small));
    try probe.send(&.{ 0, 0, 0, 1, 2 }); // interested
    const deadline = Shell.nowSeconds() + 60;
    while ((try probe.receive(deadline)).id != 1) {}

    const block_length = 16 * 1024;
    const block_count = 400;
    var asked: u32 = 0;
    var received: u32 = 0;
    while (received < block_count) {
        while (asked < block_count and asked < received + 200) : (asked += 1) {
            try probe.request(asked / 4, asked % 4 * block_length, block_length);
        }
        const message = probe.receive(deadline) catch |err| {
            printReport("slow reader: {t} after {d} blocks\n", .{ err, received });
            // After wrong bytes, a length can be anything.
            return if (err == error.MessageTooLong) error.StreamBroken else err;
        };
        if (message.id != 7) continue;
        const piece = std.mem.readInt(u32, message.payload[0..4], .big);
        const offset = std.mem.readInt(u32, message.payload[4..8], .big);
        const start = @as(usize, piece) * Fixture.piece_length + offset;
        const block = message.payload[8..];
        if (block.len != block_length or start + block.len > payload.len or !std.mem.eql(u8, block, payload[start..][0..block.len])) {
            printReport("slow reader: wrong bytes in block {d} (piece {d}, offset {d})\n", .{ received, piece, offset });
            return error.StreamBroken;
        }
        received += 1;
        if (received % 20 == 0) thread.sleep(10 * std.time.ns_per_ms);
    }
}
