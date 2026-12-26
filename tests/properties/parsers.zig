//! Every parser of outside bytes, on rude input. None may crash, hang, leak or
//! take much more memory than the input has.

const std = @import("std");
const varuna = @import("varuna");
const hegel = @import("hegel");
const harness = @import("harness.zig");
const inputs = @import("inputs.zig");
const Allocator = std.mem.Allocator;
const TestCase = hegel.TestCase;
const gen = hegel.gen;
const net = varuna.net;
const http_text = net.http_text;

/// An input is at most a kilobyte, and an entry of a parsed value is larger than
/// its shortest text.
const max_bytes = 64 * 1024;

/// `parse(allocator, input)` may only run out of memory for a good reason.
fn survives(src: std.builtin.SourceLocation, comptime Input: type, comptime parse: anytype) !void {
    try harness.check(src, struct {
        fn property(tc: *TestCase) !void {
            try harness.call(tc, max_bytes, run, .{try tc.draw(Input{})});
        }
        fn run(a: Allocator, input: []const u8) !void {
            const result: anyerror!void = parse(a, input);
            result catch |err| if (err == error.OutOfMemory) return err;
        }
    }.property);
}

test "any answer of an HTTP tracker is survived" {
    try survives(@src(), inputs.BencodeText, struct {
        fn parse(a: Allocator, input: []const u8) !void {
            if (varuna.tracker.scrape.parseScrapeResponse(a, input, @splat(0))) |_| {} else |err| if (err == error.OutOfMemory) return err;
            varuna.tracker.announce.freeResponse(a, try varuna.tracker.announce.parseResponse(a, input));
        }
    }.parse);
}

test "any answer of a UDP tracker is survived" {
    try survives(@src(), inputs.Text, struct {
        fn parse(a: Allocator, input: []const u8) !void {
            const udp = varuna.tracker.udp;
            // The first four bytes say what it is.
            for (0..4) |action| {
                const packet = try std.mem.concat(a, u8, &.{ &.{ 0, 0, 0, @intCast(action) }, input });
                defer a.free(packet);
                _ = udp.ConnectResponse.decode(packet) catch {};
                _ = udp.ErrorResponse.decode(packet) catch {};
                _ = udp.parseErrorMessage(packet);
                if (udp.AnnounceResponse.decode(packet)) |response| {
                    if (response.parsePeers(a)) |peers| a.free(peers) else |err| if (err == error.OutOfMemory) return err;
                } else |_| {}
                if (udp.ScrapeResponse.decodeHeader(packet)) |response| {
                    for (0..30) |i| _ = udp.ScrapeResponse.parseEntry(response.entry_data, i) catch {};
                } else |_| {}
            }
        }
    }.parse);
}

test "any DHT message is survived" {
    const Message = struct {
        pub const Value = []const u8;
        pub fn generate(_: @This(), tc: *TestCase) hegel.DrawError![]const u8 {
            // A key is there, and a text may be longer than the message.
            const start = try tc.draw(gen.sampledFrom([]const u8, &.{ "", "", "d1:t", "d1:t9:", "d1:y999:" }));
            return inputs.concat(tc, &.{ start, try tc.draw(inputs.BencodeText{}) });
        }
    };
    try survives(@src(), Message, struct {
        fn parse(_: Allocator, input: []const u8) !void {
            _ = try varuna.dht.krpc.parse(input);
        }
    }.parse);
}

