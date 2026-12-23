//! Input events, independent of the terminal library, and the small script
//! language that the harness uses to describe them.
const std = @import("std");

pub const Key = union(enum) {
    /// A printable character.
    char: u21,
    /// Ctrl plus a lower-case letter.
    ctrl: u8,
    enter,
    esc,
    tab,
    backtab,
    backspace,
    delete,
    up,
    down,
    left,
    right,
    home,
    end,
    pgup,
    pgdn,

    pub fn is(self: Key, c: u21) bool {
        return self == .char and self.char == c;
    }

    /// The bytes that a plain xterm sends for this key.
    pub fn encode(self: Key, buf: *[8]u8) []const u8 {
        const seq: []const u8 = switch (self) {
            .char => |c| {
                const n = std.unicode.utf8Encode(c, buf[0..4]) catch return "";
                return buf[0..n];
            },
            .ctrl => |c| {
                buf[0] = c & 0x1f;
                return buf[0..1];
            },
            .enter => "\r",
            .esc => "\x1b",
            .tab => "\t",
            .backtab => "\x1b[Z",
            .backspace => "\x7f",
            .delete => "\x1b[3~",
            .up => "\x1b[A",
            .down => "\x1b[B",
            .right => "\x1b[C",
            .left => "\x1b[D",
            .home => "\x1b[H",
            .end => "\x1b[F",
            .pgup => "\x1b[5~",
            .pgdn => "\x1b[6~",
        };
        return seq;
    }
};

/// One step of a harness script. Steps are separated by spaces:
///
///     j            a key: one character, or a name such as enter, esc, tab,
///                  backtab, backspace, delete, up, down, left, right, home,
///                  end, pgup, pgdn, space, ctrl-r
///     "some text"  typed one character at a time
///     paste:"text" one bracketed paste
///     resize:80x24
///     wait:"text"  wait until the text is on the screen
///     gone:"text"  wait until the text is not on the screen
///     shot:name    save the screen now, under this name
pub const Step = union(enum) {
    key: Key,
    text: []const u8,
    paste: []const u8,
    resize: struct { cols: u16, rows: u16 },
    wait: []const u8,
    gone: []const u8,
    shot: []const u8,
};

pub const Script = struct {
    rest: []const u8,

    pub fn next(self: *Script) error{BadScript}!?Step {
        self.rest = std.mem.trimStart(u8, self.rest, " \t\r\n");
        if (self.rest.len == 0) return null;
        inline for (.{ "wait", "gone", "paste", "shot", "resize" }) |name| {
            if (std.mem.startsWith(u8, self.rest, name ++ ":")) {
                self.rest = self.rest[name.len + 1 ..];
                const arg = try self.word();
                if (comptime std.mem.eql(u8, name, "resize")) {
                    const x = std.mem.indexOfScalar(u8, arg, 'x') orelse return error.BadScript;
                    return .{ .resize = .{
                        .cols = std.fmt.parseInt(u16, arg[0..x], 10) catch return error.BadScript,
                        .rows = std.fmt.parseInt(u16, arg[x + 1 ..], 10) catch return error.BadScript,
                    } };
                }
                return @unionInit(Step, name, arg);
            }
        }
        const quoted = self.rest[0] == '"' and self.rest.len > 1 and self.rest[1] != ' ';
        const arg = try self.word();
        if (quoted) return .{ .text = arg };
        return .{ .key = parseKey(arg) orelse return error.BadScript };
    }

    fn word(self: *Script) error{BadScript}![]const u8 {
        const s = self.rest;
        if (s.len > 1 and s[0] == '"' and s[1] != ' ') {
            const close = std.mem.indexOfScalarPos(u8, s, 1, '"') orelse return error.BadScript;
            self.rest = s[close + 1 ..];
            return s[1..close];
        }
        const end = std.mem.indexOfAny(u8, s, " \t\r\n") orelse s.len;
        self.rest = s[end..];
        return s[0..end];
    }
};

fn parseKey(name: []const u8) ?Key {
    if (std.mem.eql(u8, name, "space")) return .{ .char = ' ' };
    if (std.mem.startsWith(u8, name, "ctrl-") and name.len == 6) return .{ .ctrl = name[5] };
    inline for (@typeInfo(Key).@"union".field_names, @typeInfo(Key).@"union".field_types) |field, T| {
        if (T == void and std.mem.eql(u8, name, field)) return @unionInit(Key, field, {});
    }
    const view = std.unicode.Utf8View.init(name) catch return null;
    var it = view.iterator();
    const c = it.nextCodepoint() orelse return null;
    if (it.nextCodepoint() != null) return null;
    return .{ .char = c };
}

test "script parses keys, text and waits" {
    var s: Script = .{ .rest = "j ctrl-r \"hello there\" wait:\"All 3\" resize:80x24 enter shot:one \"" };
    try std.testing.expect((try s.next()).?.key.is('j'));
    try std.testing.expectEqual(@as(u8, 'r'), (try s.next()).?.key.ctrl);
    try std.testing.expectEqualStrings("hello there", (try s.next()).?.text);
    try std.testing.expectEqualStrings("All 3", (try s.next()).?.wait);
    try std.testing.expectEqual(@as(u16, 24), (try s.next()).?.resize.rows);
    try std.testing.expectEqual(Key.enter, (try s.next()).?.key);
    try std.testing.expectEqualStrings("one", (try s.next()).?.shot);
    try std.testing.expect((try s.next()).?.key.is('"'));
    try std.testing.expectEqual(null, try s.next());
}

test "script rejects unknown key names" {
    var s: Script = .{ .rest = "nosuchkey" };
    try std.testing.expectError(error.BadScript, s.next());
}
