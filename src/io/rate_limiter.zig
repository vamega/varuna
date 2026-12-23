const std = @import("std");

/// Token bucket rate limiter for bandwidth throttling.
///
/// Fills at `rate` bytes per second. A transfer may start while
/// `availableAt` is above 0, and calls `spendAt`. A rate of 0 means unlimited.
///
/// Thread-safety: NOT thread-safe. Each bucket should be accessed from
/// a single thread (the event loop thread).
///
/// Time injection: callers pass an absolute nanosecond timestamp into
/// every operation that reads the clock. The bucket itself never calls
/// the real wall clock so it's deterministic under sim time.
/// Always pass `now_ns` from `EventLoop.clock.nowNs()`.
///
/// Time width: `now_ns` is `u64` to match `SimIO.now_ns: u64` and the
/// `runtime.Clock` abstraction. u64 nanoseconds-since-epoch wraps in
/// year ~2554 — see `src/runtime/clock.zig` for rationale.
pub const TokenBucket = struct {
    /// Maximum tokens (burst size). Equals `rate` (1 second of burst).
    capacity: u64,

    /// Current token count. Negative after more was spent than there was.
    tokens: i64,

    /// Fill rate in bytes per second. 0 = unlimited.
    rate: u64,

    /// Timestamp of last refill, in absolute u64 nanoseconds. `null`
    /// means "uninitialised" — first refill seeds it from the
    /// caller-supplied `now_ns` without crediting elapsed time.
    /// Optional sentinel (vs the previous `== 0` magic value) so a sim
    /// test anchored at `t = 0` doesn't accidentally re-seed every
    /// refill.
    last_refill_ns: ?u64,

    /// Comptime-friendly init that defers timestamp seeding to first use.
    pub fn init(rate: u64) TokenBucket {
        return initComptime(rate);
    }

    /// Comptime-friendly init that defers timestamp to first use.
    pub fn initComptime(rate: u64) TokenBucket {
        return .{
            .capacity = capacityFor(rate),
            .tokens = @intCast(capacityFor(rate)),
            .rate = rate,
            .last_refill_ns = null,
        };
    }

    fn capacityFor(rate: u64) u64 {
        const most = std.math.maxInt(i64);
        return if (rate == 0) most else @min(rate, most);
    }

    /// Set a new rate (bytes/sec). 0 = unlimited.
    /// Resets the bucket to full capacity at the new rate.
    pub fn setRate(self: *TokenBucket, rate: u64, now_ns: u64) void {
        // A client may repeat itself, and each time is no reason for a new burst.
        if (rate == self.rate) return;
        self.rate = rate;
        self.capacity = capacityFor(rate);
        self.tokens = @intCast(self.capacity);
        self.last_refill_ns = now_ns;
    }

    /// Refill tokens based on elapsed time, using the caller-supplied
    /// absolute u64 nanosecond timestamp.
    pub fn refillAt(self: *TokenBucket, now_ns: u64) void {
        if (self.rate == 0) return; // unlimited

        const last = self.last_refill_ns orelse {
            // First call after lazy init -- just seed the timestamp,
            // bucket is already full.
            self.last_refill_ns = now_ns;
            return;
        };
        if (now_ns <= last) return; // clock didn't advance (or went backward)

        const earned: u128 = @as(u128, self.rate) * (now_ns - last) / std.time.ns_per_s;
        if (earned == 0) return;
        self.add(earned);
        // Keep the time that did not make a whole token for the next refill.
        const spent_ns = std.math.divCeil(u128, earned * std.time.ns_per_s, self.rate) catch unreachable;
        self.last_refill_ns = last + @as(u64, @intCast(spent_ns));
    }

    fn add(self: *TokenBucket, amount: u128) void {
        const room: u128 = @intCast(@as(i128, self.capacity) - self.tokens);
        self.tokens += @intCast(@min(amount, room));
    }

    /// Take `amount` tokens, also when there are fewer. The bucket is then in
    /// debt, and `availableAt` gives 0 until the debt is paid. So one that waits
    /// for a token may start something larger than a token, and the rate holds
    /// all the same.
    pub fn spendAt(self: *TokenBucket, amount: u64, now_ns: u64) void {
        if (self.rate == 0) return;
        self.refillAt(now_ns);
        self.tokens = @intCast(@max(@as(i128, self.tokens) - amount, std.math.minInt(i64)));
    }

    /// Return tokens that were spent on something that did not happen.
    pub fn giveBack(self: *TokenBucket, amount: u64) void {
        if (self.rate != 0) self.add(amount);
    }

    /// Check how many bytes can be spent at `now_ns`.
    pub fn availableAt(self: *TokenBucket, now_ns: u64) u64 {
        if (self.rate == 0) return std.math.maxInt(u64);

        self.refillAt(now_ns);
        return @intCast(@max(0, self.tokens));
    }

    /// Returns true if the rate limiter is active (rate > 0).
    pub fn isActive(self: *const TokenBucket) bool {
        return self.rate > 0;
    }
};

