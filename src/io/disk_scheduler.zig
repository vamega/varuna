//! Adaptive per-domain disk scheduler (Phase 2: mixed-tier classification,
//! slow lane, download admission and global memory isolation).
//!
//! This module owns **no** work queue, buffers, or completions. It holds only
//! fixed scalar counters, timestamps, a fixed 256-entry per-file read-history
//! classifier, and bounded delay-controller state (zero steady-state heap
//! allocations). Existing deferral points decide when to submit work; the
//! scheduler only answers whether a lane may start now and records physical
//! service times so per-device windows can adapt.
//!
//! Domains are keyed by `StorageDevice.backing` (not `mount`) so resolved
//! mergerfs branches get independent windows. Domain `0` is permanently
//! reserved for unknown devices and table overflow and is never throttled.

const std = @import("std");
const disk_failure = @import("disk_failure.zig");

pub const Lane = enum(u2) { write = 0, fast_read = 1, slow_read = 2, recheck = 3 };
pub const lane_count = 4;

pub const Profile = enum(u8) {
    unknown,
    multi_device_pool,
    nonrotational,
    rotational,

    pub fn defaultTargetUs(self: Profile) u32 {
        return switch (self) {
            .unknown, .multi_device_pool => 2000,
            .nonrotational => 750,
            .rotational => 12000,
        };
    }

    pub const Limits = struct { min_cwnd: u16, cwnd: u16, max_cwnd: u16 };
    pub fn limits(self: Profile) Limits {
        return switch (self) {
            .unknown => .{ .min_cwnd = 2, .cwnd = 8, .max_cwnd = 128 },
            .multi_device_pool => .{ .min_cwnd = 4, .cwnd = 16, .max_cwnd = 256 },
            .nonrotational => .{ .min_cwnd = 4, .cwnd = 64, .max_cwnd = 256 },
            .rotational => .{ .min_cwnd = 2, .cwnd = 4, .max_cwnd = 16 },
        };
    }
};

/// Domain `0` is permanently reserved for unknown devices and overflow.
pub const DomainId = u8;
pub const reserved_domain: DomainId = 0;
pub const reserved_domain_count: usize = 64;
pub const domain_slots: usize = reserved_domain_count + 1;

/// Physical-operation ticket returned by `onPhysicalStart`. It carries only
/// scalar identity/time; completion matching never allocates.
pub const Sample = struct {
    domain: DomainId = 0,
    generation: u32 = 0,
    lane: Lane = .fast_read,
    started_us: u64 = 0,
    sampled: bool = false,
    /// Foreground read classification identity for `recordFileLatency`.
    torrent_id: u32 = 0,
    file_index: u32 = 0,
    track_file: bool = false,
};

/// One logical admission charge against a domain. A piece that spans several
/// files on the same domain is merged into one `spans` total and `bytes` sum.
pub const Charge = struct {
    domain: DomainId = 0,
    generation: u32 = 0,
    spans: u32 = 0,
    bytes: usize = 0,
};

/// Fixed 4-way set-associative per-file foreground read latency history.
/// Keyed by `(domain, generation, torrent_id, file_index)`, with no heap
/// storage. `.multi_device_pool` and `.rotational` domains start on the safe
/// slow probation lane until proven fast; others start fast.
pub const ReadHistory = struct {
    pub const set_count: usize = 64;
    pub const ways: usize = 4;
    pub const entry_count: usize = set_count * ways;
    pub const expiry_ms: i64 = 30_000;

    domain: DomainId = 0,
    domain_generation: u32 = 0,
    torrent_id: u32 = 0,
    file_index: u32 = 0,
    ewma_us: u32 = 0,
    samples: u16 = 0,
    fast_streak: u8 = 0,
    slow_streak: u8 = 0,
    ewma_slow_streak: u8 = 0,
    lane: Lane = .slow_read,
    last_sample_ms: ?i64 = null,
    used: bool = false,

    fn expired(self: *const ReadHistory, now_ms: i64) bool {
        const last = self.last_sample_ms orelse return true;
        if (now_ms < last) return true;
        return now_ms - last >= expiry_ms;
    }
};

