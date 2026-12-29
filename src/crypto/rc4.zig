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

    /// Below this length a stack copy of the state table and the chunked loop
    /// cost more than processing the few bytes directly.
    const direct_threshold = 128;
    /// Chunk size for the register-friendly expanded state table loop.
    const chunk_len = 16;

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
        // Step the state directly instead of running 1024 bytes through a
        // stack buffer. The previous implementation allocated
        // `var discard: [1024]u8 = undefined;` and passed it to process().
        discard(&rc4, 1024);
        return rc4;
    }

    fn overlaps(self: *const Rc4, slice: []const u8) bool {
        if (slice.len == 0) return false;
        const self_addr = @intFromPtr(self);
        const self_end = self_addr + @sizeOf(Rc4);
        const slice_addr = @intFromPtr(slice.ptr);
        const slice_end = slice_addr + slice.len;
        return slice_addr < self_end and self_addr < slice_end;
    }

    /// Advance the cipher state by `count` bytes without producing output.
    fn discard(self: *Rc4, count: usize) void {
        var i: u32 = self.i;
        var j: u32 = self.j;
        var s: [256]u32 = undefined;
        for (0..256) |k| s[k] = self.s[k];
        var idx: usize = 0;
        while (idx + 4 <= count) : (idx += 4) {
            inline for (0..4) |_| {
                i = (i + 1) & 0xff;
                j = (j + s[i]) & 0xff;
                const a = s[i];
                const b = s[j];
                s[i] = b;
                s[j] = a;
            }
        }
        while (idx < count) : (idx += 1) {
            i = (i + 1) & 0xff;
            j = (j + s[i]) & 0xff;
            const a = s[i];
            const b = s[j];
            s[i] = b;
            s[j] = a;
        }
        for (0..256) |k| self.s[k] = @truncate(s[k]);
        self.i = @truncate(i);
        self.j = @truncate(j);
    }

    /// XOR the input with the keystream to produce output.
    /// For encryption and decryption (RC4 is symmetric).
    ///
    /// `dst` and `src` may be the same buffer (in-place). They must not
    /// overlap the `Rc4` state itself.
    ///
    /// The large loop is kept out of line: when Zig inlines it into the common
    /// in-place call `process(buf, buf)`, LLVM can see that the stores alias
    /// `src` and schedules the loop roughly a third slower.
    pub noinline fn process(self: *Rc4, dst: []u8, src: []const u8) void {
        std.debug.assert(dst.len == src.len);
        std.debug.assert(!overlaps(self, dst) and !overlaps(self, src));
        if (src.len < direct_threshold) {
            processDirect(self, dst, src);
            return;
        }
        const dst_addr = @intFromPtr(dst.ptr);
        const src_addr = @intFromPtr(src.ptr);
        const sequential_ok = dst_addr == src_addr or
            dst_addr + dst.len <= src_addr or
            src_addr + src.len <= dst_addr;
        if (!sequential_ok) {
            processDirect(self, dst, src);
            return;
        }
        var s: [256]u32 = undefined;
        for (0..256) |k| s[k] = self.s[k];
        var i: u32 = self.i;
        var j: u32 = self.j;
        var idx: usize = 0;
        while (idx + chunk_len <= src.len) : (idx += chunk_len) {
            // Load the whole input chunk before storing the output chunk. For
            // in-place calls this breaks the store-to-load forwarding stalls
            // between consecutive bytes in the same cache line.
            const in = src[idx..][0..chunk_len].*;
            inline for (0..chunk_len) |u| {
                i = (i + 1) & 0xff;
                j = (j + s[i]) & 0xff;
                const a = s[i];
                const b = s[j];
                s[i] = b;
                s[j] = a;
                // Volatile keeps LLVM's SLP vectorizer from turning the 16
                // byte stores into a serial vpinsrb chain on one XMM register,
                // which was about 40% slower.
                const out_ptr: *volatile u8 = @volatileCast(&dst[idx + u]);
                out_ptr.* = in[u] ^ @as(u8, @truncate(s[(a + b) & 0xff]));
            }
        }
        while (idx < src.len) : (idx += 1) {
            i = (i + 1) & 0xff;
            j = (j + s[i]) & 0xff;
            const a = s[i];
            const b = s[j];
            s[i] = b;
            s[j] = a;
            dst[idx] = src[idx] ^ @as(u8, @truncate(s[(a + b) & 0xff]));
        }
        for (0..256) |k| self.s[k] = @truncate(s[k]);
        self.i = @truncate(i);
        self.j = @truncate(j);
    }

    inline fn processDirect(self: *Rc4, dst: []u8, src: []const u8) void {
        var i = self.i;
        var j = self.j;
        const s = &self.s;
        for (0..src.len) |idx| {
            i +%= 1;
            j +%= s[i];
            const a = s[i];
            const b = s[j];
            s[i] = b;
            s[j] = a;
            dst[idx] = src[idx] ^ s[a +% b];
        }
        self.i = i;
        self.j = j;
    }

    /// Generate keystream bytes without XOR (useful for padding generation).
    pub noinline fn keystream(self: *Rc4, dst: []u8) void {
        std.debug.assert(!overlaps(self, dst));
        // Reuse the optimized in-place XOR path instead of keeping a second
        // copy of the state-step loop.
        @memset(dst, 0);
        process(self, dst, dst);
    }
};