/// Pair of token buckets for download and upload rate limiting.
pub const RateLimiter = struct {
    download: TokenBucket,
    upload: TokenBucket,

    pub fn init(dl_rate: u64, ul_rate: u64) RateLimiter {
        return initComptime(dl_rate, ul_rate);
    }

    /// Comptime-friendly init that defers timestamp to first use.
    pub fn initComptime(dl_rate: u64, ul_rate: u64) RateLimiter {
        return .{
            .download = TokenBucket.initComptime(dl_rate),
            .upload = TokenBucket.initComptime(ul_rate),
        };
    }

    /// Set download rate limit (bytes/sec). 0 = unlimited.
    pub fn setDownloadRate(self: *RateLimiter, rate: u64, now_ns: u64) void {
        self.download.setRate(rate, now_ns);
    }

    /// Set upload rate limit (bytes/sec). 0 = unlimited.
    pub fn setUploadRate(self: *RateLimiter, rate: u64, now_ns: u64) void {
        self.upload.setRate(rate, now_ns);
    }

    /// Returns true if any rate limiting is active.
    pub fn isActive(self: *const RateLimiter) bool {
        return self.download.isActive() or self.upload.isActive();
    }
};

// ── Tests ─────────────────────────────────────────────────

test "bucket starts full" {
    const bucket = TokenBucket.init(1024);
    try std.testing.expectEqual(1024, bucket.tokens);
    try std.testing.expectEqual(@as(u64, 1024), bucket.capacity);
    try std.testing.expect(bucket.isActive());
}

test "setRate resets bucket" {
    var bucket = TokenBucket.init(1024);
    bucket.spendAt(1024, 1);
    bucket.setRate(2048, 2);
    try std.testing.expectEqual(@as(u64, 2048), bucket.rate);
    try std.testing.expectEqual(@as(u64, 2048), bucket.capacity);
    try std.testing.expectEqual(2048, bucket.tokens);
}

test "setRate to zero makes unlimited" {
    var bucket = TokenBucket.init(1024);
    bucket.spendAt(1024, 1);
    bucket.setRate(0, 2);
    try std.testing.expect(!bucket.isActive());
    bucket.spendAt(500, 3);
    try std.testing.expectEqual(std.math.maxInt(u64), bucket.availableAt(3));
}

test "RateLimiter init and isActive" {
    const rl = RateLimiter.init(0, 0);
    try std.testing.expect(!rl.isActive());

    const rl2 = RateLimiter.init(1024, 0);
    try std.testing.expect(rl2.isActive());

    const rl3 = RateLimiter.init(0, 2048);
    try std.testing.expect(rl3.isActive());
}

test "RateLimiter setDownloadRate and setUploadRate" {
    var rl = RateLimiter.init(0, 0);
    try std.testing.expect(!rl.isActive());

    rl.setDownloadRate(1024, 0);
    try std.testing.expect(rl.isActive());
    try std.testing.expectEqual(@as(u64, 1024), rl.download.rate);

    rl.setUploadRate(2048, 0);
    try std.testing.expectEqual(@as(u64, 2048), rl.upload.rate);
}