/// Inline capacity for a piece touching up to four distinct domains, with a
/// heap fallback only for unusually fragmented multi-device pieces.
pub const ChargeSet = struct {
    pub const inline_count: usize = 4;

    inline_charges: [inline_count]Charge = @splat(.{}),
    extra: ?[]Charge = null,
    count: u8 = 0,

    pub fn isEmpty(self: *const ChargeSet) bool {
        return self.count == 0;
    }

    pub fn add(self: *ChargeSet, allocator: std.mem.Allocator, charge: Charge) !void {
        if (charge.domain == 0 or charge.spans == 0) return;

        const inline_len: usize = @min(@as(usize, self.count), inline_count);
        for (self.inline_charges[0..inline_len]) |*existing| {
            if (existing.domain == charge.domain) {
                existing.spans +|= charge.spans;
                existing.bytes +|= charge.bytes;
                return;
            }
        }
        if (self.extra) |extra| {
            const extra_len = @as(usize, self.count) - inline_count;
            for (extra[0..extra_len]) |*existing| {
                if (existing.domain == charge.domain) {
                    existing.spans +|= charge.spans;
                    existing.bytes +|= charge.bytes;
                    return;
                }
            }
        }

        const total: usize = self.count;
        if (total < inline_count) {
            self.inline_charges[total] = charge;
            self.count += 1;
            return;
        }
        const extra_len = total - inline_count;
        if (self.extra) |extra| {
            if (extra_len < extra.len) {
                extra[extra_len] = charge;
            } else {
                const grown = try allocator.alloc(Charge, extra.len + 1);
                @memcpy(grown[0..extra.len], extra);
                grown[extra.len] = charge;
                allocator.free(extra);
                self.extra = grown;
            }
        } else {
            const first = try allocator.alloc(Charge, 1);
            first[0] = charge;
            self.extra = first;
        }
        self.count += 1;
    }

    pub fn get(self: *const ChargeSet, index: usize) Charge {
        std.debug.assert(index < self.count);
        if (index < inline_count) return self.inline_charges[index];
        return self.extra.?[index - inline_count];
    }

    /// Record foreground demand and test every charge without admitting.
    pub fn probeAll(self: *const ChargeSet, scheduler: *Scheduler, lane: Lane, now_ms: i64) bool {
        var ok = true;
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            const charge = self.get(i);
            if (!scheduler.probeAdmit(charge.domain, lane, charge.spans, now_ms)) ok = false;
        }
        return ok;
    }

    /// Atomically admit every charge. All domains are checked before any
    /// admission state is committed; denial records only demand/denial
    /// diagnostics on the denying domains and leaves every allowed domain's
    /// admitted counters and grant timestamps untouched.
    pub fn tryAdmitAll(self: *const ChargeSet, scheduler: *Scheduler, lane: Lane, now_ms: i64) bool {
        var all_allowed = true;
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            const charge = self.get(i);
            _ = scheduler.chargeTarget(charge) orelse continue;
            const count = @max(charge.spans, 1);
            if (lane == .write) continue;
            if (!scheduler.canAdmit(charge.domain, lane, count, now_ms)) all_allowed = false;
        }
        if (!all_allowed) {
            // Denied multi-domain pieces pollute only denying domains'
            // foreground-demand/denial diagnostics; allowed domains remain
            // completely untouched.
            i = 0;
            while (i < self.count) : (i += 1) {
                const charge = self.get(i);
                const d = scheduler.chargeTarget(charge) orelse continue;
                const count = @max(charge.spans, 1);
                if (lane == .write) continue;
                if (!scheduler.canAdmit(charge.domain, lane, count, now_ms)) {
                    Scheduler.recordLaneDemand(d, lane, now_ms);
                    Scheduler.noteDenied(d, lane, count);
                }
            }
            return false;
        }
        i = 0;
        while (i < self.count) : (i += 1) scheduler.commitChargeAdmit(self.get(i), lane, now_ms);
        return true;
    }

    pub fn admitAll(self: *const ChargeSet, scheduler: *Scheduler, lane: Lane, now_ms: i64) void {
        for (0..self.count) |i| scheduler.admitChargeUnconditional(self.get(i), lane, now_ms);
    }

    pub fn totalBytes(self: *const ChargeSet) usize {
        var total: usize = 0;
        for (0..self.count) |i| total +|= self.get(i).bytes;
        return total;
    }

    pub fn totalSpans(self: *const ChargeSet) u32 {
        var total: u32 = 0;
        for (0..self.count) |i| total +|= @max(self.get(i).spans, 1);
        return total;
    }

    /// Free extra storage without touching scheduler counters (for a set
    /// that was never admitted).
    pub fn discard(self: *ChargeSet, allocator: std.mem.Allocator) void {
        if (self.extra) |extra| allocator.free(extra);
        self.* = .{};
    }

    /// Release every charge exactly once. `lane` is the lane that was admitted.
    pub fn releaseAll(
        self: *ChargeSet,
        scheduler: *Scheduler,
        lane: Lane,
        allocator: std.mem.Allocator,
    ) void {
        self.releaseSpansAll(scheduler, lane);
        self.releaseBytesAll(scheduler, lane, allocator);
    }

    /// Release only logical spans, keeping byte charges until payload
    /// buffers are actually freed (used by recheck across CPU hashing).
    pub fn releaseSpansAll(self: *const ChargeSet, scheduler: *Scheduler, lane: Lane) void {
        const inline_len: usize = @min(@as(usize, self.count), inline_count);
        for (self.inline_charges[0..inline_len]) |charge| scheduler.releaseChargedSpans(charge, lane);
        if (self.extra) |extra| {
            const extra_len = @as(usize, self.count) - inline_count;
            for (extra[0..extra_len]) |charge| scheduler.releaseChargedSpans(charge, lane);
        }
    }

    /// Release remaining byte charges and free any extra charge storage.
    pub fn releaseBytesAll(
        self: *ChargeSet,
        scheduler: *Scheduler,
        lane: Lane,
        allocator: std.mem.Allocator,
    ) void {
        const inline_len: usize = @min(@as(usize, self.count), inline_count);
        for (self.inline_charges[0..inline_len]) |charge| scheduler.releaseChargedBytes(charge, lane);
        if (self.extra) |extra| {
            const extra_len = @as(usize, self.count) - inline_count;
            for (extra[0..extra_len]) |charge| scheduler.releaseChargedBytes(charge, lane);
            allocator.free(extra);
        }
        self.* = .{};
    }
};