test "HAVE, REQUEST and PIECE preserve the piece, offset and block length on the wire" {
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            const piece = try tc.draw(gen.integers(u32, .{}));
            const offset = try tc.draw(gen.integers(u32, .{}));
            const len = try tc.draw(gen.integers(u32, .{}));
            try harness.call(tc, 0, check, .{ tc, piece, offset, len });
        }

        fn check(_: Allocator, tc: *TestCase, piece: u32, offset: u32, len: u32) !void {
            const wire = net.peer_wire;
            const have = wire.serializeHave(piece);
            const request = wire.serializeRequest(.{ .piece_index = piece, .block_offset = offset, .length = len });
            try tc.expectEqualSlices(u8, &.{ 0, 0, 0, 5, 4 }, have[0..5]);
            try tc.expectEqualSlices(u8, &.{ 0, 0, 0, 13, 6 }, request[0..5]);
            try tc.expectEqual(piece, std.mem.readInt(u32, have[5..9], .big));
            try tc.expectEqualSlices(u8, have[5..9], request[5..9]);
            try tc.expectEqual(offset, std.mem.readInt(u32, request[9..13], .big));
            try tc.expectEqual(len, std.mem.readInt(u32, request[13..17], .big));

            // PIECE includes the nine bytes before the block in its length.
            if (len > std.math.maxInt(u32) - 9) {
                if (@sizeOf(usize) > 4) try std.testing.expectError(error.MessageTooLarge, wire.serializePieceHeader(piece, offset, len));
                return;
            }
            const header = try wire.serializePieceHeader(piece, offset, len);
            try tc.expectEqual(len + 9, std.mem.readInt(u32, header[0..4], .big));
            try tc.expectEqual(@as(u8, 7), header[4]);
            try tc.expectEqualSlices(u8, request[5..13], header[5..13]);
        }
    }.property);
}

test "any extension message of a peer is survived" {
    try survives(@src(), inputs.BencodeText, struct {
        fn parse(a: Allocator, input: []const u8) !void {
            _ = net.extensions.decodeExtensionHandshake(input) catch {};
            if (net.ut_metadata.decode(a, input)) |message| {
                std.debug.assert(message.data_offset <= input.len);
            } else |_| {}
            var message = try net.pex.parsePexMessage(a, input);
            message.deinit(a);
        }
    }.parse);
}

test "any uTP packet is survived" {
    try survives(@src(), inputs.Text, struct {
        fn parse(_: Allocator, input: []const u8) !void {
            _ = net.utp.Header.decode(input);
            const sack = net.utp.SelectiveAck.decode(input) orelse return;
            for (0..256) |bit| _ = sack.isAcked(@intCast(bit));
        }
    }.parse);
}

test "any magnet link is survived" {
    const Link = struct {
        pub const Value = []const u8;
        pub fn generate(_: @This(), tc: *TestCase) hegel.DrawError![]const u8 {
            const parts = [_][]const u8{
                "&",                                                    "xt=urn:btih:", "0123456789abcdef0123456789ABCDEF01234567",
                "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567",                     "dn=",          "tr=",
                "xt=urn:btih:0123456789abcdef0123456789ABCDEF01234567", "=",            "%4",
            };
            const words = try tc.draw(gen.lists(gen.sampledFrom([]const u8, &parts), .{ .max_size = 10 }));
            return inputs.concat(tc, &.{ "magnet:?", inputs.concat(tc, words), try tc.draw(inputs.Text{}) });
        }
    };
    try survives(@src(), Link, struct {
        fn parse(a: Allocator, input: []const u8) !void {
            (try varuna.torrent.magnet.parse(a, input)).deinit(a);
        }
    }.parse);
}

test "any HTTP head is survived" {
    const Head = struct {
        pub const Value = []const u8;
        pub fn generate(_: @This(), tc: *TestCase) hegel.DrawError![]const u8 {
            const parts = [_][]const u8{
                "\r\n",               "HTTP/1.1 200 OK\r\n", "HTTP/1.1 ",            "HTTP/",      ":",
                "Content-Length: ",   "5\r\n",               "+5\r\n",               " ",          "chunked",
                "Transfer-Encoding:", ",",                   "99999999999999999999", "location: ", "Connection: close\r\n",
            };
            // The first space comes after the head, and the text ends there.
            if (try tc.draw(gen.weightedBooleans(0.1))) {
                return inputs.concat(tc, &.{ "HTTP/1.1\r\n\r\n", try tc.draw(gen.sampledFrom([]const u8, &.{ "", " ", " 2", " 200" })) });
            }
            const words = try tc.draw(gen.lists(gen.sampledFrom([]const u8, &parts), .{ .max_size = 20 }));
            return inputs.concat(tc, &.{ inputs.concat(tc, words), try tc.draw(inputs.Text{}) });
        }
    };
    try survives(@src(), Head, struct {
        fn parse(_: Allocator, input: []const u8) !void {
            _ = http_text.contentLength(input) catch {};
            _ = http_text.validateTransferEncoding(input) catch {};
            var parser: varuna.io.http_parser = .{};
            _ = try parser.readHead(.response, input);
        }
    }.parse);
}

