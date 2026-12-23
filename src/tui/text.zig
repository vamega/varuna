//! Turning untrusted bytes into drawable graphemes, and formatting numbers.
//!
//! Names of torrents, files, peers and trackers come from strangers. They can
//! hold escape sequences, invalid UTF-8 and direction overrides. Everything
//! that is drawn passes through `Graphemes`, which yields only printable text.
const std = @import("std");
const vaxis = @import("vaxis");

pub const replacement = "\u{FFFD}";
/// Longer graphemes (stacked combining marks) are replaced.
const max_grapheme_len = 40;

pub const Grapheme = struct { bytes: []const u8, width: u8 };

pub const Graphemes = struct {
    str: []const u8,
    it: vaxis.unicode.GraphemeIterator,
    method: vaxis.gwidth.Method,

    pub fn init(str: []const u8, method: vaxis.gwidth.Method) Graphemes {
        return .{ .str = str, .it = .init(str), .method = method };
    }

    pub fn next(self: *Graphemes) ?Grapheme {
        while (self.it.next()) |g| {
            const bytes = g.bytes(self.str);
            if (bytes.len == 1 and bytes[0] >= 0x20 and bytes[0] < 0x7f) return .{ .bytes = bytes, .width = 1 };
            if (std.mem.eql(u8, bytes, "\t") or std.mem.eql(u8, bytes, "\n") or std.mem.eql(u8, bytes, "\r\n"))
                return .{ .bytes = " ", .width = 1 };
            if (!drawable(bytes)) return .{ .bytes = replacement, .width = 1 };
            const w = vaxis.gwidth.gwidth(bytes, self.method);
            // A lone zero-width character has no cell to live in.
            if (w == 0) continue;
            return .{ .bytes = bytes, .width = @intCast(@min(w, 2)) };
        }
        return null;
    }
};

fn drawable(bytes: []const u8) bool {
    if (bytes.len > max_grapheme_len) return false;
    const view = std.unicode.Utf8View.init(bytes) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |c| switch (c) {
        0...0x1f, 0x7f...0x9f => return false,
        // Direction marks, embeddings, overrides and isolates.
        0x061c, 0x200e, 0x200f, 0x202a...0x202e, 0x2066...0x2069 => return false,
        // Line and paragraph separators, interlinear annotation.
        0x2028, 0x2029, 0xfff9...0xfffb => return false,
        else => {},
    };
    return true;
}

pub fn width(str: []const u8, method: vaxis.gwidth.Method) usize {
    var it: Graphemes = .init(str, method);
    var total: usize = 0;
    while (it.next()) |g| total += g.width;
    return total;
}

/// "1.4 GiB". At most 8 columns for sizes below 1024 PiB.
pub fn size(buf: []u8, bytes: i64) []const u8 {
    const units = [_][]const u8{ "B", "KiB", "MiB", "GiB", "TiB", "PiB" };
    var v: f64 = @floatFromInt(@max(0, bytes));
    var i: usize = 0;
    while (v >= 999.5 and i + 1 < units.len) : (i += 1) v /= 1024;
    if (i == 0) return print(buf, "{d} B", .{@max(0, bytes)});
    if (v < 99.95) return print(buf, "{d:.1} {s}", .{ v, units[i] });
    return print(buf, "{d:.0} {s}", .{ v, units[i] });
}

/// "1.4 MiB/s", or an empty string for no traffic.
pub fn rate(buf: []u8, bytes_per_second: i64) []const u8 {
    if (bytes_per_second <= 0) return "";
    const s = size(buf[0 .. buf.len - 2], bytes_per_second);
    @memcpy(buf[s.len..][0..2], "/s");
    return buf[0 .. s.len + 2];
}

/// qBittorrent uses this value for "unknown".
const eta_infinity = 8640000;