/// Bounded adaptive congestion controller for read queueing delay.
///
/// `buckets` holds the minimum service time observed in each 2-second window
/// over the last 16 seconds, so a slow burst can never inflate the baseline
/// used to detect queueing. All operations are O(1) or over a fixed 8-entry
/// array.
pub const DelayController = struct {
    pub const bucket_us: u64 = 2 * std.time.us_per_s;
    pub const bucket_count: usize = 8;
    pub const history_us: u64 = 16 * std.time.us_per_s;
    pub const epoch_min_us: u64 = 20 * std.time.ms_per_s;
    pub const epoch_max_us: u64 = 250 * std.time.ms_per_s;
    pub const epoch_min_samples: u32 = 8;

    buckets: [bucket_count]u32 = @splat(0),
    bucket_epochs: [bucket_count]u64 = @splat(std.math.maxInt(u64)),
    ewma_us: u32 = 0,
    epoch_start_us: u64 = 0,
    epoch_samples: u32 = 0,
    epoch_peak_outstanding: u32 = 0,
    epoch_denials: u32 = 0,
    consec_high_epochs: u8 = 0,
    healthy_since_decrease: u8 = 2,
    last_sample_us: u64 = 0,
    total_samples: u32 = 0,
    sample_count: u32 = 0,

    pub const Outcome = struct {
        decreased: bool = false,
        congested: bool = false,
    };

    pub fn reset(self: *DelayController) void {
        self.* = .{};
    }

    /// Discard only the current epoch, keeping the measured baseline.
    pub fn resetEpoch(self: *DelayController) void {
        self.epoch_start_us = 0;
        self.epoch_samples = 0;
        self.epoch_peak_outstanding = 0;
        self.epoch_denials = 0;
    }

    fn clearHistory(self: *DelayController) void {
        self.buckets = @splat(0);
        self.bucket_epochs = @splat(std.math.maxInt(u64));
        self.last_sample_us = 0;
        self.sample_count = 0;
        self.total_samples = 0;
    }

    /// Minimum non-empty unexpired bucket, in microseconds. Zero if no
    /// recent valid sample exists.
    pub fn baselineUs(self: *const DelayController) u32 {
        if (self.sample_count == 0) return 0;
        var best: u32 = 0;
        for (self.buckets, self.bucket_epochs) |value, epoch| {
            if (value == 0 or epoch == std.math.maxInt(u64)) continue;
            if (epoch > self.last_sample_us / bucket_us) continue;
            if (self.last_sample_us / bucket_us - epoch >= bucket_count) continue;
            if (best == 0 or value < best) best = value;
        }
        return best;
    }

    pub fn targetDelayUs(self: *const DelayController, profile: Profile) u32 {
        const baseline = self.baselineUs();
        if (self.sample_count >= 8 and baseline > 0) {
            if (baseline >= 4000) {
                return @intCast(std.math.clamp(@as(u64, baseline) * 2, 8000, 40000));
            }
            return std.math.clamp(baseline / 2, 500, 2000);
        }
        return profile.defaultTargetUs();
    }

    pub fn queueDelayUs(self: *const DelayController) u32 {
        const baseline = self.baselineUs();
        return self.ewma_us -| baseline;
    }

    pub fn isFastStable(self: *const DelayController, profile: Profile) bool {
        if (self.total_samples < 16) return false;
        const target = self.targetDelayUs(profile);
        return self.ewma_us < 1000 and self.queueDelayUs() < target / 2;
    }

    pub fn noteDenial(self: *DelayController) void {
        self.epoch_denials +|= 1;
    }

    /// Record one successful read latency. Returns whether the epoch ended in
    /// a decrease and/or detected congestion. Updates `cwnd` through the
    /// caller-provided pointer so the domain owns the window scalar.
    pub fn record(
        self: *DelayController,
        now_us: u64,
        latency_us: u32,
        profile: Profile,
        cwnd: *u16,
        min_cwnd: u16,
        max_cwnd: u16,
        outstanding: u32,
        allow_growth: bool,
    ) Outcome {
        // Backward clock: discard sample and reset the current epoch.
        if (self.last_sample_us != 0 and now_us < self.last_sample_us) {
            self.resetEpoch();
            return .{};
        }
        if (now_us > self.last_sample_us and now_us - self.last_sample_us >= history_us) {
            self.clearHistory();
            self.resetEpoch();
        }
        if (self.last_sample_us != 0 and now_us < self.last_sample_us) {
            self.resetEpoch();
            return .{};
        }

        const sample_us: u32 = @max(latency_us, 1);
        const bucket = now_us / bucket_us;
        const slot: usize = @intCast(bucket % bucket_count);
        if (self.bucket_epochs[slot] != bucket) {
            self.bucket_epochs[slot] = bucket;
            self.buckets[slot] = sample_us;
        } else if (self.buckets[slot] == 0 or sample_us < self.buckets[slot]) {
            self.buckets[slot] = sample_us;
        }
        self.last_sample_us = now_us;
        self.sample_count +|= 1;
        if (self.total_samples == 0) {
            self.ewma_us = sample_us;
        } else {
            self.ewma_us = @intCast((@as(u64, self.ewma_us) * 7 + sample_us) / 8);
        }
        self.total_samples +|= 1;

        if (self.epoch_samples == 0) self.epoch_start_us = now_us;
        self.epoch_samples +|= 1;
        self.epoch_peak_outstanding = @max(self.epoch_peak_outstanding, outstanding);

        const elapsed = now_us -| self.epoch_start_us;
        const epoch_done = (elapsed >= epoch_min_us and self.epoch_samples >= epoch_min_samples) or
            (elapsed >= epoch_max_us and self.epoch_samples >= 1);
        if (!epoch_done) return .{};

        const baseline = @max(self.baselineUs(), 1);
        const queue_delay = self.ewma_us -| baseline;
        const target = self.targetDelayUs(profile);
        const saturated = self.epoch_peak_outstanding >= cwnd.* or self.epoch_denials > 0;

        var outcome: Outcome = .{};
        if (queue_delay > 2 * target) {
            cwnd.* = @max(min_cwnd, @as(u16, @intCast((@as(u32, cwnd.*) * 3) / 4)));
            self.consec_high_epochs = 0;
            self.healthy_since_decrease = 0;
            outcome.decreased = true;
            outcome.congested = true;
        } else if (queue_delay > target) {
            outcome.congested = true;
            if (self.consec_high_epochs < 255) self.consec_high_epochs += 1;
            if (self.consec_high_epochs >= 2) {
                cwnd.* = @max(min_cwnd, @as(u16, @intCast((@as(u32, cwnd.*) * 7) / 8)));
                self.consec_high_epochs = 0;
                self.healthy_since_decrease = 0;
                outcome.decreased = true;
            }
        } else {
            self.consec_high_epochs = 0;
            if (saturated and queue_delay < target / 2 and allow_growth) {
                if (self.healthy_since_decrease < 255) self.healthy_since_decrease += 1;
                if (self.healthy_since_decrease >= 2) {
                    if (cwnd.* < 64) {
                        const delta: u32 = @max(1, @as(u32, cwnd.*) / 8);
                        const raised = @min(@as(u32, cwnd.*) + delta, 64);
                        cwnd.* = @intCast(@min(@as(u32, max_cwnd), raised));
                    } else if (cwnd.* < max_cwnd) {
                        cwnd.* += 1;
                    }
                }
            }
        }
        self.resetEpoch();
        return outcome;
    }
};