test "a form with files comes back as it was written" {
    const Part = varuna.rpc.multipart.Part;
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            const quoted = try tc.draw(gen.booleans());
            const boundary = try tc.draw(gen.sampledFrom([]const u8, &.{ "x", "----WebKitFormBoundaryabc", "a'b.c" }));
            const texts = try tc.draw(gen.lists(inputs.Text{}, .{ .min_size = 1, .max_size = 4 }));
            const parts = inputs.oom(tc.allocator().alloc(Part, texts.len));
            for (parts, texts, 0..) |*part, text, i| {
                const file = try tc.draw(gen.booleans());
                part.* = .{
                    .name = ([_][]const u8{ "torrents", "savepath", "name", "" })[i],
                    .filename = if (file) "name=a;b.torrent" else null,
                    .content_type = if (file) "application/x-bittorrent" else null,
                    .data = text,
                };
                // A client chooses a boundary that is not in the data.
                try tc.assume(std.mem.find(u8, text, inputs.concat(tc, &.{ "--", boundary })) == null);
            }
            const after = try tc.draw(gen.sampledFrom([]const u8, &.{ "", "; charset=utf-8", " ;charset=utf-8" }));
            const quote = if (quoted) "\"" else "";
            const content_type = inputs.concat(tc, &.{ "multipart/form-data; boundary=", quote, boundary, quote, after });
            try harness.call(tc, max_bytes, same, .{ tc, content_type, boundary, parts });
        }
        fn same(a: Allocator, tc: *TestCase, content_type: []const u8, boundary: []const u8, parts: []const Part) !void {
            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            const w = &out.writer;
            for (parts) |part| {
                try w.print("--{s}\r\nContent-Disposition: form-data; name=\"{s}\"", .{ boundary, part.name });
                if (part.filename) |name| try w.print("; filename=\"{s}\"", .{name});
                if (part.content_type) |text| try w.print("\r\nContent-Type: {s}", .{text});
                try w.print("\r\n\r\n{s}\r\n", .{part.data});
            }
            try w.print("--{s}--\r\n", .{boundary});
            const parsed = try varuna.rpc.multipart.parse(a, content_type, out.written());
            defer varuna.rpc.multipart.freeParts(a, parsed);
            try tc.expectEqual(parts.len, parsed.len);
            try std.testing.expectEqualDeep(parts, parsed);
        }
    }.property);
}

test "DNS hosts aliases ignore case and comments and preserve caller ports" {
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            const ip = try tc.draw(gen.integers(u8, .{}));
            const suffix = try tc.draw(gen.integers(u32, .{}));
            const port = try tc.draw(gen.integers(u16, .{}));
            const text = try tc.draw(inputs.Text{});
            try harness.call(tc, max_bytes, check, .{ tc, ip, suffix, port, text });
        }
        fn check(a: Allocator, tc: *TestCase, ip: u8, suffix: u32, port: u16, text: []const u8) !void {
            const files = varuna.io.dns.files;
            var hosts: files.Hosts = .{};
            defer hosts.deinit(a);
            const data = try std.fmt.allocPrint(a, "192.0.2.{d} primary\tAlias{d}.test # ignored\n{s}", .{ ip, suffix, text });
            defer a.free(data);
            try hosts.addLines(a, data);
            var buf: [64]u8 = undefined;
            const name = try std.fmt.bufPrint(&buf, "aLIAS{d}.TEST.", .{suffix});
            const address = hosts.lookup(name, port, null) orelse return error.MissingAlias;
            try tc.expectEqual(port, address.getPort());
            try tc.expectEqualSlices(u8, &.{ 192, 0, 2, ip }, std.mem.asBytes(&address.in.sa.addr));
        }
    }.property);
}

