//! RC4 stream cipher for MSE/PE (BEP 6).
//!
//! RC4 is used for obfuscation of the BitTorrent stream after the MSE
//! handshake completes. The first 1024 bytes of the keystream are discarded
//! per the specification to defend against known-plaintext attacks on the
//! early RC4 keystream.

const std = @import("std");

pub const Rc4 = struct {
    s: [256]u8,
    i: u8 = 0,
    j: u8 = 0,

    /// Initialize the RC4 state with the given key using the KSA.
    pub fn init(key: []const u8) Rc4 {
        if (key.len == 0) @panic("RC4 key must not be empty");
        var rc4 = Rc4{ .s = undefined };
        // Key-Scheduling Algorithm (KSA)
        for (0..256) |idx| {
            rc4.s[idx] = @intCast(idx);
        }
        var j: u8 = 0;
        for (0..256) |idx| {
            const ii: u8 = @intCast(idx);
            j = j +% rc4.s[ii] +% key[idx % key.len];
            std.mem.swap(u8, &rc4.s[ii], &rc4.s[j]);
        }
        return rc4;
    }

    /// Initialize RC4 and discard the first 1024 bytes of keystream.
    /// This is required by BEP 6 to avoid known-plaintext attacks.
    pub fn initDiscardBep6(key: []const u8) Rc4 {
        var rc4 = Rc4.init(key);
        // Discard first 1024 bytes
        var discard: [1024]u8 = undefined;
        rc4.process(&discard, &discard);
        return rc4;
    }

    /// XOR the input with the keystream to produce output.
    /// For encryption and decryption (RC4 is symmetric).
    pub fn process(self: *Rc4, dst: []u8, src: []const u8) void {
        std.debug.assert(dst.len == src.len);
        for (0..src.len) |idx| {
            self.i = self.i +% 1;
            self.j = self.j +% self.s[self.i];
            std.mem.swap(u8, &self.s[self.i], &self.s[self.j]);
            const k = self.s[self.s[self.i] +% self.s[self.j]];
            dst[idx] = src[idx] ^ k;
        }
    }

    /// Generate keystream bytes without XOR (useful for padding generation).
    pub fn keystream(self: *Rc4, dst: []u8) void {
        for (0..dst.len) |idx| {
            self.i = self.i +% 1;
            self.j = self.j +% self.s[self.i];
            std.mem.swap(u8, &self.s[self.i], &self.s[self.j]);
            dst[idx] = self.s[self.s[self.i] +% self.s[self.j]];
        }
    }
};