/// Per-device/per-resolved-branch scheduler state.
pub const StorageDomain = struct {
    backing: ?u64 = null,
    generation: u32 = 1,
    profile: Profile = .unknown,
    cwnd: u16 = 8,
    min_cwnd: u16 = 2,
    max_cwnd: u16 = 128,
    /// Independent window for classified slow foreground reads so cold
    /// archive/HDD traffic never collapses the fast/baseline window.
    slow_cwnd: u16 = 2,
    outstanding: [lane_count]u32 = @splat(0),
    physical: [lane_count]u32 = @splat(0),
    read_delay: DelayController = .{},
    slow_delay: DelayController = .{},
    last_active_ms: i64 = 0,
    last_foreground_demand_ms: ?i64 = null,
    last_fast_demand_ms: ?i64 = null,
    last_recheck_grant_ms: ?i64 = null,
    admitted: [lane_count]u64 = @splat(0),
    deferred: [lane_count]u64 = @splat(0),
    peak_physical: u32 = 0,
    zero_us_hits: u64 = 0,
    /// Live per-lane payload bytes for global memory isolation.
    write_bytes: usize = 0,
    recheck_bytes: usize = 0,
    /// In-flight seed read buffer bytes. Total live seed + cache + send memory
    /// is gated separately through `piece_buffer_pool.live_bytes`.
    seed_read_bytes: usize = 0,

    // Internal sampling/backoff state (fixed scalars).
    sample_counter: u32 = 0,
    slow_sample_counter: u32 = 0,
    full_sample_until_us: u64 = 0,
    suppress_growth_until_ms: i64 = 0,
    suppress_slow_growth_until_ms: i64 = 0,

    pub fn initForProfile(self: *StorageDomain, profile: Profile) void {
        const limits = profile.limits();
        self.* = .{
            .backing = self.backing,
            .generation = self.generation,
            .profile = profile,
            .cwnd = limits.cwnd,
            .min_cwnd = limits.min_cwnd,
            .max_cwnd = limits.max_cwnd,
            .slow_cwnd = @as(u16, @intCast(@min(@as(u32, 2), @max(@as(u32, 1), @as(u32, limits.cwnd) / 4)))),
        };
    }

    pub fn slowMaxCwnd(self: *const StorageDomain) u16 {
        const max: u32 = @max(@as(u32, 1), @as(u32, self.cwnd) / 4);
        return @intCast(@min(max, std.math.maxInt(u16)));
    }

    /// Change profile on a live domain without wiping accounting state.
    pub fn applyProfile(self: *StorageDomain, profile: Profile) void {
        const limits = profile.limits();
        self.profile = profile;
        self.min_cwnd = limits.min_cwnd;
        self.max_cwnd = limits.max_cwnd;
        self.cwnd = std.math.clamp(self.cwnd, self.min_cwnd, self.max_cwnd);
        self.slow_cwnd = std.math.clamp(self.slow_cwnd, 1, self.slowMaxCwnd());
        if (self.totalOutstanding() == 0 and self.totalPhysical() == 0) {
            self.read_delay.reset();
            self.slow_delay.reset();
        }
    }

    pub fn totalOutstanding(self: *const StorageDomain) u32 {
        return (self.outstanding[0] +| self.outstanding[1]) +|
            (self.outstanding[2] +| self.outstanding[3]);
    }

    pub fn readOutstanding(self: *const StorageDomain) u32 {
        return (self.outstanding[1] +| self.outstanding[2]) +| self.outstanding[3];
    }

    pub fn totalPhysical(self: *const StorageDomain) u32 {
        return (self.physical[0] +| self.physical[1]) +|
            (self.physical[2] +| self.physical[3]);
    }

    pub fn totalLiveBytes(self: *const StorageDomain) usize {
        return self.write_bytes +| self.recheck_bytes +| self.seed_read_bytes;
    }

    pub fn hasLiveWork(self: *const StorageDomain) bool {
        return self.totalOutstanding() != 0 or self.totalPhysical() != 0 or self.totalLiveBytes() != 0;
    }

    pub fn readLimit(self: *const StorageDomain) u32 {
        const window = @as(u32, self.cwnd);
        const write_reserve = @max(1, (window + 7) / 8);
        return @max(1, window - write_reserve);
    }

    fn decideSampled(self: *StorageDomain, now_us: u64) bool {
        return self.decideSampledFor(&self.read_delay, &self.sample_counter, now_us);
    }

    fn decideSampledSlow(self: *StorageDomain, now_us: u64) bool {
        return self.decideSampledFor(&self.slow_delay, &self.slow_sample_counter, now_us);
    }

    fn decideSampledFor(
        self: *StorageDomain,
        delay: *const DelayController,
        counter: *u32,
        now_us: u64,
    ) bool {
        if (now_us < self.full_sample_until_us) return true;
        if (delay.total_samples != 0 and
            now_us >= delay.last_sample_us and
            now_us - delay.last_sample_us >= DelayController.history_us)
        {
            return true;
        }
        if (!delay.isFastStable(self.profile)) return true;
        counter.* +%= 1;
        return (counter.* & 31) == 0;
    }

    fn foregroundRecent(self: *const StorageDomain, now_ms: i64) bool {
        const last = self.last_foreground_demand_ms orelse return false;
        if (now_ms < last) return false;
        return now_ms - last <= 50;
    }

    fn fastDemandRecent(self: *const StorageDomain, now_ms: i64) bool {
        const last = self.last_fast_demand_ms orelse return false;
        if (now_ms < last) return false;
        return now_ms - last <= 100;
    }

    fn effectiveSlowLimit(self: *const StorageDomain, now_ms: i64) u32 {
        const slow_max = @max(@as(u32, 1), @as(u32, self.cwnd) / 4);
        var limit = @max(@as(u32, 1), @min(@as(u32, self.slow_cwnd), slow_max));
        // A known rotational single disk may lend its window to background
        // cold reads when no fast foreground read has demanded it recently.
        if (self.profile == .rotational and !self.fastDemandRecent(now_ms)) {
            limit = self.readLimit();
        }
        return limit;
    }
};