const ReferenceRc4 = struct {
    s: [256]u8,
    i: u8 = 0,
    j: u8 = 0,

    fn init(key: []const u8) ReferenceRc4 {
        var rc4 = ReferenceRc4{ .s = undefined };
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

    fn process(self: *ReferenceRc4, dst: []u8, src: []const u8) void {
        std.debug.assert(dst.len == src.len);
        for (0..src.len) |idx| {
            self.i = self.i +% 1;
            self.j = self.j +% self.s[self.i];
            std.mem.swap(u8, &self.s[self.i], &self.s[self.j]);
            const k = self.s[self.s[self.i] +% self.s[self.j]];
            dst[idx] = src[idx] ^ k;
        }
    }
};

fn expectSameState(ref: *const ReferenceRc4, fast: *const Rc4) !void {
    try std.testing.expectEqual(ref.i, fast.i);
    try std.testing.expectEqual(ref.j, fast.j);
    try std.testing.expectEqualSlices(u8, &ref.s, &fast.s);
}

test "rc4 layout stays 258 bytes" {
    try std.testing.expectEqual(@as(usize, 258), @sizeOf(Rc4));
}

test "rc4 matches naive reference for all sizes in place and out of place" {
    const key = "mse_shared_secret_key_abc123";
    const lengths = [_]usize{
        0,  1,   2,   7,   8,    15,    16,    63,    64,
        65, 255, 256, 257, 1024, 16384, 16397, 65536,
    };
    const max_len = lengths[lengths.len - 1];
    const alloc = std.testing.allocator;
    const plain = try alloc.alloc(u8, max_len);
    defer alloc.free(plain);
    const src = try alloc.alloc(u8, max_len);
    defer alloc.free(src);
    const ref_out = try alloc.alloc(u8, max_len);
    defer alloc.free(ref_out);
    const fast_out = try alloc.alloc(u8, max_len);
    defer alloc.free(fast_out);
    for (plain, 0..) |*b, i| b.* = @truncate(i *% 37 +% 11);

    for (lengths) |len| {
        var ref = ReferenceRc4.init(key);
        var fast = Rc4.init(key);
        @memcpy(src[0..len], plain[0..len]);
        ref.process(ref_out[0..len], src[0..len]);
        fast.process(fast_out[0..len], src[0..len]);
        try std.testing.expectEqualSlices(u8, ref_out[0..len], fast_out[0..len]);
        try expectSameState(&ref, &fast);

        var ref_in = ReferenceRc4.init(key);
        var fast_in = Rc4.init(key);
        @memcpy(src[0..len], plain[0..len]);
        ref_in.process(src[0..len], src[0..len]);
        @memcpy(fast_out[0..len], plain[0..len]);
        fast_in.process(fast_out[0..len], fast_out[0..len]);
        try std.testing.expectEqualSlices(u8, src[0..len], fast_out[0..len]);
        try expectSameState(&ref_in, &fast_in);
    }
}

test "rc4 chunked processing matches one-shot" {
    const key = "mse_shared_secret_key_abc123";
    const len = 16397;
    const alloc = std.testing.allocator;
    const plain = try alloc.alloc(u8, len);
    defer alloc.free(plain);
    const one_shot = try alloc.alloc(u8, len);
    defer alloc.free(one_shot);
    const chunked = try alloc.alloc(u8, len);
    defer alloc.free(chunked);
    for (plain, 0..) |*b, i| b.* = @truncate(i *% 53 +% 7);

    var one = Rc4.init(key);
    @memcpy(one_shot, plain);
    one.process(one_shot, one_shot);

    var split = Rc4.init(key);
    @memcpy(chunked, plain);
    var prng = std.Random.DefaultPrng.init(0x5243_3401);
    var offset: usize = 0;
    while (offset < len) {
        const n = @min(len - offset, prng.random().intRangeAtMost(usize, 1, 1000));
        split.process(chunked[offset..][0..n], chunked[offset..][0..n]);
        offset += n;
    }
    try std.testing.expectEqualSlices(u8, one_shot, chunked);
    try std.testing.expectEqual(one.i, split.i);
    try std.testing.expectEqual(one.j, split.j);
    try std.testing.expectEqualSlices(u8, &one.s, &split.s);
}

test "rc4 initDiscardBep6 matches naive init and 1024-byte discard" {
    const key = "mse_shared_secret_key_abc123";
    var ref = ReferenceRc4.init(key);
    var discard_buf: [1024]u8 = @splat(0);
    ref.process(&discard_buf, &discard_buf);
    var fast = Rc4.initDiscardBep6(key);
    try expectSameState(&ref, &fast);

    var ref_buf: [256]u8 = @splat(0);
    var fast_buf: [256]u8 = @splat(0);
    ref.process(&ref_buf, &ref_buf);
    fast.process(&fast_buf, &fast_buf);
    try std.testing.expectEqualSlices(u8, &ref_buf, &fast_buf);
    try expectSameState(&ref, &fast);
}

test "rc4 keystream matches process over zero bytes" {
    const key = "mse_shared_secret_key_abc123";
    const lengths = [_]usize{
        0,   1,   7,   15,  16,  63,   64,    127,
        128, 129, 255, 256, 257, 1024, 16397,
    };
    const max_len = lengths[lengths.len - 1];
    const alloc = std.testing.allocator;
    const ks = try alloc.alloc(u8, max_len);
    defer alloc.free(ks);
    const zeros = try alloc.alloc(u8, max_len);
    defer alloc.free(zeros);

    for (lengths) |len| {
        var ks_cipher = Rc4.init(key);
        var proc_cipher = Rc4.init(key);
        ks_cipher.keystream(ks[0..len]);
        @memset(zeros[0..len], 0);
        proc_cipher.process(zeros[0..len], zeros[0..len]);
        try std.testing.expectEqualSlices(u8, ks[0..len], zeros[0..len]);
        try std.testing.expectEqual(ks_cipher.i, proc_cipher.i);
        try std.testing.expectEqual(ks_cipher.j, proc_cipher.j);
        try std.testing.expectEqualSlices(u8, &ks_cipher.s, &proc_cipher.s);
    }
}
