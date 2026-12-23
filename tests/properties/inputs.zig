//! Inputs that are rude on purpose.

const std = @import("std");
const varuna = @import("varuna");
const hegel = @import("hegel");
const gen = hegel.gen;
const TestCase = hegel.TestCase;
const Value = varuna.torrent.bencode.Value;

/// What parsers give a meaning to, and what is hard to encode.
const tokens = [_][]const u8{
    "\"",                   "\\",                  "%",        "%2",     "%41",   "%00",      "%zz",
    "+",                    "&",                   "=",        "?",      "#",     ";",        ":",
    "/",                    "..",                  "../",      "/../",   ".",     "\r\n",     "\r\n\r\n",
    "\n",                   "\r",                  "\t",       " ",      "\x00",  "\x1b[",    "\x7f",
    "<",                    "'",                   "{",        "}",      "[",     "]",        ",",
    "é",
    "世",
    "😀",
    "\u{2028}",             "\u{FEFF}",            "\u{FFFD}", "\xff",   "\xc3",  "\xf0\x9f", "\xed\xa0\x80",
    "0",                    "1",                   "9",        "-1",     "+1",    "1_0",      "4294967296",
    "a",                    "b",                   "http://",  "udp://", "[::1]", "@",        "magnet:?",
    "18446744073709551615", "9223372036854775808",
};

const bencode_tokens = [_][]const u8{
    "i",                     "e",                    "l",         "d",          "0:",      "1:a",                   "2:",                    "le",       "de",              "i0e",
    "i-1e",                  "i-0e",                 "i00e",      "i+1e",       "i1_0e",   "i9223372036854775807e", "i9223372036854775808e", "00:",      "01:a",            "+1:a",
    "18446744073709551615:", "9223372036854775807:", "4:info",    "4:name",     "5:files", "6:length",              "4:path",                "6:pieces", "12:piece length", "5:peers",
    "6:peers6",              "5:added",              "7:added.f", "8:msg_type", "5:piece", "1:m",                   "1:t",                   "1:y",      "1:q",             "1:a",
    "1:r",                   "1:v",
};

/// Bytes, tokens put together, or bytes of a chosen length.
pub const Text = struct {
    max: usize = 200,

    pub const Value = []const u8;
    pub fn generate(self: Text, tc: *TestCase) hegel.DrawError![]const u8 {
        switch (try tc.draw(gen.integers(u8, .{ .max = 2 }))) {
            0 => return joined(tc, &tokens, self.max),
            1 => return tc.draw(gen.bytes(.{ .max_size = self.max })),
            else => {
                const length = try tc.draw(gen.integers(u64, .{ .max = self.max }));
                return tc.draw(gen.bytes(.{ .min_size = length, .max_size = length }));
            },
        }
    }
};

/// Almost bencode.
pub const BencodeText = struct {
    pub const Value = []const u8;
    pub fn generate(_: BencodeText, tc: *TestCase) hegel.DrawError![]const u8 {
        switch (try tc.draw(gen.integers(u8, .{ .max = 2 }))) {
            0 => return joined(tc, &bencode_tokens, 400),
            1 => return tc.draw(Text{}),
            else => {
                // Something valid, with one part replaced.
                const valid = try encode(tc, try tc.draw(Bencode{}));
                const at = try tc.draw(gen.integers(usize, .{ .max = valid.len }));
                const until = @min(valid.len, at + try tc.draw(gen.integers(usize, .{ .max = 3 })));
                const new = try joined(tc, &bencode_tokens, 40);
                return concat(tc, &.{ valid[0..at], new, valid[until..] });
            },
        }
    }
};

/// A bencode value. Keys may repeat and need not be sorted.
pub const Bencode = struct {
    depth: usize = 5,

    pub const Value = varuna.torrent.bencode.Value;
    pub fn generate(self: Bencode, tc: *TestCase) hegel.DrawError!varuna.torrent.bencode.Value {
        const child: Bencode = .{ .depth = self.depth -| 1 };
        switch (try tc.draw(gen.integers(u8, .{ .max = if (self.depth == 0) 1 else 3 }))) {
            0 => return .{ .integer = try tc.draw(gen.integers(i64, .{})) },
            1 => return .{ .bytes = try tc.draw(Text{ .max = 60 }) },
            2 => return .{ .list = @constCast(try tc.draw(gen.lists(child, .{ .max_size = 5 }))) },
            else => {
                const keys = try tc.draw(gen.lists(Text{ .max = 30 }, .{ .max_size = 5 }));
                const entries = oom(tc.allocator().alloc(varuna.torrent.bencode.Value.Entry, keys.len));
                for (entries, keys) |*entry, key| entry.* = .{ .key = key, .value = try tc.draw(child) };
                return .{ .dict = entries };
            },
        }
    }
};

fn joined(tc: *TestCase, words: []const []const u8, max: usize) hegel.DrawError![]const u8 {
    const parts = try tc.draw(gen.lists(gen.sampledFrom([]const u8, words), .{ .max_size = @min(max, 40) }));
    const all = concat(tc, parts);
    return all[0..@min(all.len, max)];
}

pub fn encode(tc: *TestCase, value: Value) ![]const u8 {
    return oom(varuna.torrent.bencode_encode.encode(tc.allocator(), value));
}

pub fn concat(tc: *TestCase, parts: []const []const u8) []const u8 {
    return oom(std.mem.concat(tc.allocator(), u8, parts));
}

/// The memory for inputs has no limit.
pub fn oom(result: anytype) @typeInfo(@TypeOf(result)).error_union.payload {
    return result catch @panic("out of memory");
}