test "available returns current tokens" {
    var bucket = TokenBucket.init(1024);
    try std.testing.expectEqual(@as(u64, 1024), bucket.availableAt(0));
    bucket.spendAt(300, 0);
    try std.testing.expectEqual(@as(u64, 724), bucket.availableAt(0));
}

test "available returns max for unlimited" {
    var bucket = TokenBucket.init(0);
    try std.testing.expectEqual(std.math.maxInt(u64), bucket.availableAt(0));
}

test "refill credits elapsed time deterministically" {
    // Anchored at t=0 — `last_refill_ns: ?u64` makes this safe (the
    // earlier `== 0` sentinel would have re-seeded on every call).
    var bucket = TokenBucket.init(1_000); // 1000 bytes/sec
    bucket.spendAt(1_000, 0); // drain (also seeds last_refill_ns=0)
    try std.testing.expectEqual(0, bucket.tokens);

    // After 250 ms we should get 250 tokens.
    bucket.refillAt(250 * std.time.ns_per_ms);
    try std.testing.expectEqual(250, bucket.tokens);

    // After another 750 ms (1s total) we should be back to capacity.
    bucket.refillAt(1 * std.time.ns_per_s);
    try std.testing.expectEqual(1_000, bucket.tokens);
}

test "refill clock-going-backward is a no-op" {
    var bucket = TokenBucket.init(1_000);
    bucket.spendAt(1_000, 1_000_000_000); // drain at t=1s
    bucket.refillAt(500_000_000); // pretend now < last_refill: must not credit
    try std.testing.expectEqual(0, bucket.tokens);
}

test "refill across the t=0 anchor seeds rather than crediting" {
    // Catches the sentinel-zero regression: starting at t=0 must NOT
    // credit a half-millennium of tokens.
    var bucket = TokenBucket.init(1_000);
    bucket.spendAt(1_000, 0); // drain at t=0; seeds last_refill_ns
    try std.testing.expectEqual(0, bucket.tokens);

    // Same instant — no credit.
    bucket.refillAt(0);
    try std.testing.expectEqual(0, bucket.tokens);

    // 100 ms later — 100 tokens.
    bucket.refillAt(100 * std.time.ns_per_ms);
    try std.testing.expectEqual(100, bucket.tokens);
}

test "an idle bucket holds no more than one second of credit" {
    var bucket = TokenBucket.init(1_000);
    try std.testing.expectEqual(@as(u64, 1_000), bucket.availableAt(0));
    try std.testing.expectEqual(@as(u64, 1_000), bucket.availableAt(500 * std.time.ns_per_ms));
    try std.testing.expectEqual(@as(u64, 1_000), bucket.availableAt(60 * std.time.ns_per_s));
}

test "frequent refills give the configured rate" {
    // A refill every 1.9 ms earns 1.9 bytes. The fraction must not be lost.
    var bucket = TokenBucket.init(1_000);
    var now: u64 = 1;
    bucket.spendAt(1_000, now);
    var used: u64 = 0;
    while (now < 10 * std.time.ns_per_s) {
        now += 1_900_000;
        const some = bucket.availableAt(now);
        bucket.spendAt(some, now);
        used += some;
    }
    const earned = now / std.time.ns_per_ms;
    try std.testing.expect(used <= earned and used + 1 >= earned);
}

test "what was spent beyond the tokens is paid back first" {
    const s = std.time.ns_per_s;
    var bucket = TokenBucket.init(1_000);
    bucket.spendAt(3_500, 0);
    try std.testing.expectEqual(0, bucket.availableAt(2 * s));
    try std.testing.expectEqual(500, bucket.availableAt(3 * s));
    // Also when nobody looks for a long time, and never more than is full.
    bucket.spendAt(5_500, 3 * s);
    try std.testing.expectEqual(1_000, bucket.availableAt(9 * s));

    bucket.spendAt(1_200, 9 * s);
    bucket.giveBack(700);
    try std.testing.expectEqual(500, bucket.availableAt(9 * s));
    bucket.giveBack(5_000);
    try std.testing.expectEqual(1_000, bucket.availableAt(9 * s));
}
