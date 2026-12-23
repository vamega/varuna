//! Banned addresses, against a list that is searched from start to end.

const std = @import("std");
const net = @import("net_compat");
const varuna = @import("varuna");
const hegel = @import("hegel");
const harness = @import("harness.zig");
const inputs = @import("inputs.zig");
const Allocator = std.mem.Allocator;
const TestCase = hegel.TestCase;
const gen = hegel.gen;
const BanList = varuna.net.ban_list.BanList;

/// A first and a last address. A few small numbers make many of them meet.
const Rule = struct { ip6: bool, start: u8, end: u8 };

const Rules = struct {
    pub const Value = []const Rule;
    pub fn generate(_: Rules, tc: *TestCase) hegel.DrawError![]const Rule {
        const numbers = try tc.draw(gen.lists(gen.integers(u8, .{}), .{ .max_size = 8 }));
        const rules = inputs.oom(tc.allocator().alloc(Rule, numbers.len));
        for (rules, numbers) |*rule, start| rule.* = .{
            .ip6 = try tc.draw(gen.booleans()),
            .start = start,
            .end = try tc.draw(gen.integers(u8, .{ .min = start })),
        };
        return rules;
    }
};

fn address(ip6: bool, last: u8) net.Address {
    if (!ip6) return .initIp4(.{ 10, 0, 0, last }, 1);
    var bytes: [16]u8 = @splat(0);
    bytes[0] = 0x20;
    bytes[15] = last;
    return .initIp6(bytes, 1, 0, 0);
}

fn expectBans(tc: *TestCase, list: *BanList, rules: []const Rule) !void {
    for ([_]bool{ false, true }) |ip6| for (0..256) |i| {
        const last: u8 = @intCast(i);
        const expected = for (rules) |rule| {
            if (rule.ip6 == ip6 and rule.start <= last and last <= rule.end) break true;
        } else false;
        if (list.isBanned(address(ip6, last)) != expected) {
            return tc.fail("address {d} (IPv6: {}) must be banned: {}", .{ last, ip6, expected });
        }
    };
}

test "an address is banned if any line of the filter has it" {
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            const format = try tc.draw(gen.sampledFrom(varuna.net.ipfilter_parser.Format, &.{ .dat, .p2p }));
            try harness.call(tc, 1 << 16, sameBans, .{ tc, format, try tc.draw(Rules{}) });
        }
        fn sameBans(a: Allocator, tc: *TestCase, format: varuna.net.ipfilter_parser.Format, rules: []const Rule) !void {
            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            for (rules) |rule| {
                if (format == .p2p) try out.writer.writeAll("a: name:");
                if (rule.ip6) try out.writer.print("2000::{x}-2000::{x}", .{ rule.start, rule.end }) else try out.writer.print("10.0.0.{d}-10.0.0.{d}", .{ rule.start, rule.end });
                try out.writer.writeAll(if (format == .dat) " , 000 , a name\r\n" else "\r\n");
            }
            var list: BanList = .init(a);
            defer list.deinit();
            const result = varuna.net.ipfilter_parser.parseFile(&list, out.written(), format);
            try tc.expectEqual(rules.len, result.imported);
            try tc.expectEqual(@as(usize, 0), result.errors);
            try expectBans(tc, &list, rules);
        }
    }.property);
}

test "manual bans survive a visit to the preferences" {
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            try harness.call(tc, 1 << 16, same, .{ tc, try tc.draw(Rules{}) });
        }
        fn same(a: Allocator, tc: *TestCase, rules: []const Rule) !void {
            var list: BanList = .init(a);
            defer list.deinit();
            for (rules) |rule| {
                if (rule.start == rule.end) {
                    _ = try list.banIp(address(rule.ip6, rule.start), null, .manual);
                } else if (rule.ip6) {
                    const front = @as(u128, 0x20) << 120;
                    try list.banRangeV6(front | rule.start, front | rule.end, .manual);
                } else try list.banRangeV4(0x0a000000 | @as(u32, rule.start), 0x0a000000 | @as(u32, rule.end), .manual);
            }
            const text = try list.getBannedIpsString(a);
            defer a.free(text);
            try list.setBannedIpsFromString(text);
            try expectBans(tc, &list, rules);
        }
    }.property);
}

test "any filter file and any list of bans is survived" {
    const Filter = struct {
        pub const Value = []const u8;
        pub fn generate(_: @This(), tc: *TestCase) hegel.DrawError![]const u8 {
            const parts = [_][]const u8{
                "\n",             "1.2.3.4",     "001.002.003.004", "255.255.255.255", "0.0.0.0", "::1", "ffff::ffff", " - ", "-", ",", " , 000 , ",
                "/",              "/0",          "/32",             "/128",            "/129",    "#",   "//",         ":",   "x", "+", "::ffff:1.2.3.4",
                "\n1.2.3.4/33\n", "\n::1/129\n",
            };
            const words = try tc.draw(gen.lists(gen.sampledFrom([]const u8, &parts), .{ .max_size = 30 }));
            return inputs.concat(tc, words);
        }
    };
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            const format = try tc.draw(gen.sampledFrom(varuna.net.ipfilter_parser.Format, &.{ .auto, .dat, .p2p, .cidr }));
            try harness.call(tc, 1 << 16, survives, .{ format, try tc.draw(Filter{}) });
        }
        fn survives(a: Allocator, format: varuna.net.ipfilter_parser.Format, text: []const u8) !void {
            var list: BanList = .init(a);
            defer list.deinit();
            _ = varuna.net.ipfilter_parser.parseFile(&list, text, format);
            try list.setBannedIpsFromString(text);
            a.free(try list.getBannedIpsString(a));
        }
    }.property);
}