test "DNS search queries try the bare name exactly once at the ndots boundary" {
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            const ndots = try tc.draw(gen.integers(u8, .{ .max = 20 }));
            const host = try tc.draw(gen.sampledFrom([]const u8, &.{ "a", "a.b", "a.b.c", "a.b.c.d", "a.b.", "a." }));
            const garbage = try tc.draw(inputs.Text{});
            try harness.call(tc, 0, check, .{ tc, ndots, host, garbage });
        }
        fn check(_: Allocator, tc: *TestCase, ndots: u8, host: []const u8, garbage: []const u8) !void {
            const files = varuna.io.dns.files;
            var data: [320]u8 = undefined;
            const settings = files.Settings.parse(try std.fmt.bufPrint(&data, "{s}\nsearch one.test two.test\noptions ndots:{d}\n", .{ garbage, ndots }));
            var cursor: usize = 0;
            var buf: [257]u8 = undefined;
            if (host[host.len - 1] == '.') {
                try tc.expectEqualSlices(u8, host, settings.nextName(host, &cursor, &buf).?);
            } else {
                const search_first = std.mem.countScalar(u8, host, '.') < ndots;
                const suffixes = if (search_first) [_][]const u8{ ".one.test.", ".two.test.", "." } else [_][]const u8{ ".", ".one.test.", ".two.test." };
                for (suffixes) |suffix| {
                    const name = settings.nextName(host, &cursor, &buf) orelse return error.MissingCandidate;
                    try tc.expectEqualSlices(u8, host, name[0..host.len]);
                    try tc.expectEqualSlices(u8, suffix, name[host.len..]);
                }
            }
            try std.testing.expect(settings.nextName(host, &cursor, &buf) == null);
        }
    }.property);
}

test "DNS Varlink emits a single framed request that preserves the name and interface" {
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            const name = try tc.draw(inputs.Text{ .max = 255 });
            const index = try tc.draw(gen.integers(u32, .{ .min = 1, .max = std.math.maxInt(i32) }));
            try harness.call(tc, max_bytes, check, .{ tc, name, index });
        }

        fn check(a: Allocator, tc: *TestCase, name: []const u8, index: u32) !void {
            const vl = varuna.io.dns.varlink;
            var buf: [2048]u8 = undefined;
            const wire = vl.writeRequest(&buf, name, index) catch |err| {
                if (err == error.InvalidDnsHostname and !std.unicode.utf8ValidateSlice(name)) return;
                return err;
            };
            try tc.expectEqual(@as(usize, 1), std.mem.countScalar(u8, wire, 0));
            try tc.expectEqual(@as(u8, 0), wire[wire.len - 1]);
            const Frame = struct { method: []const u8, parameters: struct { name: []const u8, ifindex: u32 } };
            const frame = try std.json.parseFromSlice(Frame, a, wire[0 .. wire.len - 1], .{});
            defer frame.deinit();
            try tc.expectEqualSlices(u8, "io.systemd.Resolve.ResolveHostname", frame.value.method);
            try tc.expectEqualSlices(u8, name, frame.value.parameters.name);
            try tc.expectEqual(index, frame.value.parameters.ifindex);
        }
    }.property);
}

test "DNS Varlink never returns a different link and preserves every address octet" {
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            const index = try tc.draw(gen.integers(u16, .{ .min = 1 }));
            const ip = try tc.draw(gen.integers(u32, .{}));
            const port = try tc.draw(gen.integers(u16, .{}));
            const text = try tc.draw(inputs.Text{});
            try harness.call(tc, max_bytes, check, .{ index, ip, port, text });
        }

        fn check(a: Allocator, index: u16, ip: u32, port: u16, text: []const u8) !void {
            const vl = varuna.io.dns.varlink;
            _ = vl.parseReply(a, text, port, index) catch |err| if (err == error.OutOfMemory) return err;
            const octets = std.mem.asBytes(&ip);
            var buf: [256]u8 = undefined;
            const packet = try std.fmt.bufPrint(&buf,
                \\{{"parameters":{{"addresses":[{{"ifindex":{d},"family":2,"address":[{d},{d},{d},{d}]}}]}}}}
            , .{ index, octets[0], octets[1], octets[2], octets[3] });
            const reply = try vl.parseReply(a, packet, port, index);
            try std.testing.expect(reply == .resolved and reply.resolved.eql(.initIp4(octets.*, port)));
            try std.testing.expect((try vl.parseReply(a, packet, port, @as(u32, index) + 1)) == .failed);
        }
    }.property);
}