/// Bounded per-domain scheduler table. No heap allocation on any path.
pub const Scheduler = struct {
    domains: [domain_slots]StorageDomain = @splat(.{}),
    /// Fixed 64-set × 4-way per-file foreground read classifier.
    read_history: [ReadHistory.entry_count]ReadHistory = @splat(.{}),
    /// Open-addressed map from backing device key to domain id; 0 is empty.
    index: [128]DomainId = @splat(0),
    last_device: ?u64 = null,
    last_id: DomainId = 0,
    overflow_count: u64 = 0,
    enabled: bool = true,

    pub fn init() Scheduler {
        return .{};
    }

    pub fn historySetIndex(domain_id: DomainId, torrent_id: u32, file_index: u32) usize {
        const mixed: u64 = (@as(u64, domain_id) << 56) ^
            (@as(u64, torrent_id) *% 0x9e37_79b9_7f4a_7c15) ^
            (@as(u64, file_index) *% 0xbf58_476d_1ce4_e5b9);
        return hashKey(mixed) & (ReadHistory.set_count - 1);
    }

    fn defaultReadLane(profile: Profile) Lane {
        return switch (profile) {
            .multi_device_pool, .rotational => .slow_read,
            .nonrotational, .unknown => .fast_read,
        };
    }

    fn findHistoryEntry(self: *const Scheduler, set_idx: usize, domain_id: DomainId, generation: u32, torrent_id: u32, file_index: u32) ?*const ReadHistory {
        const base = set_idx * ReadHistory.ways;
        for (self.read_history[base..][0..ReadHistory.ways]) |*entry| {
            if (!entry.used) continue;
            if (entry.domain == domain_id and entry.domain_generation == generation and
                entry.torrent_id == torrent_id and entry.file_index == file_index) return entry;
        }
        return null;
    }

    fn findHistoryEntryMut(self: *Scheduler, set_idx: usize, domain_id: DomainId, generation: u32, torrent_id: u32, file_index: u32) ?*ReadHistory {
        const base = set_idx * ReadHistory.ways;
        for (self.read_history[base..][0..ReadHistory.ways]) |*entry| {
            if (!entry.used) continue;
            if (entry.domain == domain_id and entry.domain_generation == generation and
                entry.torrent_id == torrent_id and entry.file_index == file_index) return entry;
        }
        return null;
    }

    fn pickHistorySlot(self: *Scheduler, set_idx: usize) *ReadHistory {
        const base = set_idx * ReadHistory.ways;
        var chosen: *ReadHistory = &self.read_history[base];
        var chosen_ms: i64 = std.math.maxInt(i64);
        for (self.read_history[base..][0..ReadHistory.ways]) |*entry| {
            if (!entry.used) return entry;
            const stamp = entry.last_sample_ms orelse std.math.minInt(i64);
            if (stamp < chosen_ms) {
                chosen_ms = stamp;
                chosen = entry;
            }
        }
        return chosen;
    }

    /// Classify a foreground read for `file_index` of `torrent_id` at
    /// `now_ms`. Missing or stale (>30 s) history uses the profile-safe
    /// default (`slow_read` probation for mixed pools and rotational disks).
    pub fn classifyRead(self: *const Scheduler, domain_id: DomainId, torrent_id: u32, file_index: u32, now_ms: i64) Lane {
        if (domain_id == 0 or domain_id > reserved_domain_count or !self.enabled) return .fast_read;
        const d = &self.domains[domain_id];
        if (d.backing == null) return .fast_read;
        const set_idx = historySetIndex(domain_id, torrent_id, file_index);
        if (self.findHistoryEntry(set_idx, domain_id, d.generation, torrent_id, file_index)) |entry| {
            if (!entry.expired(now_ms)) return entry.lane;
        }
        return defaultReadLane(d.profile);
    }

    /// Record one successful foreground read latency (never writes or
    /// rechecks) into the fixed per-file history. EWMA uses alpha = 1/8.
    pub fn recordFileLatency(
        self: *Scheduler,
        domain_id: DomainId,
        generation: u32,
        torrent_id: u32,
        file_index: u32,
        latency_us: u32,
        now_ms: i64,
    ) void {
        if (domain_id == 0 or domain_id > reserved_domain_count or !self.enabled) return;
        const d = &self.domains[domain_id];
        if (d.backing == null or d.generation != generation) return;
        const set_idx = historySetIndex(domain_id, torrent_id, file_index);
        var entry = self.findHistoryEntryMut(set_idx, domain_id, generation, torrent_id, file_index);
        if (entry == null or entry.?.expired(now_ms)) {
            if (entry == null) entry = self.pickHistorySlot(set_idx);
            entry.?.* = .{
                .domain = domain_id,
                .domain_generation = generation,
                .torrent_id = torrent_id,
                .file_index = file_index,
                .lane = defaultReadLane(d.profile),
                .used = true,
            };
        }
        const h = entry.?;
        const sample_us: u32 = @max(latency_us, 1);
        if (h.samples == 0) {
            h.ewma_us = sample_us;
        } else {
            h.ewma_us = @intCast((@as(u64, h.ewma_us) * 7 + sample_us) / 8);
        }
        h.samples +|= 1;

        if (sample_us < 1000) {
            h.fast_streak +|= 1;
            h.slow_streak = 0;
        } else {
            h.fast_streak = 0;
            if (sample_us > 4000) {
                h.slow_streak +|= 1;
            } else {
                h.slow_streak = 0;
            }
        }
        if (h.ewma_us >= 2000) {
            h.ewma_slow_streak +|= 1;
        } else {
            h.ewma_slow_streak = 0;
        }
        if (h.slow_streak >= 2 or h.ewma_slow_streak >= 4) {
            h.lane = .slow_read;
        } else if (sample_us < 1000 and h.fast_streak >= 2) {
            h.lane = .fast_read;
        }
        h.last_sample_ms = now_ms;
    }

    /// Number of domains with logical/physical I/O or live byte charges.
    pub fn activeDomainCount(self: *const Scheduler) u32 {
        var count: u32 = 0;
        for (1..domain_slots) |i| {
            const d = &self.domains[i];
            if (d.backing != null and d.hasLiveWork()) count += 1;
        }
        return count;
    }

    /// Whether a new download piece of `piece_bytes` may be admitted on
    /// `id` without letting one saturated/slow disk monopolize memory.
    pub fn canAcceptDownload(
        self: *const Scheduler,
        id: DomainId,
        piece_bytes: usize,
        global_downstream_limit: usize,
    ) bool {
        if (id == 0 or id > reserved_domain_count or !self.enabled) return true;
        const d = &self.domains[id];
        if (d.backing == null) return true;
        const write_idx = @backingInt(Lane.write);
        if (d.totalOutstanding() >= @as(u32, d.cwnd) and d.outstanding[write_idx] > 0) return false;
        if (global_downstream_limit > 0 and d.write_bytes > 0) {
            const half = global_downstream_limit / 2;
            if (d.write_bytes > half or piece_bytes > half - d.write_bytes) return false;
        }
        return true;
    }

    fn hashKey(key: u64) usize {
        var x = key;
        x ^= x >> 30;
        x *%= 0xbf58_476d_1ce4_e5b9;
        x ^= x >> 27;
        x *%= 0x94d0_49bb_1331_11eb;
        x ^= x >> 31;
        return @truncate(x);
    }

    fn rebuildIndex(self: *Scheduler) void {
        self.index = @splat(0);
        const mask = self.index.len - 1;
        for (1..domain_slots) |i| {
            const id: DomainId = @intCast(i);
            const key = self.domains[i].backing orelse continue;
            var slot = hashKey(key) & mask;
            while (self.index[slot] != 0) slot = (slot + 1) & mask;
            self.index[slot] = id;
        }
    }

    fn findIndex(self: *const Scheduler, key: u64) ?DomainId {
        const mask = self.index.len - 1;
        var slot = hashKey(key) & mask;
        var probes: usize = 0;
        while (probes < self.index.len) : (probes += 1) {
            const id = self.index[slot];
            if (id == 0) return null;
            if (id <= reserved_domain_count and self.domains[id].backing == key) return id;
            slot = (slot + 1) & mask;
        }
        return null;
    }

    /// Resolve the domain for `device` at `now_ms`. Unknown devices and table
    /// overflow map to domain 0 (unthrottled). Idle domains unused for 60 s
    /// with no logical/physical operations or live byte charges may be recycled.
    pub fn resolve(self: *Scheduler, device: ?disk_failure.StorageDevice, now_ms: i64) DomainId {
        const dev = device orelse return 0;
        const backing = dev.backing;
        if (self.last_device) |last| {
            if (last == backing) {
                const id = self.last_id;
                if (id != 0 and id <= reserved_domain_count and self.domains[id].backing == backing) {
                    if (now_ms > self.domains[id].last_active_ms) self.domains[id].last_active_ms = now_ms;
                    return id;
                }
            }
        }
        if (self.findIndex(backing)) |id| {
            if (now_ms > self.domains[id].last_active_ms) self.domains[id].last_active_ms = now_ms;
            self.last_device = backing;
            self.last_id = id;
            return id;
        }

        var chosen: ?DomainId = null;
        for (1..domain_slots) |i| {
            if (self.domains[i].backing == null) {
                chosen = @intCast(i);
                break;
            }
        }
        if (chosen == null) {
            var oldest_active: i64 = std.math.maxInt(i64);
            for (1..domain_slots) |i| {
                const d = &self.domains[i];
                if (d.hasLiveWork()) continue;
                if (d.last_active_ms <= now_ms and now_ms -| d.last_active_ms >= 60_000) {
                    if (d.last_active_ms <= oldest_active) {
                        oldest_active = d.last_active_ms;
                        chosen = @intCast(i);
                    }
                }
            }
        }
        if (chosen == null) {
            self.overflow_count +|= 1;
            self.last_device = null;
            return 0;
        }
        const id = chosen.?;
        const d = &self.domains[id];
        const recycled = d.backing != null;
        const old_generation = d.generation;
        d.* = .{};
        d.backing = backing;
        d.generation = if (recycled) blk: {
            const next = old_generation +% 1;
            break :blk if (next == 0) 1 else next;
        } else 1;
        const profile: Profile = if (dev.multi_device_pool) .multi_device_pool else .unknown;
        d.initForProfile(profile);
        d.last_active_ms = now_ms;
        self.rebuildIndex();
        // Invalidate the fast path whenever a domain is recycled.
        self.last_device = backing;
        self.last_id = id;
        return id;
    }

    pub fn setProfile(self: *Scheduler, id: DomainId, profile: Profile) void {
        if (id == 0 or id > reserved_domain_count) return;
        if (self.domains[id].backing == null) return;
        self.domains[id].applyProfile(profile);
    }

    pub fn domain(self: *Scheduler, id: DomainId) *StorageDomain {
        std.debug.assert(id <= reserved_domain_count);
        return &self.domains[id];
    }

    pub fn domainConst(self: *const Scheduler, id: DomainId) *const StorageDomain {
        std.debug.assert(id <= reserved_domain_count);
        return &self.domains[id];
    }

    fn recordDemand(d: *StorageDomain, now_ms: i64) void {
        if (d.last_foreground_demand_ms == null or now_ms > d.last_foreground_demand_ms.?) {
            d.last_foreground_demand_ms = now_ms;
        }
    }

    fn recordFastDemand(d: *StorageDomain, now_ms: i64) void {
        recordDemand(d, now_ms);
        if (d.last_fast_demand_ms == null or now_ms > d.last_fast_demand_ms.?) {
            d.last_fast_demand_ms = now_ms;
        }
    }

    fn recordLaneDemand(d: *StorageDomain, lane: Lane, now_ms: i64) void {
        switch (lane) {
            .fast_read => recordFastDemand(d, now_ms),
            .slow_read => recordDemand(d, now_ms),
            .write, .recheck => {},
        }
    }

    pub fn noteForegroundDemand(self: *Scheduler, id: DomainId, now_ms: i64) void {
        if (id == 0 or id > reserved_domain_count or !self.enabled) return;
        const d = &self.domains[id];
        if (d.backing == null) return;
        recordDemand(d, now_ms);
        if (now_ms > d.last_active_ms) d.last_active_ms = now_ms;
    }

    fn fastRule(d: *const StorageDomain, spans: u32) bool {
        const window = @as(u32, d.cwnd);
        const read_limit = d.readLimit();
        if (spans > read_limit) return d.totalOutstanding() == 0;
        const total = d.totalOutstanding();
        const read = d.readOutstanding();
        return total + spans <= window and read + spans <= read_limit;
    }

    fn slowRule(d: *const StorageDomain, spans: u32, now_ms: i64) bool {
        const effective_slow_limit = d.effectiveSlowLimit(now_ms);
        if (spans > effective_slow_limit) return d.totalOutstanding() == 0;
        return fastRule(d, spans) and d.outstanding[@backingInt(Lane.slow_read)] + spans <= effective_slow_limit;
    }

    fn recheckRecentAllow(d: *const StorageDomain, spans: u32, now_ms: i64) bool {
        if (d.foregroundRecent(now_ms)) {
            if (d.outstanding[@backingInt(Lane.recheck)] > 0) return false;
            if (d.last_recheck_grant_ms) |last| {
                if (now_ms -| last < 250) return false;
            }
            const total = d.totalOutstanding();
            const window = @as(u32, d.cwnd);
            // A single progress grant per 250 ms; oversized pieces may run
            // only when the device has no other logical work.
            return total == 0 or total + spans <= window;
        }
        const window = @as(u32, d.cwnd);
        const read_limit = d.readLimit();
        if (spans > read_limit) return d.totalOutstanding() == 0;
        const total = d.totalOutstanding();
        const read = d.readOutstanding();
        return total + spans <= window and read + spans <= read_limit;
    }

    fn allowRead(d: *const StorageDomain, lane: Lane, spans: u32, now_ms: i64) bool {
        return switch (lane) {
            .write => true,
            .fast_read => fastRule(d, spans),
            .slow_read => slowRule(d, spans, now_ms),
            .recheck => recheckRecentAllow(d, spans, now_ms),
        };
    }

    /// Pure admission predicate (no charge, no demand timestamp update).
    pub fn canAdmit(self: *const Scheduler, id: DomainId, lane: Lane, spans: u32, now_ms: i64) bool {
        if (id == 0 or id > reserved_domain_count or !self.enabled) return true;
        const d = &self.domains[id];
        if (d.backing == null) return true;
        return allowRead(d, lane, @max(spans, 1), now_ms);
    }

    fn noteDenied(d: *StorageDomain, lane: Lane, spans: u32) void {
        d.deferred[@backingInt(lane)] +|= spans;
        if (lane == .slow_read) {
            d.slow_delay.noteDenial();
        } else {
            d.read_delay.noteDenial();
        }
    }

    /// Side-effect-free (apart from recording foreground demand/denials)
    /// admission probe for deferral checks before allocating payloads.
    pub fn probeAdmit(self: *Scheduler, id: DomainId, lane: Lane, spans: u32, now_ms: i64) bool {
        const count = @max(spans, 1);
        if (id == 0 or id > reserved_domain_count or !self.enabled) return true;
        const d = &self.domains[id];
        if (d.backing == null) return true;
        if (lane == .fast_read or lane == .slow_read) {
            recordLaneDemand(d, lane, now_ms);
            if (now_ms > d.last_active_ms) d.last_active_ms = now_ms;
        }
        if (allowRead(d, lane, count, now_ms)) return true;
        noteDenied(d, lane, count);
        return false;
    }

    fn chargeTarget(self: *Scheduler, charge: Charge) ?*StorageDomain {
        if (charge.domain == 0 or charge.domain > reserved_domain_count or !self.enabled) return null;
        const d = &self.domains[charge.domain];
        if (d.backing == null or d.generation != charge.generation) return null;
        return d;
    }

    fn chargeBytesField(d: *StorageDomain, lane: Lane) *usize {
        return switch (lane) {
            .write => &d.write_bytes,
            .recheck => &d.recheck_bytes,
            .fast_read, .slow_read => &d.seed_read_bytes,
        };
    }

    fn addChargeBytes(d: *StorageDomain, lane: Lane, bytes: usize) void {
        if (bytes == 0) return;
        const field = chargeBytesField(d, lane);
        field.* +|= bytes;
    }

    fn subChargeBytes(d: *StorageDomain, lane: Lane, bytes: usize) void {
        if (bytes == 0) return;
        const field = chargeBytesField(d, lane);
        std.debug.assert(field.* >= bytes);
        field.* -= bytes;
    }

    /// Commit one charge after every charge in the set passed evaluation.
    fn commitChargeAdmit(self: *Scheduler, charge: Charge, lane: Lane, now_ms: i64) void {
        const d = self.chargeTarget(charge) orelse return;
        const count = @max(charge.spans, 1);
        recordLaneDemand(d, lane, now_ms);
        if (lane == .recheck and d.foregroundRecent(now_ms)) {
            d.last_recheck_grant_ms = now_ms;
        }
        d.outstanding[@backingInt(lane)] +|= count;
        d.admitted[@backingInt(lane)] +|= count;
        addChargeBytes(d, lane, charge.bytes);
        if (now_ms > d.last_active_ms) d.last_active_ms = now_ms;
    }

    /// Try to admit `spans` logical operations on `lane`. On success the
    /// charge is recorded and must be released with `releaseAdmitted` or a
    /// `Charge`/`ChargeSet` release.
    pub fn tryAdmit(self: *Scheduler, id: DomainId, lane: Lane, spans: u32, now_ms: i64) bool {
        const count = @max(spans, 1);
        if (id == 0 or id > reserved_domain_count or !self.enabled) return true;
        const d = &self.domains[id];
        if (d.backing == null) return true;
        if (lane == .write) {
            self.admitUnconditional(id, lane, count, now_ms);
            return true;
        }
        if (lane == .fast_read or lane == .slow_read) {
            recordLaneDemand(d, lane, now_ms);
            if (now_ms > d.last_active_ms) d.last_active_ms = now_ms;
        }
        if (!allowRead(d, lane, count, now_ms)) {
            noteDenied(d, lane, count);
            return false;
        }
        if (lane == .recheck and d.foregroundRecent(now_ms)) {
            d.last_recheck_grant_ms = now_ms;
        }
        d.outstanding[@backingInt(lane)] +|= count;
        d.admitted[@backingInt(lane)] +|= count;
        if (now_ms > d.last_active_ms) d.last_active_ms = now_ms;
        return true;
    }

    /// Committed writes, fsyncs, and other unconditional lanes always enter.
    pub fn admitUnconditional(self: *Scheduler, id: DomainId, lane: Lane, spans: u32, now_ms: i64) void {
        self.admitChargeUnconditional(.{
            .domain = id,
            .generation = if (id != 0 and id <= reserved_domain_count) self.domains[id].generation else 0,
            .spans = spans,
        }, lane, now_ms);
    }

    pub fn admitChargeUnconditional(self: *Scheduler, charge: Charge, lane: Lane, now_ms: i64) void {
        const d = self.chargeTarget(charge) orelse return;
        const count = @max(charge.spans, 1);
        recordLaneDemand(d, lane, now_ms);
        d.outstanding[@backingInt(lane)] +|= count;
        d.admitted[@backingInt(lane)] +|= count;
        addChargeBytes(d, lane, charge.bytes);
        if (now_ms > d.last_active_ms) d.last_active_ms = now_ms;
    }

    pub fn releaseAdmitted(self: *Scheduler, id: DomainId, lane: Lane, spans: u32) void {
        if (id == 0 or id > reserved_domain_count or !self.enabled) return;
        const d = &self.domains[id];
        if (d.backing == null) return;
        const count = @max(spans, 1);
        const idx = @backingInt(lane);
        std.debug.assert(d.outstanding[idx] >= count);
        d.outstanding[idx] -= count;
    }

    pub fn releaseChargedSpans(self: *Scheduler, charge: Charge, lane: Lane) void {
        if (charge.domain == 0 or charge.domain > reserved_domain_count or !self.enabled) return;
        const d = &self.domains[charge.domain];
        if (d.backing == null or d.generation != charge.generation) return;
        const count = @max(charge.spans, 1);
        const idx = @backingInt(lane);
        std.debug.assert(d.outstanding[idx] >= count);
        d.outstanding[idx] -= count;
    }

    pub fn releaseChargedBytes(self: *Scheduler, charge: Charge, lane: Lane) void {
        if (charge.domain == 0 or charge.domain > reserved_domain_count or !self.enabled) return;
        const d = &self.domains[charge.domain];
        if (d.backing == null or d.generation != charge.generation) return;
        subChargeBytes(d, lane, charge.bytes);
    }

    pub fn releaseCharged(self: *Scheduler, charge: Charge, lane: Lane) void {
        self.releaseChargedSpans(charge, lane);
        self.releaseChargedBytes(charge, lane);
    }

    // ── Physical accounting ──────────────────────────────

    pub fn onPhysicalStart(self: *Scheduler, id: DomainId, lane: Lane, now_us: u64) Sample {
        return self.onPhysicalStartTracked(id, lane, now_us, 0, 0, false);
    }

    pub fn onPhysicalStartTracked(
        self: *Scheduler,
        id: DomainId,
        lane: Lane,
        now_us: u64,
        torrent_id: u32,
        file_index: u32,
        track_file: bool,
    ) Sample {
        if (id == 0 or id > reserved_domain_count or !self.enabled) {
            return .{ .domain = id, .lane = lane, .started_us = now_us };
        }
        const d = &self.domains[id];
        if (d.backing == null) {
            return .{ .domain = id, .lane = lane, .started_us = now_us };
        }
        d.physical[@backingInt(lane)] += 1;
        d.peak_physical = @max(d.peak_physical, d.totalPhysical());
        const sampled = if (lane == .write)
            false
        else if (lane == .slow_read)
            d.decideSampledSlow(now_us)
        else
            d.decideSampled(now_us);
        return .{
            .domain = id,
            .generation = d.generation,
            .lane = lane,
            .started_us = now_us,
            .sampled = sampled,
            .torrent_id = torrent_id,
            .file_index = file_index,
            .track_file = track_file,
        };
    }

    pub fn onPhysicalRollback(self: *Scheduler, sample: Sample) void {
        if (sample.domain == 0 or sample.domain > reserved_domain_count or !self.enabled) return;
        if (sample.generation == 0) return;
        const d = &self.domains[sample.domain];
        if (d.backing == null or d.generation != sample.generation) return;
        const idx = @backingInt(sample.lane);
        std.debug.assert(d.physical[idx] > 0);
        d.physical[idx] -= 1;
    }

    pub fn onPhysicalComplete(self: *Scheduler, sample: Sample, now_us: u64, valid_success: bool) void {
        if (sample.domain == 0 or sample.domain > reserved_domain_count or !self.enabled) return;
        if (sample.generation == 0) return;
        const d = &self.domains[sample.domain];
        if (d.backing == null or d.generation != sample.generation) return;
        const idx = @backingInt(sample.lane);
        std.debug.assert(d.physical[idx] > 0);
        d.physical[idx] -= 1;
        if (!valid_success or sample.lane == .write) return;
        if (now_us < sample.started_us) {
            if (sample.lane == .slow_read) {
                d.slow_delay.resetEpoch();
            } else {
                d.read_delay.resetEpoch();
            }
            return;
        }
        var latency = now_us - sample.started_us;
        if (latency == 0) {
            d.zero_us_hits +|= 1;
            latency = 1;
        }
        const clamped: u32 = @intCast(@min(latency, std.math.maxInt(u32)));
        const now_us_i: i64 = @intCast(@min(now_us / std.time.us_per_ms, std.math.maxInt(i64)));

        if (sample.track_file and (sample.lane == .fast_read or sample.lane == .slow_read)) {
            self.recordFileLatency(
                sample.domain,
                sample.generation,
                sample.torrent_id,
                sample.file_index,
                clamped,
                now_us_i,
            );
        }
        if (!sample.sampled) return;

        const is_slow = sample.lane == .slow_read;
        if (is_slow) d.slow_cwnd = std.math.clamp(d.slow_cwnd, 1, d.slowMaxCwnd());
        const slow_cap = d.slowMaxCwnd();
        const delay = if (is_slow) &d.slow_delay else &d.read_delay;
        const cwnd_ptr = if (is_slow) &d.slow_cwnd else &d.cwnd;
        const min_cwnd = if (is_slow) @as(u16, 1) else d.min_cwnd;
        const max_cwnd = if (is_slow) slow_cap else d.max_cwnd;
        const allow_growth = if (is_slow)
            now_us_i >= d.suppress_slow_growth_until_ms
        else
            now_us_i >= d.suppress_growth_until_ms;
        const outcome = delay.record(
            now_us,
            clamped,
            d.profile,
            cwnd_ptr,
            min_cwnd,
            max_cwnd,
            if (is_slow) d.outstanding[@backingInt(Lane.slow_read)] else d.totalOutstanding(),
            allow_growth,
        );
        d.slow_cwnd = std.math.clamp(d.slow_cwnd, 1, d.slowMaxCwnd());
        if (outcome.congested or outcome.decreased) {
            d.full_sample_until_us = now_us +| std.time.us_per_s;
        }
    }

    pub fn onPhysicalTimeout(self: *Scheduler, sample: Sample, now_ms: i64) void {
        if (sample.domain == 0 or sample.domain > reserved_domain_count or !self.enabled) return;
        if (sample.generation == 0) return;
        const d = &self.domains[sample.domain];
        if (d.backing == null or d.generation != sample.generation) return;
        if (sample.lane == .slow_read) {
            d.slow_cwnd = @max(@as(u16, 1), d.slow_cwnd / 2);
            d.slow_delay.healthy_since_decrease = 0;
            d.suppress_slow_growth_until_ms = now_ms +| std.time.ms_per_s;
            if (d.profile != .multi_device_pool) {
                d.suppress_growth_until_ms = now_ms +| std.time.ms_per_s;
                d.full_sample_until_us = @as(u64, @intCast(@max(now_ms, 0))) *| std.time.us_per_ms +| std.time.us_per_s;
                d.cwnd = @max(d.min_cwnd, d.cwnd / 2);
                d.slow_cwnd = std.math.clamp(d.slow_cwnd, 1, d.slowMaxCwnd());
                d.read_delay.healthy_since_decrease = 0;
            }
            return;
        }
        d.suppress_growth_until_ms = now_ms +| std.time.ms_per_s;
        d.full_sample_until_us = @as(u64, @intCast(@max(now_ms, 0))) *| std.time.us_per_ms +| std.time.us_per_s;
        d.cwnd = @max(d.min_cwnd, d.cwnd / 2);
        d.slow_cwnd = std.math.clamp(d.slow_cwnd, 1, d.slowMaxCwnd());
        d.read_delay.healthy_since_decrease = 0;
    }
};