/// "3h 12m". At most 7 columns.
pub fn duration(buf: []u8, seconds: i64) []const u8 {
    if (seconds < 0 or seconds >= eta_infinity) return "∞";
    const s: u64 = @intCast(seconds);
    if (s < 60) return print(buf, "{d}s", .{s});
    if (s < 3600) return print(buf, "{d}m {d}s", .{ s / 60, s % 60 });
    if (s < 86400) return print(buf, "{d}h {d}m", .{ s / 3600, s / 60 % 60 });
    return print(buf, "{d}d {d}h", .{ s / 86400, s / 3600 % 24 });
}

/// Rounds down, so that only a complete torrent shows 100%.
pub fn percent(buf: []u8, fraction: f64) []const u8 {
    const f = std.math.clamp(if (std.math.isNan(fraction)) 0 else fraction, 0, 1);
    if (f >= 1) return "100%";
    const tenths: u32 = @trunc(f * 1000 + 1e-6);
    return print(buf, "{d}.{d}%", .{ tenths / 10, tenths % 10 });
}

pub fn ratio(buf: []u8, value: f64) []const u8 {
    if (value < 0 or std.math.isNan(value) or value > 9999) return "∞";
    if (value >= 100) return print(buf, "{d:.0}", .{value});
    return print(buf, "{d:.2}", .{value});
}

/// "2026-05-03 14:22 UTC"
pub fn date(buf: []u8, unix_seconds: i64) []const u8 {
    if (unix_seconds <= 0 or unix_seconds > 253402300799) return "never";
    const t: std.time.epoch.EpochSeconds = .{ .secs = @intCast(unix_seconds) };
    const day = t.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    const tod = t.getDaySeconds();
    return print(buf, "{d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2} UTC", .{
        day.year, md.month.numeric(), md.day_index + 1, tod.getHoursIntoDay(), tod.getMinutesIntoHour(),
    });
}

fn print(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(buf, fmt, args) catch "?";
}

fn expectClean(expected: []const u8, input: []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    var it: Graphemes = .init(input, .unicode);
    while (it.next()) |g| try out.appendSlice(std.testing.allocator, g.bytes);
    try std.testing.expectEqualStrings(expected, out.items);
}

test "control characters and direction overrides never survive" {
    const r = replacement;
    try expectClean("a" ++ r ++ "[2Jb", "a\x1b[2Jb");
    try expectClean(r ++ "]0;x" ++ r, "\x1b]0;x\x07");
    // C1 control sequence introducer, as UTF-8 and as a raw byte.
    try expectClean(r ++ "31m", "\u{9b}31m");
    try expectClean(r ++ "31m", "\x9b31m");
    try expectClean("exe" ++ r ++ "gpj", "exe\u{202e}gpj");
    try expectClean("a b c", "a\tb\nc");
}

const stacked = &@as([200]u8, @bitCast(@as([100][2]u8, @splat("\u{301}".*))));

test "wide, combining and joined characters keep their width" {
    try std.testing.expectEqual(@as(usize, 6), width("日本語", .unicode));
    try std.testing.expectEqual(@as(usize, 4), width("cafe\u{301}", .unicode));
    try std.testing.expectEqual(@as(usize, 2), width("👨‍👩‍👧", .unicode));
    try std.testing.expectEqual(@as(usize, 0), width("\u{200b}", .unicode));
    try std.testing.expectEqual(@as(usize, 1), width("e" ++ stacked, .unicode));
}

test "numbers" {
    var b: [32]u8 = undefined;
    const eq = std.testing.expectEqualStrings;
    try eq("0 B", size(&b, 0));
    try eq("1.0 KiB", size(&b, 1000));
    try eq("1.5 MiB", size(&b, 1536 * 1024));
    try eq("512 GiB", size(&b, 512 << 30));
    try eq("2.0 KiB/s", rate(&b, 2048));
    try eq("", rate(&b, 0));
    try eq("99.9%", percent(&b, 0.99999));
    try eq("100%", percent(&b, 1));
    try eq("3h 12m", duration(&b, 3 * 3600 + 12 * 60 + 5));
    try eq("∞", duration(&b, 8640000));
    try eq("1970-01-02 00:00 UTC", date(&b, 86400));
    try eq("∞", ratio(&b, -1));
}