test "SOCKS5 UDP preserves its endpoint and payload and rejects fragments" {
    const proxy = varuna.io.proxy;
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            const use_name = try tc.draw(gen.booleans());
            const port = try tc.draw(gen.integers(u16, .{}));
            const fragment = try tc.draw(gen.integers(u8, .{ .min = 1 }));
            const data = try tc.draw(inputs.Text{});
            try harness.call(tc, 0, check, .{ tc, use_name, port, fragment, data });
        }

        fn check(_: Allocator, tc: *TestCase, use_name: bool, port: u16, fragment: u8, data: []const u8) !void {
            const target = try proxy.Destination.from_host(if (use_name) "tracker.example" else "2001:db8::1", port);
            var packet: [proxy.max_udp_header + 16]u8 = undefined;
            const len = try proxy.udp_header(&packet, target);
            const payload = data[0..@min(data.len, 16)];
            @memcpy(packet[len..][0..payload.len], payload);

            for (0..len) |prefix| {
                const parsed = proxy.unwrap_datagram(packet[0..prefix]);
                try tc.expectEqual(true, parsed == error.InvalidProxyDatagram or parsed == error.InvalidProxyAddress);
            }

            const result = try proxy.unwrap_datagram(packet[0 .. len + payload.len]);
            try tc.expectEqual(port, result.source.get_port());
            try tc.expectEqualSlices(u8, payload, result.data);
            if (use_name) {
                try tc.expectEqualSlices(u8, target.name.host, result.source.name.host);
            } else {
                try tc.expectEqual(true, target.ip.eql(result.source.ip));
            }
            packet[2] = fragment;
            try tc.expectEqual(true, proxy.unwrap_datagram(packet[0 .. len + payload.len]) == error.InvalidProxyDatagram);
        }
    }.property);
}

test "structured logging keeps arbitrary peer text in one record" {
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            const text = try tc.draw(inputs.Text{});
            try harness.call(tc, max_bytes, check, .{ tc, text });
        }

        fn check(a: Allocator, tc: *TestCase, text: []const u8) !void {
            const logging = varuna.logging;
            var buf: [logging.line_size]u8 = undefined;
            for ([_]logging.Format{ .json, .logfmt }) |format| {
                const line = logging.encode(&buf, format, 0, .info, "peer", "handshake", .{ .client = text });
                try tc.expectEqual(@as(usize, 1), std.mem.countScalar(u8, line, '\n'));
                try std.testing.expect(std.unicode.utf8ValidateSlice(line));
                if (format == .json) {
                    const parsed = try std.json.parseFromSlice(std.json.Value, a, line, .{});
                    defer parsed.deinit();
                    if (std.unicode.utf8ValidateSlice(text)) try tc.expectEqualSlices(u8, text, parsed.value.object.get("client").?.string);
                }
            }
        }
    }.property);
}

test "runtime metrics parse whole resident size fields in KiB and reject a partial last field" {
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            const Sample = varuna.io.process_memory.Sample;
            const anon = try tc.draw(gen.integers(u32, .{}));
            const file = try tc.draw(gen.integers(u32, .{}));
            const shared = try tc.draw(gen.integers(u32, .{}));
            const total = @as(u64, anon) + file + shared;
            var buf: [256]u8 = undefined;
            const data = try std.fmt.bufPrint(&buf, "Name:\ttest\nVmRSS: {d} kB\nRssFile:\t{d} kB\nRssAnon:  {d} kB\nRssShmem: {d} kB\n", .{ total, file, anon, shared });
            const sample = Sample.parse(data) orelse return error.MissingMemorySample;
            try tc.expectEqual(total * 1024, sample.resident);
            try tc.expectEqual(@as(u64, anon) * 1024, sample.anonymous);
            try tc.expectEqual(@as(u64, file) * 1024, sample.file);
            try tc.expectEqual(@as(u64, shared) * 1024, sample.shared);
            try std.testing.expect(Sample.parse(data[0 .. data.len - 1]) == null);
            const len = try tc.draw(gen.integers(usize, .{ .max = data.len - 1 }));
            try std.testing.expect(Sample.parse(data[0..len]) == null);
        }
    }.property);
}