// ── Tests ─────────────────────────────────────────────────

const testing = std.testing;

test "scheduler maps unknown device to domain 0 and separates backing devices" {
    var sched: Scheduler = .{};
    try testing.expectEqual(@as(DomainId, 0), sched.resolve(null, 0));
    const a = disk_failure.StorageDevice{ .backing = 10, .mount = 100 };
    const b = disk_failure.StorageDevice{ .backing = 20, .mount = 100 };
    const ida = sched.resolve(a, 1_000);
    const idb = sched.resolve(b, 1_000);
    try testing.expect(ida != 0 and idb != 0);
    try testing.expect(ida != idb);
    try testing.expectEqual(ida, sched.resolve(a, 2_000));
}

test "delay controller backs off on queueing delay and ramps when healthy" {
    var ctrl: DelayController = .{};
    var cwnd: u16 = 64;
    const min_cwnd: u16 = 4;
    const max_cwnd: u16 = 256;

    // Build a fast baseline of 100 us.
    for (0..10) |i| {
        const now_us = 1_000_000 + i * 2_500;
        _ = ctrl.record(now_us, 100, .unknown, &cwnd, min_cwnd, max_cwnd, 64, true);
    }
    try testing.expect(ctrl.baselineUs() <= 100);
    const before = cwnd;
    // Sustained high queueing delay collapses cwnd (at most once per epoch).
    var now: u64 = 1_100_000;
    for (0..8) |i| {
        now += 2_500;
        _ = ctrl.record(now, 20_000, .unknown, &cwnd, min_cwnd, max_cwnd, 64, true);
        if (i % 4 == 0) try testing.expect(cwnd <= before);
    }
    try testing.expect(cwnd < before);
}

