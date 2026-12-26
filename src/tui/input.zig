const std = @import("std");
const Key = @import("key.zig").Key;

/// A line of editable text.
pub fn Line(comptime Buffer: type) type {
    return struct {
        const Field = @This();
        buf: Buffer = if (Buffer == []u8) &.{} else undefined,
        len: usize = 0,
        cursor: usize = 0,

        pub fn text(self: *const Field) []const u8 {
            return self.buf[0..self.len];
        }

        pub fn set(self: *Field, value: []const u8) void {
            self.len = 0;
            self.cursor = 0;
            self.insert(value);
        }

        pub fn insert(self: *Field, value: []const u8) void {
            if (value.len > self.buf.len - self.len) return;
            @memmove(self.buf[self.cursor + value.len ..][0 .. self.len - self.cursor], self.buf[self.cursor..self.len]);
            @memcpy(self.buf[self.cursor..][0..value.len], value);
            self.len += value.len;
            self.cursor += value.len;
        }

        fn cut(self: *Field, from: usize, to: usize) void {
            @memmove(self.buf[from..][0 .. self.len - to], self.buf[to..self.len]);
            self.len -= to - from;
            self.cursor = from;
        }

        fn before(self: *const Field) usize {
            var i = self.cursor;
            while (i > 0) {
                i -= 1;
                if (self.buf[i] & 0xc0 != 0x80) break;
            }
            return i;
        }

        fn after(self: *const Field) usize {
            var i = self.cursor;
            while (i < self.len) {
                i += 1;
                if (i == self.len or self.buf[i] & 0xc0 != 0x80) break;
            }
            return i;
        }

        /// Returns whether the key belongs to text editing.
        pub fn key(self: *Field, k: Key) bool {
            switch (k) {
                .char => |c| {
                    var b: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(c, &b) catch return true;
                    self.insert(b[0..n]);
                },
                .backspace => self.cut(self.before(), self.cursor),
                .delete => {
                    const at = self.cursor;
                    self.cut(at, self.after());
                },
                .left => self.cursor = self.before(),
                .right => self.cursor = self.after(),
                .home => self.cursor = 0,
                .end => self.cursor = self.len,
                .ctrl => |c| switch (c) {
                    'a' => self.cursor = 0,
                    'e' => self.cursor = self.len,
                    'u' => self.cut(0, self.cursor),
                    'k' => self.len = self.cursor,
                    'w' => {
                        var i = self.cursor;
                        while (i > 0 and self.buf[i - 1] == ' ') i -= 1;
                        while (i > 0 and self.buf[i - 1] != ' ') i -= 1;
                        self.cut(i, self.cursor);
                    },
                    else => return false,
                },
                else => return false,
            }
            return true;
        }
    };
}