test "delay controller records zero latency as one microsecond" {
    var sched: Scheduler = .{};
    const id = sched.resolve(.{ .backing = 77, .mount = 77 }, 1_000);
    const sample = sched.onPhysicalStart(id, .fast_read, 500);
    sched.onPhysicalComplete(sample, 500, true);
    try testing.expectEqual(@as(u64, 1), sched.domains[id].zero_us_hits);
    try testing.expectEqual(@as(u32, 1), sched.domains[id].read_delay.baselineUs());
    try testing.expectEqual(@as(u32, 0), sched.domains[id].totalPhysical());
}

test "charge set keeps inline entries and releases exact counts" {
    var sched: Scheduler = .{};
    const id = sched.resolve(.{ .backing = 1, .mount = 1 }, 0);
    try testing.expect(sched.tryAdmit(id, .fast_read, 2, 0));
    const gen = sched.domains[id].generation;
    var set: ChargeSet = .{};
    try set.add(testing.allocator, .{ .domain = id, .generation = gen, .spans = 1 });
    try set.add(testing.allocator, .{ .domain = id, .generation = gen, .spans = 1 });
    try testing.expectEqual(@as(u8, 1), set.count);
    set.releaseAll(&sched, .fast_read, testing.allocator);
    try testing.expectEqual(@as(u32, 0), sched.domains[id].outstanding[1]);
    try testing.expectEqual(@as(u32, 0), sched.domains[id].totalOutstanding());
}
