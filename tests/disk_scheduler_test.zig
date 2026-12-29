//! Deterministic tests for the adaptive per-domain disk scheduler
//! (Phase 1A/1B): delay controller, domain mapping/recycling, admission,
//! physical accounting, watchdog rollback/timeout, and SimIO service queues.

const std = @import("std");
const varuna = @import("varuna");
const testing = std.testing;
const posix = @import("posix_compat");
const net = @import("net_compat");
const sim_io_mod = varuna.io.sim_io;
const SimIO = sim_io_mod.SimIO;
const ds = varuna.io.disk_scheduler;
const disk_failure = varuna.io.disk_failure;
const StorageDevice = disk_failure.StorageDevice;
const Clock = varuna.runtime.Clock;
const EventLoopOf = varuna.io.event_loop.EventLoopOf;
const EL = EventLoopOf(SimIO);
const Hasher = varuna.io.hasher.Hasher;
const Sha1 = varuna.crypto.Sha1;
const Bitfield = varuna.bitfield.Bitfield;
const Session = varuna.torrent.session.Session;
const seed_handler = varuna.io.seed_handler;
const disk_io = varuna.io.disk_io;
const disk_deadline = varuna.io.disk_deadline;
const ifc = varuna.io.io_interface;

const ns_per_us = std.time.ns_per_us;
const ns_per_ms = std.time.ns_per_ms;

fn initLoop(allocator: std.mem.Allocator, config: sim_io_mod.Config) !EL {
    var el = try EL.initBareWithIO(allocator, try SimIO.init(allocator, config), 0);
    el.hasher = try Hasher.simInit(allocator, 0);
    el.clock = Clock.simAtSecs(1_000_000);
    el.encryption_mode = .disabled;
    return el;
}

fn cleanupLoop(el: *EL) void {
    seed_handler.dropQueuedResponses(el);
    for (0..el.peer_initialized) |i| {
        const slot: u16 = @intCast(i);
        if (el.peers[slot].state != .free) el.removePeer(slot);
    }
    seed_handler.dropQueuedResponses(el);
}

fn pump(el: *EL, total_ns: u64, step_ns: u64) !void {
    var done: u64 = 0;
    while (done < total_ns) {
        const step = @min(step_ns, total_ns - done);
        el.clock.advanceNs(@intCast(step));
        try el.io.advance(step);
        try el.tick();
        done += step;
    }
}

fn fillPattern(bytes: []u8, seed: u8) void {
    for (bytes, 0..) |*b, i| b.* = @truncate(i *% 31 +% seed);
}

fn buildSingleFileTorrent(
    allocator: std.mem.Allocator,
    name: []const u8,
    file_len: u64,
    piece_length: u32,
    piece_count: u32,
) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try buf.appendSlice(allocator, "d4:infod6:lengthi");
    try buf.print(allocator, "{d}e4:name{d}:{s}12:piece lengthi{d}e6:pieces{d}:", .{
        file_len, name.len, name, piece_length, piece_count * 20,
    });
    // Valid-length placeholder hashes; seed-only tests that never hash do not
    // consult them. Recheck fixtures overwrite them with real hashes below.
    for (0..piece_count * 20) |_| try buf.append(allocator, 0);
    try buf.appendSlice(allocator, "ee");
    return buf.toOwnedSlice(allocator);
}

fn buildMultiFileTorrent(
    allocator: std.mem.Allocator,
    file_name: []const u8,
    file_count: u32,
    file_len: u64,
    piece_length: u32,
    piece_count: u32,
) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try buf.appendSlice(allocator, "d4:infod5:filesl");
    for (0..file_count) |i| {
        try buf.print(allocator, "d6:lengthi{d}e4:pathl", .{file_len});
        if (i == 0) {
            try buf.print(allocator, "{d}:{s}ee", .{ file_name.len, file_name });
        } else {
            var name_buf: [32]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buf, "{s}{d}", .{ file_name, i });
            try buf.print(allocator, "{d}:{s}ee", .{ name.len, name });
        }
    }
    try buf.appendSlice(allocator, "e4:name4:root12:piece lengthi");
    try buf.print(allocator, "{d}e6:pieces{d}:", .{ piece_length, piece_count * 20 });
    for (0..piece_count * 20) |_| try buf.append(allocator, 0);
    try buf.appendSlice(allocator, "ee");
    return buf.toOwnedSlice(allocator);
}

fn serveRequest(el: *EL, slot: u16, piece_index: u32, block_offset: u32, block_length: u32) void {
    var payload: [12]u8 = @splat(0);
    std.mem.writeInt(u32, payload[0..4], piece_index, .big);
    std.mem.writeInt(u32, payload[4..8], block_offset, .big);
    std.mem.writeInt(u32, payload[8..12], block_length, .big);
    seed_handler.servePieceRequest(el, slot, &payload);
}

const SeedLoop = struct {
    allocator: std.mem.Allocator,
    el: EL,
    session: Session,
    complete: Bitfield,
    fds: [1]posix.fd_t,
    devices: [1]?StorageDevice,
    data: []u8,
    tid: varuna.io.types.TorrentId,

    fn init(
        allocator: std.mem.Allocator,
        piece_count: u32,
        piece_length: u32,
        device: StorageDevice,
        fd: posix.fd_t,
        config: sim_io_mod.Config,
    ) !SeedLoop {
        const data = try allocator.alloc(u8, piece_length * piece_count);
        errdefer allocator.free(data);
        fillPattern(data, 3);
        const torrent = try buildSingleFileTorrent(allocator, "seed.bin", data.len, piece_length, piece_count);
        defer allocator.free(torrent);
        const session = try Session.load(allocator, torrent, "/tmp");
        errdefer session.deinit(allocator);
        var complete = try Bitfield.init(allocator, piece_count);
        errdefer complete.deinit(allocator);
        for (0..piece_count) |i| try complete.set(@intCast(i));

        var el = try initLoop(allocator, config);
        errdefer el.deinit();
        try el.io.setFileBytes(fd, data);

        const self = SeedLoop{
            .allocator = allocator,
            .el = el,
            .session = session,
            .complete = complete,
            .fds = .{fd},
            .devices = .{device},
            .data = data,
            .tid = 0,
        };
        var result = self;
        result.tid = try result.el.addTorrentContext(.{
            .session = &result.session,
            .shared_fds = &result.fds,
            .shared_file_devices = &result.devices,
            .complete_pieces = &result.complete,
            .info_hash = result.session.metainfo.info_hash,
            .peer_id = @splat(0),
        });
        return result;
    }

    fn deinit(self: *SeedLoop) void {
        cleanupLoop(&self.el);
        self.el.deinit();
        self.complete.deinit(self.allocator);
        self.session.deinit(self.allocator);
        self.allocator.free(self.data);
    }

    fn request(self: *SeedLoop, slot: u16, piece_index: u32, block_offset: u32, block_length: u32) void {
        self.el.peers[slot] = .{ .state = .active_recv_header, .torrent_id = self.tid, .peer_interested = true, .am_choking = false, .send_stalled = true };
        self.el.markActivePeer(slot);
        serveRequest(&self.el, slot, piece_index, block_offset, block_length);
    }
};

fn buildRecheckSession(
    allocator: std.mem.Allocator,
    piece_count: u32,
    piece_length: u32,
) !struct { session: Session, data: []u8, data_root: []const u8 } {
    const data = try allocator.alloc(u8, piece_length * piece_count);
    errdefer allocator.free(data);
    fillPattern(data, 9);
    const hashes = try allocator.alloc(u8, piece_count * 20);
    defer allocator.free(hashes);
    for (0..piece_count) |i| {
        Sha1.hash(data[i * piece_length ..][0..piece_length], hashes[i * 20 ..][0..20], .{});
    }
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try buf.appendSlice(allocator, "d4:infod6:lengthi");
    try buf.print(allocator, "{d}e4:name11:recheck.bin12:piece lengthi{d}e6:pieces{d}:", .{
        data.len, piece_length, piece_count * 20,
    });
    try buf.appendSlice(allocator, hashes[0 .. piece_count * 20]);
    try buf.appendSlice(allocator, "ee");
    const torrent = try buf.toOwnedSlice(allocator);
    defer allocator.free(torrent);
    const session = try Session.load(allocator, torrent, "/tmp");
    return .{ .session = session, .data = data, .data_root = "/tmp" };
}

// ── 1. Delay controller mechanics and zero-delay handling ────

test "disk scheduler: zero-delay completions never underflow and stay fast-stable" {
    var sched: ds.Scheduler = .{};
    const device = StorageDevice{ .backing = 0x101, .mount = 0x101 };
    const id = sched.resolve(device, 1_000);
    try testing.expect(id != 0);
    for (0..100) |i| {
        const now_us = 1_000_000 + i * 1_000;
        const sample = sched.onPhysicalStart(id, .fast_read, now_us);
        sched.onPhysicalComplete(sample, now_us, true);
    }
    const d = sched.domain(id);
    try testing.expectEqual(@as(u32, 0), d.totalPhysical());
    try testing.expect(d.zero_us_hits >= 16);
    try testing.expectEqual(@as(u32, 1), d.read_delay.baselineUs());
    try testing.expect(d.read_delay.isFastStable(d.profile));
    try testing.expectEqual(@as(u16, 8), d.cwnd);
}

test "disk scheduler: single outlier does not collapse cwnd; burst backs off then recovers" {
    var ctrl: ds.DelayController = .{};
    var cwnd: u16 = 64;
    const min_cwnd: u16 = 4;
    const max_cwnd: u16 = 256;

    // Establish a 200us fast baseline across several epochs.
    var now_us: u64 = 1_000_000;
    for (0..40) |_| {
        now_us += 2_500;
        _ = ctrl.record(now_us, 200, .unknown, &cwnd, min_cwnd, max_cwnd, 64, true);
    }
    const baseline_cwnd = cwnd;
    try testing.expect(baseline_cwnd >= 64);

    // A single 5ms outlier followed by healthy samples must not collapse the
    // window: its EWMA contribution sits below the 2 * target backoff line.
    now_us += 2_500;
    _ = ctrl.record(now_us, 5_000, .unknown, &cwnd, min_cwnd, max_cwnd, 64, true);
    for (0..32) |_| {
        now_us += 2_500;
        _ = ctrl.record(now_us, 200, .unknown, &cwnd, min_cwnd, max_cwnd, 64, true);
    }
    try testing.expect(cwnd >= baseline_cwnd);

    // A sustained slow burst (2 virtual seconds) collapses the window.
    const before_burst = cwnd;
    var t: u64 = 0;
    while (t < 2 * std.time.us_per_s) : (t += 2_500) {
        now_us += 2_500;
        _ = ctrl.record(now_us, 20_000, .unknown, &cwnd, min_cwnd, max_cwnd, 64, true);
    }
    try testing.expect(cwnd < before_burst);

    // Recovery: healthy saturated epochs ramp back above the collapsed window.
    const after_burst = cwnd;
    for (0..120) |_| {
        now_us += 2_500;
        // Keep baseline recent with fast samples while reporting saturation.
        _ = ctrl.record(now_us, 200, .unknown, &cwnd, min_cwnd, max_cwnd, 64, true);
    }
    try testing.expect(cwnd > after_burst);
}

test "disk scheduler: multi_device_pool ramps above a single-drive window" {
    var sched: ds.Scheduler = .{};
    const id = sched.resolve(.{ .backing = 0xabc, .mount = 0xabc, .multi_device_pool = true }, 1_000);
    const d = sched.domain(id);
    try testing.expectEqual(ds.Profile.multi_device_pool, d.profile);
    d.cwnd = 4;
    d.min_cwnd = 4;
    var now_us: u64 = 1_000_000;
    // Eight parallel 10ms workers: saturated healthy epochs should grow the
    // window well past the initial single-drive-size value of four.
    for (0..400) |_| {
        now_us += 2_500;
        _ = d.read_delay.record(
            now_us,
            10_000,
            d.profile,
            &d.cwnd,
            d.min_cwnd,
            d.max_cwnd,
            d.cwnd,
            true,
        );
    }
    try testing.expect(d.cwnd > 4);
    try testing.expect(d.cwnd > 8);
}

// ── 2. Admission rules and domain table lifecycle ────────────

test "disk scheduler: oversized fragmented piece and >4-domain ChargeSet drain to zero" {
    var sched: ds.Scheduler = .{};
    const devs = [_]StorageDevice{
        .{ .backing = 1, .mount = 1 },
        .{ .backing = 2, .mount = 2 },
        .{ .backing = 3, .mount = 3 },
        .{ .backing = 4, .mount = 4 },
        .{ .backing = 5, .mount = 5 },
        .{ .backing = 6, .mount = 6 },
    };
    var ids: [6]ds.DomainId = undefined;
    for (&ids, devs) |*id, dev| {
        id.* = sched.resolve(dev, 1_000);
        sched.domain(id.*).cwnd = 2;
        sched.domain(id.*).min_cwnd = 2;
        sched.domain(id.*).max_cwnd = 8;
    }
    var charges: ds.ChargeSet = .{};
    for (ids) |id| {
        try charges.add(testing.allocator, .{
            .domain = id,
            .generation = sched.domain(id).generation,
            .spans = 1,
        });
    }
    try testing.expectEqual(@as(u8, 6), charges.count);
    try testing.expect(charges.extra != null);
    try testing.expect(charges.probeAll(&sched, .fast_read, 1_000));
    try testing.expect(charges.tryAdmitAll(&sched, .fast_read, 1_000));
    for (ids) |id| try testing.expectEqual(@as(u32, 1), sched.domain(id).outstanding[1]);
    charges.releaseAll(&sched, .fast_read, testing.allocator);
    for (ids) |id| try testing.expectEqual(@as(u32, 0), sched.domain(id).totalOutstanding());
}

test "disk scheduler: recheck grants are throttled under foreground demand" {
    var sched: ds.Scheduler = .{};
    const id = sched.resolve(.{ .backing = 7, .mount = 7 }, 1_000_000);
    const d = sched.domain(id);
    d.cwnd = 8;
    const now: i64 = 1_000_000;
    d.last_recheck_grant_ms = now;
    // Foreground read admitted at t0.
    try testing.expect(sched.tryAdmit(id, .fast_read, 1, now));
    // Recheck denied while a recent foreground read and grant wait dominate.
    sched.noteForegroundDemand(id, now);
    try testing.expect(!sched.tryAdmit(id, .recheck, 1, now));
    // After 250ms and with room, a single progress grant is allowed.
    sched.noteForegroundDemand(id, now + 250);
    try testing.expect(sched.tryAdmit(id, .recheck, 1, now + 250));
    // A second recheck cannot start while one is outstanding.
    sched.noteForegroundDemand(id, now + 260);
    try testing.expect(!sched.tryAdmit(id, .recheck, 1, now + 260));
    sched.releaseAdmitted(id, .recheck, 1);
    // After the first finishes, the next grant waits for the interval.
    sched.noteForegroundDemand(id, now + 300);
    try testing.expect(!sched.tryAdmit(id, .recheck, 1, now + 300));
    sched.noteForegroundDemand(id, now + 500);
    try testing.expect(sched.tryAdmit(id, .recheck, 1, now + 500));
    sched.releaseAdmitted(id, .recheck, 1);
    sched.releaseAdmitted(id, .fast_read, 1);
    try testing.expectEqual(@as(u32, 0), d.totalOutstanding());
}

test "disk scheduler: table exhaustion and idle recycling preserve generation" {
    var sched: ds.Scheduler = .{};
    var ids: [64]ds.DomainId = undefined;
    for (&ids, 0..) |*id, i| {
        id.* = sched.resolve(.{ .backing = 10_000 + i, .mount = 10_000 + i }, 1_000);
        try testing.expect(id.* != 0);
    }
    // All 64 slots active; 65th overflows to domain 0.
    const overflow = sched.resolve(.{ .backing = 99_999, .mount = 99_999 }, 1_000);
    try testing.expectEqual(@as(ds.DomainId, 0), overflow);
    try testing.expectEqual(@as(u64, 1), sched.overflow_count);

    // Keep one domain active with a logical charge; even after 60s idle it
    // must not be evicted.
    const active_id = ids[0];
    try testing.expect(sched.tryAdmit(active_id, .write, 1, 1_000));
    const now: i64 = 1_000 + 120_000;
    const recycled = sched.resolve(.{ .backing = 99_999, .mount = 99_999 }, now);
    try testing.expect(recycled != 0);
    try testing.expect(recycled != active_id);
    try testing.expectEqual(@as(?u64, 10_000), sched.domain(active_id).backing);
    try testing.expectEqual(@as(u32, 1), sched.domain(active_id).totalOutstanding());
    sched.releaseAdmitted(active_id, .write, 1);

    // A fresh generation invalidates old samples, even when a live
    // replacement-generation operation is physically outstanding.
    const new_domain = sched.domain(recycled);
    try testing.expect(new_domain.generation >= 2);
    const live = sched.onPhysicalStart(recycled, .fast_read, 10);
    try testing.expectEqual(@as(u32, 1), sched.domain(recycled).totalPhysical());
    const stale = ds.Sample{
        .domain = recycled,
        .generation = new_domain.generation - 1,
        .lane = .fast_read,
        .started_us = 1,
    };
    sched.onPhysicalComplete(stale, 2, true);
    try testing.expectEqual(@as(u32, 1), sched.domain(recycled).totalPhysical());
    sched.onPhysicalComplete(live, 20, true);
    try testing.expectEqual(@as(u32, 0), sched.domain(recycled).totalPhysical());
}

test "disk scheduler: atomic multi-domain grant rollback leaves allowed domain untouched" {
    var sched: ds.Scheduler = .{};
    const now: i64 = 1_000_000;
    const id1 = sched.resolve(.{ .backing = 801, .mount = 801 }, now);
    const id2 = sched.resolve(.{ .backing = 802, .mount = 802 }, now);
    const d1 = sched.domain(id1);
    const d2 = sched.domain(id2);
    d1.cwnd = 8;
    d2.cwnd = 8;
    sched.noteForegroundDemand(id1, now);
    sched.noteForegroundDemand(id2, now);
    d1.last_recheck_grant_ms = now - 1_000;
    d1.admitted[@backingInt(ds.Lane.recheck)] = 7;
    // Domain 2 has a full write window, so its recheck grant is denied.
    d2.outstanding[@backingInt(ds.Lane.write)] = 8;

    var charges: ds.ChargeSet = .{};
    try charges.add(testing.allocator, .{ .domain = id1, .generation = d1.generation, .spans = 1 });
    try charges.add(testing.allocator, .{ .domain = id2, .generation = d2.generation, .spans = 1 });
    try testing.expect(!charges.tryAdmitAll(&sched, .recheck, now));

    try testing.expectEqual(@as(?i64, now - 1_000), d1.last_recheck_grant_ms);
    try testing.expectEqual(@as(u64, 7), d1.admitted[@backingInt(ds.Lane.recheck)]);
    try testing.expectEqual(@as(u32, 0), d1.outstanding[@backingInt(ds.Lane.recheck)]);
    try testing.expectEqual(@as(u64, 0), d1.deferred[@backingInt(ds.Lane.recheck)]);
    try testing.expectEqual(@as(u32, 0), d2.outstanding[@backingInt(ds.Lane.recheck)]);
    try testing.expectEqual(@as(?i64, null), d2.last_recheck_grant_ms);
    charges.discard(testing.allocator);
}

test "disk scheduler: setProfile preserves live accounting and clamps cwnd" {
    var sched: ds.Scheduler = .{};
    const now: i64 = 1_000;
    const id = sched.resolve(.{ .backing = 803, .mount = 803 }, now);
    const d = sched.domain(id);
    d.cwnd = 64;
    try testing.expect(sched.tryAdmit(id, .fast_read, 2, now));
    sched.admitUnconditional(id, .write, 1, now);
    const sample = sched.onPhysicalStart(id, .fast_read, 1_000_000);
    sched.setProfile(id, .unknown); // limits: min 2, max 128 -> cwnd stays 64
    try testing.expectEqual(ds.Profile.unknown, d.profile);
    try testing.expectEqual(@as(u32, 2), d.outstanding[@backingInt(ds.Lane.fast_read)]);
    try testing.expectEqual(@as(u32, 1), d.outstanding[@backingInt(ds.Lane.write)]);
    try testing.expectEqual(@as(u32, 1), d.physical[@backingInt(ds.Lane.fast_read)]);
    sched.setProfile(id, .unknown);
    d.cwnd = 200;
    sched.setProfile(id, .rotational); // max 16 clamps cwnd
    try testing.expectEqual(@as(u16, 16), d.cwnd);
    try testing.expectEqual(@as(u32, 2), d.outstanding[@backingInt(ds.Lane.fast_read)]);
    sched.onPhysicalComplete(sample, 1_001_000, true);
    sched.releaseAdmitted(id, .fast_read, 2);
    sched.releaseAdmitted(id, .write, 1);
    try testing.expectEqual(@as(u32, 0), d.totalOutstanding());
    try testing.expectEqual(@as(u32, 0), d.totalPhysical());
}

// ── 2b. 5th-domain write OOM must not underflow live write charges ──

test "disk scheduler: startPieceWrite OOM charging fifth domain leaves writes intact" {
    const allocator = testing.allocator;
    const file_count = 5;
    const file_len: u64 = 64;
    const piece_len: u32 = @intCast(file_len * file_count);
    const fds = [_]posix.fd_t{ 110, 111, 112, 113, 114 };
    const devs = [_]?StorageDevice{
        .{ .backing = 901, .mount = 901 },
        .{ .backing = 902, .mount = 902 },
        .{ .backing = 903, .mount = 903 },
        .{ .backing = 904, .mount = 904 },
        .{ .backing = 905, .mount = 905 },
    };
    const torrent = try buildMultiFileTorrent(allocator, "w", file_count, file_len, piece_len, 1);
    defer allocator.free(torrent);
    const session = try Session.load(allocator, torrent, "/tmp");
    defer session.deinit(allocator);

    var el = try initLoop(allocator, .{ .hostility = .none });
    defer el.deinit();
    const tid = try el.addTorrentContext(.{
        .session = &session,
        .shared_fds = &fds,
        .shared_file_devices = &devs,
        .info_hash = session.metainfo.info_hash,
        .peer_id = @splat(0),
    });
    const now_ms = el.clock.monotonicMs();
    var ids: [file_count]ds.DomainId = undefined;
    for (devs, 0..) |dev, i| {
        ids[i] = el.disk_scheduler.resolve(dev, now_ms);
        try testing.expect(ids[i] != 0);
    }
    for (ids[0..4]) |id| el.disk_scheduler.admitUnconditional(id, .write, 2, now_ms);

    const saved_allocator = el.allocator;
    var fail = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 1 });
    el.allocator = fail.allocator();
    defer el.allocator = saved_allocator;
    const buf = try el.allocator.alloc(u8, piece_len);
    @memset(buf, 0);
    disk_io.startPieceWrite(&el, tid, 0, 0, buf);

    for (ids[0..4]) |id| {
        try testing.expectEqual(@as(u32, 2), el.disk_scheduler.domain(id).outstanding[@backingInt(ds.Lane.write)]);
        try testing.expectEqual(@as(u64, 2), el.disk_scheduler.domain(id).admitted[@backingInt(ds.Lane.write)]);
    }
    try testing.expectEqual(@as(u32, 0), el.disk_scheduler.domain(ids[4]).outstanding[@backingInt(ds.Lane.write)]);
}

// ── 3. Independent NVMe + HDD isolation in EventLoopOf(SimIO) ─

test "disk scheduler: NVMe seed read is not throttled by saturated HDD rechecks" {
    const allocator = testing.allocator;
    const piece_len: u32 = 256;
    const hdd_fd: posix.fd_t = 80;
    const nvme_fd: posix.fd_t = 81;

    // The shared-loop fixture below owns both torrents.
    const session_h = try buildRecheckSession(allocator, 32, piece_len);
    defer session_h.session.deinit(allocator);
    defer allocator.free(session_h.data);
    const session_n = try buildRecheckSession(allocator, 1, piece_len);
    defer session_n.session.deinit(allocator);
    defer allocator.free(session_n.data);

    var el = try initLoop(allocator, .{ .hostility = .none, .pending_capacity = 4096 });
    defer el.deinit();
    defer cleanupLoop(&el);

    try el.io.setDiskQueue(1, 64);
    try el.io.setDiskQueue(2, 1);
    try el.io.setFileDiskProfile(hdd_fd, .{ .queue_id = 2, .read_ns = 25 * ns_per_ms });
    try el.io.setFileDiskProfile(nvme_fd, .{ .queue_id = 1, .read_ns = 200 * ns_per_us });
    try el.io.setFileBytes(hdd_fd, session_h.data);
    try el.io.setFileBytes(nvme_fd, session_n.data);

    var complete_h = try Bitfield.init(allocator, 32);
    defer complete_h.deinit(allocator);
    for (0..32) |i| try complete_h.set(@intCast(i));
    var complete_n = try Bitfield.init(allocator, 1);
    defer complete_n.deinit(allocator);
    try complete_n.set(0);

    const hdd_devs = [_]?StorageDevice{.{ .backing = 202, .mount = 202 }};
    const nvme_devs = [_]?StorageDevice{.{ .backing = 101, .mount = 101 }};
    const hdd_fds = [_]posix.fd_t{hdd_fd};
    const nvme_fds = [_]posix.fd_t{nvme_fd};
    const tid_h = try el.addTorrentContext(.{
        .session = &session_h.session,
        .shared_fds = &hdd_fds,
        .shared_file_devices = &hdd_devs,
        .complete_pieces = &complete_h,
        .info_hash = session_h.session.metainfo.info_hash,
        .peer_id = @splat(1),
    });
    const tid_n = try el.addTorrentContext(.{
        .session = &session_n.session,
        .shared_fds = &nvme_fds,
        .shared_file_devices = &nvme_devs,
        .complete_pieces = &complete_n,
        .info_hash = session_n.session.metainfo.info_hash,
        .peer_id = @splat(2),
    });

    el.peers[0] = .{ .state = .active_recv_header, .torrent_id = tid_h, .peer_interested = true, .am_choking = false, .send_stalled = true };
    el.peers[1] = .{ .state = .active_recv_header, .torrent_id = tid_n, .peer_interested = true, .am_choking = false, .send_stalled = true };
    el.markActivePeer(0);
    el.markActivePeer(1);

    // Fill the HDD read window: seven single-span fast reads are admitted,
    // the rest are deferred until slots free.
    for (0..32) |i| serveRequest(&el, 0, @intCast(i), 0, piece_len);
    try testing.expectEqual(@as(usize, 7), el.pending_reads.items.len);

    const hdd_id = el.disk_scheduler.resolve(.{ .backing = 202, .mount = 202 }, el.clock.monotonicMs());
    const nvme_id = el.disk_scheduler.resolve(.{ .backing = 101, .mount = 101 }, el.clock.monotonicMs());
    try testing.expect(hdd_id != 0 and nvme_id != 0 and hdd_id != nvme_id);
    const hdd_d = el.disk_scheduler.domain(hdd_id);
    // Give the slow lane room to show actual congestion backoff while the
    // waiting HDD requests rotate onto it.
    hdd_d.cwnd = 64;
    hdd_d.slow_cwnd = 8;
    const hdd_slow_start = hdd_d.slow_cwnd;

    // Introduce an NVMe read while the HDD domain is saturated.
    const nvme_start = el.io.now_ns;
    serveRequest(&el, 1, 0, 0, piece_len);
    try testing.expectEqual(@as(usize, 8), el.pending_reads.items.len);

    // Within 5ms the NVMe read must complete while HDD reads are still queued.
    var nvme_done_ns: ?u64 = null;
    var t: u64 = 0;
    while (t < 5 * ns_per_ms) : (t += 100 * ns_per_us) {
        el.clock.advanceNs(100 * ns_per_us);
        try el.io.advance(100 * ns_per_us);
        try el.tick();
        if (nvme_done_ns == null and el.seed_cache.hasAnyWindow(.{ .torrent_id = tid_n, .piece_index = 0 })) {
            nvme_done_ns = el.io.now_ns - nvme_start;
        }
    }
    try testing.expect(nvme_done_ns != null);
    try testing.expect(nvme_done_ns.? <= 5 * ns_per_ms);
    try testing.expect(el.pending_reads.items.len > 0);
    try testing.expect(el.disk_scheduler.domain(nvme_id).totalOutstanding() == 0);
    try testing.expect(el.disk_scheduler.domain(hdd_id).totalOutstanding() > 0);

    // Let the HDD settle while the NVMe domain's window stays untouched.
    try pump(&el, 2_500 * ns_per_ms, 1 * ns_per_ms);
    try testing.expectEqual(@as(u16, 8), el.disk_scheduler.domain(nvme_id).cwnd);
    try testing.expectEqual(@as(u32, 0), el.disk_scheduler.domain(hdd_id).totalOutstanding());
    try testing.expectEqual(@as(u32, 0), el.disk_scheduler.domain(hdd_id).totalPhysical());
    try testing.expectEqual(@as(u32, 0), el.disk_scheduler.domain(nvme_id).totalOutstanding());
    try testing.expectEqual(@as(u32, 0), el.disk_scheduler.domain(nvme_id).totalPhysical());

    // Now the HDD file has demoted to the slow lane; give that lane a high
    // window and contend it so the active lane itself visibly backs off.
    try testing.expectEqual(ds.Lane.slow_read, el.disk_scheduler.classifyRead(hdd_id, tid_h, 0, el.clock.monotonicMs()));
    hdd_d.cwnd = 64;
    hdd_d.slow_cwnd = 8;
    for (0..16) |i| el.invalidateSeedCacheForPiece(tid_h, @intCast(i));
    for (0..16) |i| serveRequest(&el, 0, @intCast(i), 0, piece_len);
    try testing.expectEqual(@as(usize, 8), el.pending_reads.items.len);
    try pump(&el, 2_500 * ns_per_ms, 1 * ns_per_ms);
    try testing.expect(hdd_d.slow_delay.total_samples > 0);
    try testing.expect(hdd_d.slow_cwnd < hdd_slow_start);
    try testing.expectEqual(@as(u32, 0), hdd_d.totalOutstanding());
    try testing.expectEqual(@as(u32, 0), hdd_d.totalPhysical());
}

// ── 4. mergerfs resolved branch isolation ────────────────────

test "disk scheduler: mergerfs branches with same mount stay isolated by backing" {
    var sched: ds.Scheduler = .{};
    const slow = StorageDevice{ .backing = 1, .mount = 100 };
    const fast = StorageDevice{ .backing = 2, .mount = 100 };
    const slow_id = sched.resolve(slow, 1_000);
    const fast_id = sched.resolve(fast, 1_000);
    try testing.expect(slow_id != fast_id);
    // Slow branch converges low under queueing delay.
    const slow_d = sched.domain(slow_id);
    slow_d.cwnd = 8;
    var now_us: u64 = 1_000_000;
    // Establish a 30ms baseline, then apply sustained 200ms queueing delay.
    for (0..80) |i| {
        now_us += 1_000;
        const sample = sched.onPhysicalStart(slow_id, .fast_read, now_us);
        const latency_us: u64 = if (i < 8) 30_000 else 200_000;
        sched.onPhysicalComplete(sample, now_us + latency_us, true);
    }
    try testing.expect(slow_d.cwnd < 8);
    // Fast branch on the same mount keeps its own window and admits at once.
    try testing.expect(sched.tryAdmit(fast_id, .fast_read, 1, 1_000_010));
    const fast_d = sched.domain(fast_id);
    try testing.expectEqual(@as(u16, 8), fast_d.cwnd);
    try testing.expectEqual(@as(u64, 0), fast_d.deferred[1]);
}

// ── 5. SimIO service-capacity queues and RAID scaling ────────

test "disk scheduler: SimIO earliest-available-worker queue honors capacity" {
    var io = try SimIO.init(testing.allocator, .{ .hostility = .none });
    defer io.deinit();
    try io.setDiskQueue(0, 8);
    try io.setDiskQueue(1, 1);
    const fd8: posix.fd_t = 60;
    const fd1: posix.fd_t = 61;
    try io.setFileBytes(fd8, "abcdefgh");
    try io.setFileBytes(fd1, "abcdefgh");
    try io.setFileDiskProfile(fd8, .{ .queue_id = 0, .read_ns = 10 * ns_per_ms });
    try io.setFileDiskProfile(fd1, .{ .queue_id = 1, .read_ns = 10 * ns_per_ms });

    const Trial = struct {
        result: ?usize = null,
        completion: ifc.Completion = .{},
        fn done(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
            const t: *@This() = @ptrCast(@alignCast(ud.?));
            t.result = result.read catch 0;
            return .disarm;
        }
    };
    var bytes: [8]u8 = @splat(0);
    var trials: [8]Trial = @splat(.{});
    var completions: [8]ifc.Completion = @splat(.{});
    for (0..8) |i| {
        try io.read(.{ .fd = fd8, .buf = &bytes, .offset = 0 }, &completions[i], &trials[i], Trial.done);
    }
    // With eight workers all eight reads finish at 10ms, not 80ms.
    try io.advance(10 * ns_per_ms);
    for (trials) |trial| try testing.expectEqual(@as(?usize, 8), trial.result);

    // One worker serializes two 10ms reads to 10ms and 20ms.
    var t0: Trial = .{};
    var t1: Trial = .{};
    var c0: ifc.Completion = .{};
    var c1: ifc.Completion = .{};
    try io.read(.{ .fd = fd1, .buf = &bytes, .offset = 0 }, &c0, &t0, Trial.done);
    try io.read(.{ .fd = fd1, .buf = &bytes, .offset = 0 }, &c1, &t1, Trial.done);
    try io.advance(10 * ns_per_ms);
    try testing.expect(t0.result != null);
    try testing.expect(t1.result == null);
    try io.advance(10 * ns_per_ms);
    try testing.expect(t1.result != null);
}

// ── 6. Recheck fairness under continuous foreground demand ───

test "disk scheduler: rotating recheck fill grants progress to both rechecks" {
    const allocator = testing.allocator;
    const piece_count: u32 = 4;
    const piece_len: u32 = 128;
    const fd: posix.fd_t = 82;
    var built = try buildRecheckSession(allocator, piece_count, piece_len);
    defer built.session.deinit(allocator);
    defer allocator.free(built.data);

    var el = try initLoop(allocator, .{ .hostility = .none });
    defer el.deinit();
    try el.io.setFileBytes(fd, built.data);
    const devs = [_]?StorageDevice{.{ .backing = 303, .mount = 303 }};
    const fds = [_]posix.fd_t{fd};

    const Done = struct {
        completed: bool = false,
        fn cb(rc: *EL.AsyncRecheck) void {
            const self: *@This() = @ptrCast(@alignCast(rc.caller_ctx.?));
            self.completed = true;
        }
    };
    var done0: Done = .{};
    var done1: Done = .{};
    try el.startRecheckOf(&built.session, &fds, &devs, 0, null, null, Done.cb, &done0);
    try el.startRecheckOf(&built.session, &fds, &devs, 1, null, null, Done.cb, &done1);

    const domain = el.disk_scheduler.resolve(.{ .backing = 303, .mount = 303 }, el.clock.monotonicMs());
    try testing.expect(domain != 0);

    // Continuous foreground demand for the whole run; each 250ms step lets
    // one recheck progress grant through.
    for (0..80) |_| {
        const step = 100 * ns_per_ms;
        el.clock.advanceNs(@intCast(step));
        try el.io.advance(step);
        el.disk_scheduler.noteForegroundDemand(domain, el.clock.monotonicMs());
        try el.tick();
        if (done0.completed and done1.completed) break;
    }
    try testing.expect(done0.completed);
    try testing.expect(done1.completed);
    try testing.expect(el.disk_scheduler.domain(domain).deferred[@backingInt(ds.Lane.recheck)] > 0);
    try testing.expectEqual(@as(u32, 0), el.disk_scheduler.domain(domain).totalOutstanding());
    try testing.expectEqual(@as(u32, 0), el.disk_scheduler.domain(domain).totalPhysical());

    const rc0 = el.rechecks.items[0];
    const rc1 = el.rechecks.items[1];
    try testing.expectEqual(piece_count, rc0.complete_pieces.count);
    try testing.expectEqual(piece_count, rc1.complete_pieces.count);
}

// ── 7. Oversized fragmented piece across two domains ─────────

test "disk scheduler: fragmented piece spanning two domains progresses and drains" {
    const allocator = testing.allocator;
    const file_count = 6;
    const file_len: u64 = 64;
    const piece_len: u32 = @intCast(file_len * file_count);
    const fds = [_]posix.fd_t{ 90, 91, 92, 93, 94, 95 };
    const devs = [_]?StorageDevice{
        .{ .backing = 501, .mount = 501 },
        .{ .backing = 501, .mount = 501 },
        .{ .backing = 501, .mount = 501 },
        .{ .backing = 502, .mount = 502 },
        .{ .backing = 502, .mount = 502 },
        .{ .backing = 502, .mount = 502 },
    };

    const torrent = try buildMultiFileTorrent(allocator, "f", file_count, file_len, piece_len, 1);
    defer allocator.free(torrent);
    const session = try Session.load(allocator, torrent, "/tmp");
    defer session.deinit(allocator);
    var complete = try Bitfield.init(allocator, 1);
    defer complete.deinit(allocator);
    try complete.set(0);

    var el = try initLoop(allocator, .{ .hostility = .none });
    defer el.deinit();
    defer cleanupLoop(&el);
    for (fds, 0..) |fd, i| {
        var part: [file_len]u8 = undefined;
        fillPattern(&part, @intCast(i));
        try el.io.setFileBytes(fd, &part);
    }
    const tid = try el.addTorrentContext(.{
        .session = &session,
        .shared_fds = &fds,
        .shared_file_devices = &devs,
        .complete_pieces = &complete,
        .info_hash = session.metainfo.info_hash,
        .peer_id = @splat(0),
    });
    el.peers[0] = .{ .state = .active_recv_header, .torrent_id = tid, .peer_interested = true, .am_choking = false, .send_stalled = true };

    const id_slow1 = el.disk_scheduler.resolve(.{ .backing = 501, .mount = 501 }, el.clock.monotonicMs());
    const id_slow2 = el.disk_scheduler.resolve(.{ .backing = 502, .mount = 502 }, el.clock.monotonicMs());
    for ([_]ds.DomainId{ id_slow1, id_slow2 }) |id| {
        const d = el.disk_scheduler.domain(id);
        d.cwnd = 2;
        d.min_cwnd = 2;
        d.max_cwnd = 8;
    }

    // Each domain sees 3 spans, larger than its read_limit (1), so only the
    // oversized-progress rule can admit this piece on an idle device.
    serveRequest(&el, 0, 0, 0, piece_len);
    try testing.expect(el.pending_reads.items.len == 1);
    try pump(&el, 5 * ns_per_ms, 100 * ns_per_us);
    try testing.expectEqual(@as(usize, 0), el.pending_reads.items.len);
    try testing.expect(el.seed_cache.hasAnyWindow(.{ .torrent_id = tid, .piece_index = 0 }));
    for ([_]ds.DomainId{ id_slow1, id_slow2 }) |id| {
        try testing.expectEqual(@as(u32, 0), el.disk_scheduler.domain(id).totalOutstanding());
        try testing.expectEqual(@as(u32, 0), el.disk_scheduler.domain(id).totalPhysical());
    }
}

test "disk scheduler: cancelled in-flight recheck drains charges and physical ops" {
    const allocator = testing.allocator;
    const piece_len: u32 = 64;
    const fd: posix.fd_t = 98;
    const built = try buildRecheckSession(allocator, 2, piece_len);
    defer built.session.deinit(allocator);
    defer allocator.free(built.data);

    var el = try initLoop(allocator, .{ .hostility = .none });
    defer el.deinit();
    try el.io.setDiskQueue(0, 1);
    try el.io.setFileDiskProfile(fd, .{ .queue_id = 0, .read_ns = 100 * ns_per_ms });
    try el.io.setFileBytes(fd, built.data);
    const devs = [_]?StorageDevice{.{ .backing = 703, .mount = 703 }};
    const fds = [_]posix.fd_t{fd};

    const Done = struct {
        fn cb(_: *EL.AsyncRecheck) void {}
    };
    try el.startRecheckOf(&built.session, &fds, &devs, 0, null, null, Done.cb, null);
    try pump(&el, 10 * ns_per_ms, 1 * ns_per_ms);
    const id = el.disk_scheduler.resolve(devs[0], el.clock.monotonicMs());
    try testing.expect(el.disk_scheduler.domain(id).totalOutstanding() > 0);
    try testing.expect(el.disk_scheduler.domain(id).totalPhysical() > 0);

    el.cancelAllRechecks();
    try pump(&el, 300 * ns_per_ms, 5 * ns_per_ms);
    try testing.expectEqual(@as(usize, 0), el.ending_rechecks.items.len);
    try testing.expectEqual(@as(u32, 0), el.disk_scheduler.domain(id).totalOutstanding());
    try testing.expectEqual(@as(u32, 0), el.disk_scheduler.domain(id).totalPhysical());
}

// ── 8. Rollback, short-read retry, cancel and hung-target ────

test "disk scheduler: watchdog rollback releases physical accounting" {
    const FakeIO = struct {
        fn cancel(_: *@This(), _: ifc.CancelOp, _: *ifc.Completion, _: ?*anyopaque, _: ifc.Callback) !void {}
    };
    const Watchdog = disk_deadline.WatchdogOf(FakeIO);
    var scheduler: ds.Scheduler = .{};
    var dog: Watchdog = .{ .timeout_ms = 1_000, .scheduler = &scheduler };
    const id = scheduler.resolve(.{ .backing = 601, .mount = 601 }, 1_000);
    const sample = scheduler.onPhysicalStart(id, .fast_read, 1_000);
    try testing.expectEqual(@as(u32, 1), scheduler.domain(id).totalPhysical());
    var target: ifc.Completion = .{};
    target.op = .{ .read = .{ .fd = 1, .buf = &.{}, .offset = 0 } };
    var watch: disk_deadline.Watch = .{};
    const Observed = struct {
        fn done(_: ?*anyopaque, _: *ifc.Completion, _: ifc.Result) ifc.CallbackAction {
            return .disarm;
        }
        fn timeout(_: ?*anyopaque) void {}
    };
    dog.watch(&watch, &target, null, Observed.done, null, Observed.timeout, 1_000, sample);
    dog.rollbackSubmit(&watch);
    try testing.expectEqual(@as(u32, 0), scheduler.domain(id).totalPhysical());
    try testing.expectEqual(@as(usize, 0), dog.active_count);
}

test "disk scheduler: short reads and cancelled rechecks drain to zero" {
    const allocator = testing.allocator;
    const piece_len: u32 = 64;
    const fd: posix.fd_t = 96;
    var built = try buildRecheckSession(allocator, 2, piece_len);
    defer built.session.deinit(allocator);
    defer allocator.free(built.data);

    var el = try initLoop(allocator, .{ .hostility = .{ .short_file = 1 } });
    defer el.deinit();
    try el.io.setFileBytes(fd, built.data);
    try el.io.setDiskQueue(0, 1);
    try el.io.setFileDiskProfile(fd, .{ .queue_id = 0, .read_ns = 100 * ns_per_us });
    const devs = [_]?StorageDevice{.{ .backing = 701, .mount = 701 }};
    const fds = [_]posix.fd_t{fd};

    const Done = struct {
        done: bool = false,
        fn cb(rc: *EL.AsyncRecheck) void {
            const self: *@This() = @ptrCast(@alignCast(rc.caller_ctx.?));
            self.done = true;
        }
    };
    var done: Done = .{};
    try el.startRecheckOf(&built.session, &fds, &devs, 0, null, null, Done.cb, &done);
    try pump(&el, 200 * ns_per_ms, 100 * ns_per_us);
    try testing.expect(done.done);
    const id = el.disk_scheduler.resolve(devs[0], el.clock.monotonicMs());
    try testing.expectEqual(@as(u32, 0), el.disk_scheduler.domain(id).totalOutstanding());
    try testing.expectEqual(@as(u32, 0), el.disk_scheduler.domain(id).totalPhysical());
    el.cancelAllRechecks();
}

test "disk scheduler: 1-piece recheck budget rotates progress fairly" {
    const allocator = testing.allocator;
    const piece_count: u32 = 4;
    const piece_len: u32 = 64;
    const fd: posix.fd_t = 120;
    const built = try buildRecheckSession(allocator, piece_count, piece_len);
    defer built.session.deinit(allocator);
    defer allocator.free(built.data);

    var el = try initLoop(allocator, .{ .hostility = .none });
    defer el.deinit();
    try el.io.setFileBytes(fd, built.data);
    el.recheck_budget.max_reads = 1;
    const devs = [_]?StorageDevice{.{ .backing = 821, .mount = 821 }};
    const fds = [_]posix.fd_t{fd};

    const Done = struct {
        done: bool = false,
        fn cb(rc: *EL.AsyncRecheck) void {
            const self: *@This() = @ptrCast(@alignCast(rc.caller_ctx.?));
            self.done = true;
        }
    };
    var done0: Done = .{};
    var done1: Done = .{};
    try el.startRecheckOf(&built.session, &fds, &devs, 0, null, null, Done.cb, &done0);
    try el.startRecheckOf(&built.session, &fds, &devs, 1, null, null, Done.cb, &done1);

    var saw_both_intermediate = false;
    for (0..800) |_| {
        const step = 100 * ns_per_us;
        el.clock.advanceNs(step);
        try el.io.advance(step);
        try el.tick();
        if (el.rechecks.items.len >= 2) {
            const rc0 = el.rechecks.items[0];
            const rc1 = el.rechecks.items[1];
            const p0 = rc0.complete_pieces.count;
            const p1 = rc1.complete_pieces.count;
            if (p0 > 0 and p1 > 0 and p0 < piece_count and p1 < piece_count) {
                saw_both_intermediate = true;
            }
        }
        if (done0.done and done1.done) break;
    }
    try testing.expect(saw_both_intermediate);
    try testing.expect(done0.done);
    try testing.expect(done1.done);
    try testing.expectEqual(piece_count, el.rechecks.items[0].complete_pieces.count);
    try testing.expectEqual(piece_count, el.rechecks.items[1].complete_pieces.count);
}

test "disk scheduler: NVMe foreground read finishes under 1 ms while HDD recheck runs" {
    const allocator = testing.allocator;
    const piece_len: u32 = 256;
    const hdd_fd: posix.fd_t = 121;
    const nvme_fd: posix.fd_t = 122;
    const hdd_built = try buildRecheckSession(allocator, 32, piece_len);
    defer hdd_built.session.deinit(allocator);
    defer allocator.free(hdd_built.data);
    const nvme_built = try buildRecheckSession(allocator, 1, piece_len);
    defer nvme_built.session.deinit(allocator);
    defer allocator.free(nvme_built.data);

    var el = try initLoop(allocator, .{ .hostility = .none, .pending_capacity = 4096 });
    defer el.deinit();
    defer cleanupLoop(&el);

    try el.io.setDiskQueue(1, 64);
    try el.io.setDiskQueue(2, 1);
    try el.io.setFileDiskProfile(hdd_fd, .{ .queue_id = 2, .read_ns = 25 * ns_per_ms });
    try el.io.setFileDiskProfile(nvme_fd, .{ .queue_id = 1, .read_ns = 200 * ns_per_us });
    try el.io.setFileBytes(hdd_fd, hdd_built.data);
    try el.io.setFileBytes(nvme_fd, nvme_built.data);

    const hdd_devs = [_]?StorageDevice{.{ .backing = 811, .mount = 811 }};
    const nvme_devs = [_]?StorageDevice{.{ .backing = 812, .mount = 812 }};
    const hdd_fds = [_]posix.fd_t{hdd_fd};
    const nvme_fds = [_]posix.fd_t{nvme_fd};

    const Done = struct {
        fn cb(_: *EL.AsyncRecheck) void {}
    };
    try el.startRecheckOf(&hdd_built.session, &hdd_fds, &hdd_devs, 0, null, null, Done.cb, null);

    var complete_n = try Bitfield.init(allocator, 1);
    defer complete_n.deinit(allocator);
    try complete_n.set(0);
    const tid_n = try el.addTorrentContext(.{
        .session = &nvme_built.session,
        .shared_fds = &nvme_fds,
        .shared_file_devices = &nvme_devs,
        .complete_pieces = &complete_n,
        .info_hash = nvme_built.session.metainfo.info_hash,
        .peer_id = @splat(2),
    });
    el.peers[0] = .{
        .state = .active_recv_header,
        .torrent_id = tid_n,
        .peer_interested = true,
        .am_choking = false,
        .send_stalled = true,
    };
    el.markActivePeer(0);

    const hdd_id = el.disk_scheduler.resolve(hdd_devs[0], el.clock.monotonicMs());
    const nvme_id = el.disk_scheduler.resolve(nvme_devs[0], el.clock.monotonicMs());
    try testing.expect(hdd_id != 0 and nvme_id != 0 and hdd_id != nvme_id);
    try testing.expect(el.disk_scheduler.domain(hdd_id).totalPhysical() > 0);
    try testing.expect(el.disk_scheduler.domain(hdd_id).totalOutstanding() > 0);

    const nvme_start = el.io.now_ns;
    serveRequest(&el, 0, 0, 0, piece_len);
    try testing.expectEqual(@as(usize, 1), el.pending_reads.items.len);
    var nvme_done_ns: ?u64 = null;
    var elapsed: u64 = 0;
    while (elapsed < ns_per_ms) : (elapsed += 100 * ns_per_us) {
        el.clock.advanceNs(100 * ns_per_us);
        try el.io.advance(100 * ns_per_us);
        try el.tick();
        if (el.seed_cache.hasAnyWindow(.{ .torrent_id = tid_n, .piece_index = 0 })) {
            nvme_done_ns = el.io.now_ns - nvme_start;
            break;
        }
    }
    try testing.expect(nvme_done_ns != null);
    try testing.expect(nvme_done_ns.? <= ns_per_ms);
    try testing.expect(!el.rechecks.items[0].done);
    try testing.expect(el.disk_scheduler.domain(hdd_id).totalPhysical() > 0);
    try testing.expectEqual(@as(u32, 0), el.disk_scheduler.domain(nvme_id).totalOutstanding());
    try testing.expectEqual(@as(u32, 0), el.disk_scheduler.domain(nvme_id).totalPhysical());

    el.cancelAllRechecks();
    try pump(&el, 200 * ns_per_ms, 5 * ns_per_ms);
}

test "disk scheduler: early-canceled target decrements physical without read sample" {
    const FakeIO = struct {
        held: ?struct {
            completion: *ifc.Completion,
            ud: ?*anyopaque,
            cb: ifc.Callback,
        } = null,

        pub fn cancel(self: *@This(), _: ifc.CancelOp, c: *ifc.Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
            self.held = .{ .completion = c, .ud = ud, .cb = cb };
        }

        fn completeCancel(self: *@This()) void {
            const h = self.held.?;
            self.held = null;
            _ = h.cb(h.ud, h.completion, .{ .cancel = {} });
        }
    };
    const Watchdog = disk_deadline.WatchdogOf(FakeIO);
    const Observed = struct {
        count: usize = 0,
        read_ok: bool = false,
        fn done(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.count += 1;
            self.read_ok = switch (result) {
                .read => |r| (r catch 0) == 4,
                else => false,
            };
            return .disarm;
        }
        fn timeout(_: ?*anyopaque) void {}
    };

    var scheduler: ds.Scheduler = .{};
    var clock: Clock = .simAtNs(1_000_000_000);
    var dog: Watchdog = .{ .timeout_ms = 1_000, .scheduler = &scheduler, .clock = &clock };
    const id = scheduler.resolve(.{ .backing = 831, .mount = 831 }, clock.monotonicMs());
    const sample = scheduler.onPhysicalStart(id, .fast_read, clock.monotonicUs());
    try testing.expectEqual(@as(u32, 1), scheduler.domain(id).totalPhysical());

    var target: ifc.Completion = .{};
    target.op = .{ .read = .{ .fd = 1, .buf = &.{}, .offset = 0 } };
    var watch: disk_deadline.Watch = .{};
    var observed: Observed = .{};
    dog.watch(&watch, &target, &observed, Observed.done, null, Observed.timeout, clock.monotonicMs(), sample);

    var fake_io: FakeIO = .{};
    dog.cancelWatch(&fake_io, &watch);
    try testing.expect(watch.cancel_submitted);
    clock.advanceNs(2 * ns_per_ms);
    _ = Watchdog.onTargetDone(&watch, &target, .{ .read = @as(anyerror!usize, 4) });
    try testing.expectEqual(@as(u32, 0), scheduler.domain(id).totalPhysical());
    try testing.expectEqual(@as(u32, 0), scheduler.domain(id).read_delay.total_samples);
    try testing.expectEqual(@as(u32, 0), scheduler.domain(id).read_delay.baselineUs());
    fake_io.completeCancel();
    try testing.expectEqual(@as(usize, 1), observed.count);
    try testing.expect(observed.read_ok);
}

test "disk scheduler: rechecks with trailing known-complete pieces complete together" {
    const allocator = testing.allocator;
    const piece_count: u32 = 6;
    const piece_len: u32 = 64;
    const fd: posix.fd_t = 123;
    const built = try buildRecheckSession(allocator, piece_count, piece_len);
    defer built.session.deinit(allocator);
    defer allocator.free(built.data);

    var known = try Bitfield.init(allocator, piece_count);
    defer known.deinit(allocator);
    try known.set(4);
    try known.set(5);

    var el = try initLoop(allocator, .{ .hostility = .none });
    defer el.deinit();
    try el.io.setFileBytes(fd, built.data);
    const devs = [_]?StorageDevice{.{ .backing = 851, .mount = 851 }};
    const fds = [_]posix.fd_t{fd};

    const Done = struct {
        done: bool = false,
        fn cb(rc: *EL.AsyncRecheck) void {
            const self: *@This() = @ptrCast(@alignCast(rc.caller_ctx.?));
            self.done = true;
        }
    };
    var done0: Done = .{};
    var done1: Done = .{};
    try el.startRecheckOf(&built.session, &fds, &devs, 0, &known, null, Done.cb, &done0);
    try el.startRecheckOf(&built.session, &fds, &devs, 1, &known, null, Done.cb, &done1);

    for (0..800) |_| {
        const step = 100 * ns_per_us;
        el.clock.advanceNs(step);
        try el.io.advance(step);
        try el.tick();
        if (done0.done and done1.done) break;
    }
    try testing.expect(done0.done);
    try testing.expect(done1.done);
    try testing.expectEqual(piece_count, el.rechecks.items[0].complete_pieces.count);
    try testing.expectEqual(piece_count, el.rechecks.items[1].complete_pieces.count);
    const id = el.disk_scheduler.resolve(devs[0], el.clock.monotonicMs());
    try testing.expectEqual(@as(u32, 0), el.disk_scheduler.domain(id).totalOutstanding());
    try testing.expectEqual(@as(u32, 0), el.disk_scheduler.domain(id).totalPhysical());
}

test "disk scheduler: t=0 samples still resample after a 16 second idle gap" {
    var sched: ds.Scheduler = .{};
    const id = sched.resolve(.{ .backing = 861, .mount = 861 }, 0);
    const d = sched.domain(id);
    for (0..16) |_| {
        const sample = sched.onPhysicalStart(id, .fast_read, 0);
        try testing.expect(sample.sampled);
        sched.onPhysicalComplete(sample, 0, true);
    }
    try testing.expect(d.read_delay.total_samples >= 16);
    try testing.expect(d.read_delay.isFastStable(d.profile));
    d.sample_counter = 0;
    const after = 16 * std.time.us_per_s;
    const sample = sched.onPhysicalStart(id, .fast_read, after);
    try testing.expect(sample.sampled);
}

test "disk scheduler: 16 second idle gap samples the first renewed read" {
    var sched: ds.Scheduler = .{};
    const id = sched.resolve(.{ .backing = 841, .mount = 841 }, 1_000);
    const d = sched.domain(id);
    var now_us: u64 = 1_000_000;
    for (0..64) |_| {
        now_us += 1_000;
        const sample = sched.onPhysicalStart(id, .fast_read, now_us);
        sched.onPhysicalComplete(sample, now_us, true);
        if (d.read_delay.isFastStable(d.profile)) break;
    }
    try testing.expect(d.read_delay.isFastStable(d.profile));
    // Force the sparse sampling path; the idle gap must override it.
    d.sample_counter = 0;
    const last = d.read_delay.last_sample_us;
    try testing.expect(last != 0);
    const after = last + ds.DelayController.history_us;
    const sample = sched.onPhysicalStart(id, .fast_read, after);
    try testing.expect(sample.sampled);
    sched.onPhysicalComplete(sample, after + 100, true);
    try testing.expectEqual(@as(u32, 100), d.read_delay.baselineUs());
}

test "disk scheduler: hung target keeps physical charge until its CQE arrives" {
    const allocator = testing.allocator;
    const piece_len: u32 = 64;
    const fd: posix.fd_t = 97;
    const device = StorageDevice{ .backing = 702, .mount = 702 };
    var seed = try SeedLoop.init(allocator, 1, piece_len, device, fd, .{
        .hostility = .none,
        .faults = .{ .read_latency_ns = 1 * std.time.ns_per_s, .uncancellable_disk = true },
    });
    defer seed.deinit();
    seed.el.disk_watchdog.timeout_ms = 25;

    seed.request(0, 0, 0, piece_len);
    const id = seed.el.disk_scheduler.resolve(device, seed.el.clock.monotonicMs());
    try testing.expect(id != 0);
    try testing.expect(seed.el.disk_scheduler.domain(id).totalPhysical() > 0);

    // Past the watchdog deadline: timeout is reported, but the uncancellable
    // target is still in the kernel so physical accounting stays charged.
    try pump(&seed.el, 40 * ns_per_ms, 1 * ns_per_ms);
    try testing.expect(seed.el.disk_scheduler.domain(id).totalPhysical() > 0);
    try testing.expect(seed.el.disk_scheduler.domain(id).totalOutstanding() > 0);

    // The original target CQE eventually returns with DiskIoTimeout.
    try pump(&seed.el, 1_100 * ns_per_ms, 5 * ns_per_ms);
    try testing.expectEqual(@as(u32, 0), seed.el.disk_scheduler.domain(id).totalPhysical());
    try testing.expectEqual(@as(u32, 0), seed.el.disk_scheduler.domain(id).totalOutstanding());
}

// ── 9. Phase 2: ReadHistory classifier, mixed-pool slow lane ─────

fn armSeedPeer(el: *EL, slot: u16, tid: varuna.io.types.TorrentId) void {
    el.peers[slot] = .{
        .state = .active_recv_header,
        .torrent_id = tid,
        .peer_interested = true,
        .am_choking = false,
        .send_stalled = true,
    };
    el.markActivePeer(slot);
}

fn pumpUntilCached(el: *EL, tid: varuna.io.types.TorrentId, piece_index: u32, max_ns: u64, step_ns: u64) !u64 {
    const start = el.io.now_ns;
    var waited: u64 = 0;
    while (waited < max_ns) {
        el.clock.advanceNs(@intCast(step_ns));
        try el.io.advance(step_ns);
        try el.tick();
        waited += step_ns;
        if (el.seed_cache.hasAnyWindow(.{ .torrent_id = tid, .piece_index = piece_index })) {
            return el.io.now_ns - start;
        }
    }
    return error.PieceNotCached;
}

fn percent95(values: []u64) u64 {
    std.mem.sort(u64, values, {}, std.sort.asc(u64));
    const idx = @min(values.len - 1, (values.len * 95) / 100);
    return values[idx];
}

test "disk scheduler phase2: ReadHistory classifies, expires after 30s, and evicts oldest" {
    var sched: ds.Scheduler = .{};
    const now: i64 = 1_000;
    const id = sched.resolve(.{ .backing = 0x501, .mount = 0x501, .multi_device_pool = true }, now);
    try testing.expect(id != 0);
    const gen = sched.domain(id).generation;

    // Mixed pools start on slow probation until proven fast.
    try testing.expectEqual(ds.Lane.slow_read, sched.classifyRead(id, 7, 0, now));
    sched.recordFileLatency(id, gen, 7, 0, 200, now);
    try testing.expectEqual(ds.Lane.slow_read, sched.classifyRead(id, 7, 0, now));
    sched.recordFileLatency(id, gen, 7, 0, 200, now + 10);
    try testing.expectEqual(ds.Lane.fast_read, sched.classifyRead(id, 7, 0, now + 20));

    // Demotion after two slow samples.
    sched.recordFileLatency(id, gen, 7, 0, 25_000, now + 30);
    try testing.expectEqual(ds.Lane.fast_read, sched.classifyRead(id, 7, 0, now + 40));
    sched.recordFileLatency(id, gen, 7, 0, 25_000, now + 50);
    try testing.expectEqual(ds.Lane.slow_read, sched.classifyRead(id, 7, 0, now + 60));

    // Repeated moderate latency demotes through the EWMA streak.
    sched.recordFileLatency(id, gen, 7, 1, 3_000, now);
    try testing.expectEqual(ds.Lane.slow_read, sched.classifyRead(id, 7, 1, now + 1));
    sched.recordFileLatency(id, gen, 7, 1, 3_000, now + 2);
    sched.recordFileLatency(id, gen, 7, 1, 3_000, now + 3);
    try testing.expectEqual(ds.Lane.slow_read, sched.classifyRead(id, 7, 1, now + 4));
    // Four consecutive EWMA samples >= 2 ms demote even without >4 ms spikes.
    sched.recordFileLatency(id, gen, 7, 2, 300, now);
    sched.recordFileLatency(id, gen, 7, 2, 300, now + 1);
    try testing.expectEqual(ds.Lane.fast_read, sched.classifyRead(id, 7, 2, now + 2));
    var moderate: i64 = now + 10;
    for (0..16) |_| {
        sched.recordFileLatency(id, gen, 7, 2, 3_000, moderate);
        moderate += 1;
    }
    try testing.expectEqual(ds.Lane.slow_read, sched.classifyRead(id, 7, 2, moderate));

    // Sub-millisecond samples cannot skip the EWMA demotion while the EWMA is
    // still >= 2 ms and the EWMA slow streak is armed.
    var demote_t: i64 = now;
    for (0..4) |_| {
        sched.recordFileLatency(id, gen, 8, 0, 3_000, demote_t);
        demote_t += 1;
    }
    try testing.expectEqual(ds.Lane.slow_read, sched.classifyRead(id, 8, 0, demote_t));
    sched.recordFileLatency(id, gen, 8, 0, 200, demote_t);
    demote_t += 1;
    sched.recordFileLatency(id, gen, 8, 0, 200, demote_t);
    demote_t += 1;
    try testing.expectEqual(ds.Lane.slow_read, sched.classifyRead(id, 8, 0, demote_t));

    // 30 s idle expires a promoted fast file back to the slow profile
    // default; a backward clock also treats history as stale.
    const exp_base = now + 100;
    sched.recordFileLatency(id, gen, 7, 3, 200, exp_base);
    sched.recordFileLatency(id, gen, 7, 3, 200, exp_base + 10);
    try testing.expectEqual(ds.Lane.fast_read, sched.classifyRead(id, 7, 3, exp_base + 20));
    const exp_last = exp_base + 10;
    try testing.expectEqual(ds.Lane.fast_read, sched.classifyRead(id, 7, 3, exp_last + ds.ReadHistory.expiry_ms - 1));
    try testing.expectEqual(ds.Lane.slow_read, sched.classifyRead(id, 7, 3, exp_last + ds.ReadHistory.expiry_ms));
    try testing.expectEqual(ds.Lane.slow_read, sched.classifyRead(id, 7, 3, exp_last - 1));

    // Five entries in one set evict the oldest with zero allocation.
    var evict_sched: ds.Scheduler = .{};
    const evict_id = evict_sched.resolve(.{ .backing = 0x503, .mount = 0x503, .multi_device_pool = true }, now);
    const evict_gen = evict_sched.domain(evict_id).generation;
    var evict_files: [5]u32 = undefined;
    var idx: usize = 0;
    var c: u32 = 0;
    const evict_set = ds.Scheduler.historySetIndex(evict_id, 99, 0);
    while (idx < 5) : (c += 1) {
        if (ds.Scheduler.historySetIndex(evict_id, 99, c) == evict_set) {
            evict_files[idx] = c;
            idx += 1;
        }
    }
    for (evict_files[0..4], 0..) |file, i| {
        const t = now + @as(i64, @intCast(i * 100));
        evict_sched.recordFileLatency(evict_id, evict_gen, 99, file, 200, t);
        evict_sched.recordFileLatency(evict_id, evict_gen, 99, file, 200, t + 1);
    }
    try testing.expectEqual(ds.Lane.fast_read, evict_sched.classifyRead(evict_id, 99, evict_files[0], now + 500));
    // The fifth entry replaced the oldest (first).
    evict_sched.recordFileLatency(evict_id, evict_gen, 99, evict_files[4], 200, now + 600);
    evict_sched.recordFileLatency(evict_id, evict_gen, 99, evict_files[4], 200, now + 601);
    try testing.expectEqual(ds.Lane.slow_read, evict_sched.classifyRead(evict_id, 99, evict_files[0], now + 700));
    try testing.expectEqual(ds.Lane.fast_read, evict_sched.classifyRead(evict_id, 99, evict_files[4], now + 700));
}

test "disk scheduler phase2: slow lane honors separate window and oversized progress" {
    var sched: ds.Scheduler = .{};
    const now: i64 = 5_000;
    const id = sched.resolve(.{ .backing = 0x511, .mount = 0x511, .multi_device_pool = true }, now);
    const d = sched.domain(id);
    d.cwnd = 16;
    d.slow_cwnd = 2;
    try testing.expect(sched.tryAdmit(id, .slow_read, 1, now));
    try testing.expect(sched.tryAdmit(id, .slow_read, 1, now));
    // Third slow read waits on slow_limit even though fast window has room.
    try testing.expect(!sched.tryAdmit(id, .slow_read, 1, now));
    try testing.expect(sched.tryAdmit(id, .fast_read, 4, now));
    try testing.expectEqual(@as(u32, 6), d.totalOutstanding());
    sched.releaseAdmitted(id, .slow_read, 1);
    sched.releaseAdmitted(id, .slow_read, 1);
    sched.releaseAdmitted(id, .fast_read, 4);
    // Oversized spans progress only when the device is otherwise idle.
    try testing.expect(sched.tryAdmit(id, .slow_read, 3, now));
    try testing.expectEqual(@as(u32, 3), d.totalOutstanding());
    sched.releaseAdmitted(id, .slow_read, 3);
    // Fast demand blocks rotational borrow; idle borrows up to readLimit.
    const rot = sched.resolve(.{ .backing = 0x512, .mount = 0x512 }, now);
    sched.setProfile(rot, .rotational);
    const rd = sched.domain(rot);
    rd.cwnd = 8;
    rd.slow_cwnd = 1;
    try testing.expect(sched.tryAdmit(rot, .slow_read, 4, now));
    try testing.expect(!sched.tryAdmit(rot, .slow_read, 4, now));
    sched.releaseAdmitted(rot, .slow_read, 4);
    // Fast demand blocks rotational slow borrow for 100 ms.
    try testing.expect(sched.tryAdmit(rot, .fast_read, 1, now));
    try testing.expect(!sched.tryAdmit(rot, .slow_read, 4, now));
    try testing.expect(sched.tryAdmit(rot, .slow_read, 4, now + 101));
    sched.releaseAdmitted(rot, .slow_read, 4);
    sched.releaseAdmitted(rot, .fast_read, 1);
}

test "disk scheduler phase2: canAcceptDownload caps write pressure per domain" {
    var sched: ds.Scheduler = .{};
    const now: i64 = 1_000;
    const id = sched.resolve(.{ .backing = 0x521, .mount = 0x521 }, now);
    try testing.expect(sched.canAcceptDownload(id, 1024, 10_000));
    const d = sched.domain(id);
    // Saturated by writes at the window limit.
    d.cwnd = 2;
    try testing.expect(sched.tryAdmit(id, .write, 2, now));
    try testing.expect(!sched.canAcceptDownload(id, 1024, 10_000));
    sched.releaseAdmitted(id, .write, 2);
    try testing.expect(sched.canAcceptDownload(id, 1024, 10_000));
    // Over half the global downstream limit on this one domain.
    const charge = ds.Charge{ .domain = id, .generation = d.generation, .spans = 1, .bytes = 600 };
    sched.admitChargeUnconditional(charge, .write, now);
    try testing.expectEqual(@as(usize, 600), d.write_bytes);
    try testing.expect(!sched.canAcceptDownload(id, 100, 1_000));
    try testing.expect(!sched.canAcceptDownload(id, 1, 1_000));
    sched.releaseCharged(charge, .write);
    try testing.expectEqual(@as(usize, 0), d.write_bytes);
    try testing.expect(sched.canAcceptDownload(id, 400, 1_000));
    // An idle domain may start a single oversized piece even above half the
    // downstream limit, so one large piece cannot starve forever.
    try testing.expect(sched.canAcceptDownload(id, 10_000, 10_000));
}

test "disk scheduler phase2: mixed multi-device pool isolates slow lane while hot reads and writes stay fast" {
    const allocator = testing.allocator;
    const piece_len: u32 = 64 * 1024;
    const file_len: u64 = 8 * piece_len; // two files -> 16 pieces
    const hot_fd: posix.fd_t = 201;
    const cold_fd: posix.fd_t = 202;
    const write_fd: posix.fd_t = 203;
    const dev = StorageDevice{ .backing = 0x2A0, .mount = 0x2A0, .multi_device_pool = true };

    const hot_data = try allocator.alloc(u8, file_len);
    defer allocator.free(hot_data);
    const cold_data = try allocator.alloc(u8, file_len);
    defer allocator.free(cold_data);
    fillPattern(hot_data, 1);
    fillPattern(cold_data, 2);
    const torrent = try buildMultiFileTorrent(allocator, "f", 2, file_len, piece_len, 16);
    defer allocator.free(torrent);
    const session = try Session.load(allocator, torrent, "/tmp");
    defer session.deinit(allocator);
    var complete = try Bitfield.init(allocator, 16);
    defer complete.deinit(allocator);
    for (0..16) |i| try complete.set(@intCast(i));

    var el = try initLoop(allocator, .{ .hostility = .none, .pending_capacity = 4096 });
    defer el.deinit();
    defer cleanupLoop(&el);

    try el.io.setDiskQueue(1, 32);
    try el.io.setDiskQueue(2, 1);
    try el.io.setFileDiskProfile(hot_fd, .{ .queue_id = 1, .read_ns = 200 * ns_per_us, .write_ns = 400 * ns_per_us });
    try el.io.setFileDiskProfile(cold_fd, .{ .queue_id = 2, .read_ns = 25 * ns_per_ms, .write_ns = 25 * ns_per_ms });
    try el.io.setFileBytes(hot_fd, hot_data);
    try el.io.setFileBytes(cold_fd, cold_data);

    const fds = [_]posix.fd_t{ hot_fd, cold_fd };
    const devs = [_]?StorageDevice{ dev, dev };
    const tid = try el.addTorrentContext(.{
        .session = &session,
        .shared_fds = &fds,
        .shared_file_devices = &devs,
        .complete_pieces = &complete,
        .info_hash = session.metainfo.info_hash,
        .peer_id = @splat(1),
    });
    armSeedPeer(&el, 0, tid); // cold
    armSeedPeer(&el, 1, tid); // hot

    const domain_id = el.disk_scheduler.resolve(dev, el.clock.monotonicMs());
    try testing.expect(domain_id != 0);
    try testing.expectEqual(ds.Profile.multi_device_pool, el.disk_scheduler.domain(domain_id).profile);

    // Prove the hot file fast with two 200us reads.
    serveRequest(&el, 1, 0, 0, piece_len);
    _ = try pumpUntilCached(&el, tid, 0, 5 * ns_per_ms, 20 * ns_per_us);
    el.invalidateSeedCacheForPiece(tid, 0);
    serveRequest(&el, 1, 1, 0, piece_len);
    _ = try pumpUntilCached(&el, tid, 1, 5 * ns_per_ms, 20 * ns_per_us);
    el.invalidateSeedCacheForPiece(tid, 1);
    try testing.expectEqual(
        ds.Lane.fast_read,
        el.disk_scheduler.classifyRead(domain_id, tid, 0, el.clock.monotonicMs()),
    );

    // Saturate the hidden cold queue through the same visible pool device.
    for (8..16) |i| serveRequest(&el, 0, @intCast(i), 0, piece_len);
    try testing.expectEqual(@as(usize, 2), el.pending_reads.items.len);

    // Write torrent also lives on the hidden fast device queue.
    const write_data = try allocator.alloc(u8, piece_len);
    defer allocator.free(write_data);
    fillPattern(write_data, 3);
    try el.io.setFileDiskProfile(write_fd, .{ .queue_id = 1, .read_ns = 200 * ns_per_us, .write_ns = 400 * ns_per_us });
    try el.io.setFileBytes(write_fd, write_data);
    const write_torrent = try buildSingleFileTorrent(allocator, "w.bin", piece_len, piece_len, 1);
    defer allocator.free(write_torrent);
    const write_session = try Session.load(allocator, write_torrent, "/tmp");
    defer write_session.deinit(allocator);
    const write_fds = [_]posix.fd_t{write_fd};
    const write_devs = [_]?StorageDevice{dev};
    const write_tid = try el.addTorrentContext(.{
        .session = &write_session,
        .shared_fds = &write_fds,
        .shared_file_devices = &write_devs,
        .info_hash = write_session.metainfo.info_hash,
        .peer_id = @splat(2),
    });

    var hot_lat: [12]u64 = undefined;
    var write_lat: [12]u64 = undefined;
    var max_cold: u32 = 0;
    const sampleCold = struct {
        fn check(el_: *EL, id: ds.DomainId, max: *u32) !void {
            const d = el_.disk_scheduler.domain(id);
            const slow_max: u32 = @max(1, @as(u32, d.cwnd) / 4);
            const limit = @max(@as(u32, 1), @min(@as(u32, d.slow_cwnd), slow_max));
            const cold = d.outstanding[@backingInt(ds.Lane.slow_read)];
            max.* = @max(max.*, cold);
            try testing.expect(cold <= limit);
        }
    }.check;

    for (0..12) |i| {
        const hp: u32 = @intCast(2 + (i % 6));
        el.invalidateSeedCacheForPiece(tid, hp);
        const wbuf = try allocator.alloc(u8, piece_len);
        fillPattern(wbuf, @intCast(i));
        const start = el.io.now_ns;
        disk_io.startPieceWrite(&el, write_tid, 0, 0, wbuf);
        serveRequest(&el, 1, hp, 0, piece_len);
        var hot_done: ?u64 = null;
        var waited: u64 = 0;
        while (waited < 5 * ns_per_ms) {
            el.clock.advanceNs(20 * ns_per_us);
            try el.io.advance(20 * ns_per_us);
            try el.tick();
            waited += 20 * ns_per_us;
            try sampleCold(&el, domain_id, &max_cold);
            if (hot_done == null and el.seed_cache.hasAnyWindow(.{ .torrent_id = tid, .piece_index = hp })) {
                hot_done = el.io.now_ns - start;
            }
            if (hot_done != null and el.pending_writes.count() == 0) break;
        }
        try testing.expect(hot_done != null);
        try testing.expectEqual(@as(u32, 0), el.pending_writes.count());
        hot_lat[i] = hot_done.?;
        write_lat[i] = el.io.now_ns - start;
        el.invalidateSeedCacheForPiece(tid, hp);
    }
    try testing.expect(percent95(&hot_lat) <= ns_per_ms);
    try testing.expect(percent95(&write_lat) <= 2 * ns_per_ms);

    // Let the cold queue drain while keeping the occupancy bound.
    var waited: u64 = 0;
    while (waited < 300 * ns_per_ms) {
        el.clock.advanceNs(ns_per_ms);
        try el.io.advance(ns_per_ms);
        try el.tick();
        waited += ns_per_ms;
        try sampleCold(&el, domain_id, &max_cold);
        if (el.pending_reads.items.len == 0) break;
    }
    try testing.expect(max_cold <= 4);
    const d = el.disk_scheduler.domain(domain_id);
    try testing.expect(d.deferred[@backingInt(ds.Lane.slow_read)] > 0);
    try testing.expectEqual(@as(u32, 0), d.totalOutstanding());
    try testing.expectEqual(@as(u32, 0), d.totalPhysical());
    try testing.expectEqual(@as(usize, 0), d.seed_read_bytes);
    try testing.expectEqual(@as(usize, 0), d.write_bytes);
}

test "disk scheduler phase2: cold archive storm backs off slow window without hurting fast throughput" {
    const allocator = testing.allocator;
    const piece_len: u32 = 64 * 1024;
    const file_len: u64 = 4 * piece_len; // 9 files -> 36 pieces
    const fast_fd: posix.fd_t = 211;
    const cold_fd: posix.fd_t = 212;
    const dev = StorageDevice{ .backing = 0x2B0, .mount = 0x2B0, .multi_device_pool = true };

    const fast_data = try allocator.alloc(u8, file_len);
    defer allocator.free(fast_data);
    const cold_data = try allocator.alloc(u8, file_len);
    defer allocator.free(cold_data);
    fillPattern(fast_data, 4);
    fillPattern(cold_data, 5);
    const torrent = try buildMultiFileTorrent(allocator, "f", 9, file_len, piece_len, 36);
    defer allocator.free(torrent);
    const session = try Session.load(allocator, torrent, "/tmp");
    defer session.deinit(allocator);
    var complete = try Bitfield.init(allocator, 36);
    defer complete.deinit(allocator);
    for (0..36) |i| try complete.set(@intCast(i));

    var el = try initLoop(allocator, .{ .hostility = .none, .pending_capacity = 4096 });
    defer el.deinit();
    defer cleanupLoop(&el);
    try el.io.setDiskQueue(1, 32);
    try el.io.setDiskQueue(2, 1);
    try el.io.setFileDiskProfile(fast_fd, .{ .queue_id = 1, .read_ns = 200 * ns_per_us });
    try el.io.setFileDiskProfile(cold_fd, .{ .queue_id = 2, .read_ns = 25 * ns_per_ms });
    try el.io.setFileBytes(fast_fd, fast_data);
    try el.io.setFileBytes(cold_fd, cold_data);

    // File 0 uses the fast fd; files 1..8 share the hidden cold fd.
    const fds = [_]posix.fd_t{ fast_fd, cold_fd, cold_fd, cold_fd, cold_fd, cold_fd, cold_fd, cold_fd, cold_fd };
    const devs = @as([9]?StorageDevice, @splat(dev));
    const tid = try el.addTorrentContext(.{
        .session = &session,
        .shared_fds = &fds,
        .shared_file_devices = &devs,
        .complete_pieces = &complete,
        .info_hash = session.metainfo.info_hash,
        .peer_id = @splat(3),
    });
    armSeedPeer(&el, 0, tid); // cold
    armSeedPeer(&el, 1, tid); // fast

    const domain_id = el.disk_scheduler.resolve(dev, el.clock.monotonicMs());
    const d = el.disk_scheduler.domain(domain_id);
    d.cwnd = 64;
    d.slow_cwnd = 8;

    // Prove file 0 fast.
    serveRequest(&el, 1, 0, 0, piece_len);
    _ = try pumpUntilCached(&el, tid, 0, 5 * ns_per_ms, 20 * ns_per_us);
    el.invalidateSeedCacheForPiece(tid, 0);
    serveRequest(&el, 1, 1, 0, piece_len);
    _ = try pumpUntilCached(&el, tid, 1, 5 * ns_per_ms, 20 * ns_per_us);
    el.invalidateSeedCacheForPiece(tid, 1);
    try testing.expectEqual(ds.Lane.fast_read, el.disk_scheduler.classifyRead(domain_id, tid, 0, el.clock.monotonicMs()));

    const runFast = struct {
        fn call(el_: *EL, tid_: varuna.io.types.TorrentId, piece_len_: u32) !u64 {
            for (0..4) |p| {
                el_.invalidateSeedCacheForPiece(tid_, @intCast(p));
                serveRequest(el_, 1, @intCast(p), 0, piece_len_);
            }
            const start = el_.io.now_ns;
            var waited: u64 = 0;
            while (waited < 5 * ns_per_ms) {
                el_.clock.advanceNs(10 * ns_per_us);
                try el_.io.advance(10 * ns_per_us);
                try el_.tick();
                waited += 10 * ns_per_us;
                var all = true;
                for (0..4) |p| {
                    if (!el_.seed_cache.hasAnyWindow(.{ .torrent_id = tid_, .piece_index = @intCast(p) })) all = false;
                }
                if (all) return el_.io.now_ns - start;
            }
            return error.FastPiecesStalled;
        }
    }.call;

    // Isolated fast reference.
    const fast_ref = try runFast(&el, tid, piece_len);
    for (0..4) |p| el.invalidateSeedCacheForPiece(tid, @intCast(p));

    // Eight cold files, one piece each, all share the single hidden worker.
    for (1..9) |file_idx| serveRequest(&el, 0, @intCast(file_idx * 4), 0, piece_len);
    try testing.expectEqual(@as(usize, 8), el.pending_reads.items.len);

    const fast_with_storm = try runFast(&el, tid, piece_len);
    try testing.expect(fast_with_storm * 95 <= fast_ref * 100);

    // With 8 serialized 25 ms reads the slow window backs off; fast stays fast.
    var waited: u64 = 0;
    while (waited < 400 * ns_per_ms) {
        el.clock.advanceNs(ns_per_ms);
        try el.io.advance(ns_per_ms);
        try el.tick();
        waited += ns_per_ms;
        if (d.totalOutstanding() == 0 and d.totalPhysical() == 0) break;
    }
    try testing.expect(d.slow_cwnd < 8);
    try testing.expectEqual(@as(u16, 64), d.cwnd);
    try testing.expectEqual(@as(u32, 0), d.totalOutstanding());
    try testing.expectEqual(@as(u32, 0), d.totalPhysical());
}

test "disk scheduler phase2: file migrates hot to cold and back with DiskProfile latency" {
    const allocator = testing.allocator;
    const piece_len: u32 = 64 * 1024;
    const piece_count: u32 = 4;
    const fd: posix.fd_t = 221;
    const dev = StorageDevice{ .backing = 0x2C0, .mount = 0x2C0, .multi_device_pool = true };
    const data = try allocator.alloc(u8, piece_len * piece_count);
    defer allocator.free(data);
    fillPattern(data, 6);
    const torrent = try buildSingleFileTorrent(allocator, "mig.bin", data.len, piece_len, piece_count);
    defer allocator.free(torrent);
    const session = try Session.load(allocator, torrent, "/tmp");
    defer session.deinit(allocator);
    var complete = try Bitfield.init(allocator, piece_count);
    defer complete.deinit(allocator);
    for (0..piece_count) |i| try complete.set(@intCast(i));

    var el = try initLoop(allocator, .{ .hostility = .none, .pending_capacity = 4096 });
    defer el.deinit();
    defer cleanupLoop(&el);
    try el.io.setDiskQueue(1, 8);
    try el.io.setDiskQueue(2, 1);
    try el.io.setFileDiskProfile(fd, .{ .queue_id = 1, .read_ns = 200 * ns_per_us });
    try el.io.setFileBytes(fd, data);
    const fds = [_]posix.fd_t{fd};
    const devs = [_]?StorageDevice{dev};
    const tid = try el.addTorrentContext(.{
        .session = &session,
        .shared_fds = &fds,
        .shared_file_devices = &devs,
        .complete_pieces = &complete,
        .info_hash = session.metainfo.info_hash,
        .peer_id = @splat(4),
    });
    armSeedPeer(&el, 0, tid);
    const domain_id = el.disk_scheduler.resolve(dev, el.clock.monotonicMs());
    const d = el.disk_scheduler.domain(domain_id);
    const readPiece = struct {
        fn call(el_: *EL, tid_: varuna.io.types.TorrentId, p: u32, piece_len_: u32, max_ns: u64) !void {
            el_.invalidateSeedCacheForPiece(tid_, p);
            serveRequest(el_, 0, p, 0, piece_len_);
            _ = try pumpUntilCached(el_, tid_, p, max_ns, 50 * ns_per_us);
            el_.invalidateSeedCacheForPiece(tid_, p);
        }
    }.call;

    // Fresh mixed-pool file starts on slow probation, then promotes fast.
    try testing.expectEqual(ds.Lane.slow_read, el.disk_scheduler.classifyRead(domain_id, tid, 0, el.clock.monotonicMs()));
    try readPiece(&el, tid, 0, piece_len, 5 * ns_per_ms);
    try readPiece(&el, tid, 1, piece_len, 5 * ns_per_ms);
    try testing.expectEqual(ds.Lane.fast_read, el.disk_scheduler.classifyRead(domain_id, tid, 0, el.clock.monotonicMs()));
    // A fast-lane read populates the main delay baseline.
    try readPiece(&el, tid, 0, piece_len, 5 * ns_per_ms);
    try testing.expect(d.read_delay.baselineUs() > 0);
    try testing.expect(d.read_delay.baselineUs() < 1_000);

    // File moves to a slow hidden queue: two 25 ms reads demote it.
    try el.io.setFileDiskProfile(fd, .{ .queue_id = 2, .read_ns = 25 * ns_per_ms });
    try readPiece(&el, tid, 2, piece_len, 50 * ns_per_ms);
    try testing.expectEqual(ds.Lane.fast_read, el.disk_scheduler.classifyRead(domain_id, tid, 0, el.clock.monotonicMs()));
    try readPiece(&el, tid, 3, piece_len, 50 * ns_per_ms);
    try testing.expectEqual(ds.Lane.slow_read, el.disk_scheduler.classifyRead(domain_id, tid, 0, el.clock.monotonicMs()));
    // Once demoted, slow completions feed only the slow controller.
    try testing.expect(d.slow_delay.total_samples >= 2);
    const fast_samples_before = d.read_delay.total_samples;
    try readPiece(&el, tid, 0, piece_len, 50 * ns_per_ms);
    try testing.expectEqual(fast_samples_before, d.read_delay.total_samples);
    try testing.expect(d.slow_delay.total_samples >= 3);

    // Back on the fast queue: fast reads promote it again once the EWMA has
    // also drained below the 2 ms demotion threshold.
    try el.io.setFileDiskProfile(fd, .{ .queue_id = 1, .read_ns = 200 * ns_per_us });
    var promotion_reads: u32 = 0;
    while (promotion_reads < 64) : (promotion_reads += 1) {
        try readPiece(&el, tid, promotion_reads % piece_count, piece_len, 5 * ns_per_ms);
        if (el.disk_scheduler.classifyRead(domain_id, tid, 0, el.clock.monotonicMs()) == .fast_read) break;
    }
    try testing.expect(promotion_reads >= 2);
    try testing.expect(promotion_reads < 64);
    try testing.expectEqual(ds.Lane.fast_read, el.disk_scheduler.classifyRead(domain_id, tid, 0, el.clock.monotonicMs()));
    try testing.expectEqual(@as(u32, 0), d.totalOutstanding());
    try testing.expectEqual(@as(u32, 0), d.totalPhysical());
}

test "disk scheduler phase2: download and web seed claims respect HDD write pressure while NVMe stays open" {
    const allocator = testing.allocator;
    const piece_len: u32 = 64 * 1024;
    const file_len: u64 = 3 * piece_len;
    const hdd_fd: posix.fd_t = 231;
    const nvme_fd: posix.fd_t = 232;
    const dev_hdd = StorageDevice{ .backing = 0x310, .mount = 0x310 };
    const dev_nvme = StorageDevice{ .backing = 0x311, .mount = 0x311 };

    const hdd_data = try allocator.alloc(u8, file_len);
    defer allocator.free(hdd_data);
    const nvme_data = try allocator.alloc(u8, file_len);
    defer allocator.free(nvme_data);
    fillPattern(hdd_data, 7);
    fillPattern(nvme_data, 8);
    const hdd_torrent = try buildSingleFileTorrent(allocator, "hdd.bin", file_len, piece_len, 3);
    defer allocator.free(hdd_torrent);
    const nvme_torrent = try buildSingleFileTorrent(allocator, "nvme.bin", file_len, piece_len, 3);
    defer allocator.free(nvme_torrent);
    const hdd_session = try Session.load(allocator, hdd_torrent, "/tmp");
    defer hdd_session.deinit(allocator);
    const nvme_session = try Session.load(allocator, nvme_torrent, "/tmp");
    defer nvme_session.deinit(allocator);
    var hdd_complete = try Bitfield.init(allocator, 3);
    defer hdd_complete.deinit(allocator);
    var nvme_complete = try Bitfield.init(allocator, 3);
    defer nvme_complete.deinit(allocator);
    var hdd_pt = try varuna.torrent.piece_tracker.PieceTracker.init(
        allocator,
        3,
        piece_len,
        file_len,
        &hdd_complete,
        0,
    );
    defer hdd_pt.deinit(allocator);

    var el = try initLoop(allocator, .{ .hostility = .none, .pending_capacity = 4096 });
    defer el.deinit();
    defer cleanupLoop(&el);
    try el.io.setDiskQueue(1, 8);
    try el.io.setDiskQueue(2, 1);
    try el.io.setFileDiskProfile(hdd_fd, .{ .queue_id = 2, .read_ns = 200 * ns_per_us, .write_ns = 50 * ns_per_ms });
    try el.io.setFileDiskProfile(nvme_fd, .{ .queue_id = 1, .read_ns = 200 * ns_per_us, .write_ns = 200 * ns_per_us });
    try el.io.setFileBytes(hdd_fd, hdd_data);
    try el.io.setFileBytes(nvme_fd, nvme_data);

    const hdd_fds = [_]posix.fd_t{hdd_fd};
    const hdd_devs = [_]?StorageDevice{dev_hdd};
    const nvme_fds = [_]posix.fd_t{nvme_fd};
    const nvme_devs = [_]?StorageDevice{dev_nvme};
    const tid_hdd = try el.addTorrentContext(.{
        .session = &hdd_session,
        .piece_tracker = &hdd_pt,
        .shared_fds = &hdd_fds,
        .shared_file_devices = &hdd_devs,
        .complete_pieces = &hdd_complete,
        .info_hash = hdd_session.metainfo.info_hash,
        .peer_id = @splat(11),
    });
    const tid_nvme = try el.addTorrentContext(.{
        .session = &nvme_session,
        .shared_fds = &nvme_fds,
        .shared_file_devices = &nvme_devs,
        .complete_pieces = &nvme_complete,
        .info_hash = nvme_session.metainfo.info_hash,
        .peer_id = @splat(12),
    });
    const now_ms = el.clock.monotonicMs();
    const hdd_id = el.disk_scheduler.resolve(dev_hdd, now_ms);
    const nvme_id = el.disk_scheduler.resolve(dev_nvme, now_ms);
    try testing.expect(hdd_id != 0 and nvme_id != 0 and hdd_id != nvme_id);
    el.disk_scheduler.setProfile(hdd_id, .rotational);
    el.disk_scheduler.setProfile(nvme_id, .nonrotational);
    const hdd_d = el.disk_scheduler.domain(hdd_id);
    hdd_d.min_cwnd = 1;
    hdd_d.cwnd = 1;

    for (0..4) |i| {
        el.peers[i] = .{
            .address = net.Address.initIp4(.{ 10, 0, 1, @intCast(i + 1) }, 6881),
            .state = .active_recv_header,
            .torrent_id = if (i == 3) tid_nvme else tid_hdd,
            .peer_choking = true,
            .send_stalled = true,
        };
    }

    // One peer already claims HDD piece 0 before write pressure arrives.
    try varuna.io.peer_policy.startPieceDownload(&el, 0, 0);
    const existing = el.downloading_pieces.get(.{ .torrent_id = tid_hdd, .piece_index = 0 });
    try testing.expect(existing != null);

    // Saturate the HDD domain with a pending write.
    const write_buf = try el.allocator.alloc(u8, piece_len);
    fillPattern(write_buf, 9);
    disk_io.startPieceWrite(&el, tid_hdd, 2, 0, write_buf);
    try testing.expectEqual(@as(usize, 1), el.pending_writes.count());
    try testing.expectEqual(@as(usize, piece_len), hdd_d.write_bytes);
    try testing.expect(hdd_d.totalOutstanding() >= @as(u32, hdd_d.cwnd));
    try testing.expect(hdd_d.outstanding[@backingInt(ds.Lane.write)] > 0);

    // A new HDD piece claim is refused, but joining the existing piece and a
    // new NVMe claim both proceed immediately.
    try testing.expectError(error.DownloadBackpressure, varuna.io.peer_policy.startPieceDownload(&el, 1, 1));
    try testing.expect(el.downloading_pieces.get(.{ .torrent_id = tid_hdd, .piece_index = 1 }) == null);
    try testing.expect(el.peers[1].current_piece == null);
    try testing.expect(el.peers[1].downloading_piece == null);
    try varuna.io.peer_policy.startPieceDownload(&el, 2, 0);
    try testing.expectEqual(existing.?, el.peers[2].downloading_piece.?);
    try varuna.io.peer_policy.startPieceDownload(&el, 3, 0);
    try testing.expect(el.downloading_pieces.get(.{ .torrent_id = tid_nvme, .piece_index = 0 }) != null);

    // The web seed path applies the same HDD pressure admission.
    try hdd_pt.in_progress.set(0); // piece 0 is already being downloaded
    var url_storage = [_][]const u8{"http://seed.test/hdd.bin"};
    const wsm = try allocator.create(varuna.net.web_seed.WebSeedManager);
    wsm.* = try varuna.net.web_seed.WebSeedManager.init(
        allocator,
        &url_storage,
        "hdd.bin",
        false,
        hdd_session.metainfo.files,
        piece_len,
        file_len,
    );
    try el.setWebSeeds(tid_hdd, wsm);
    var dummy_executor: EL.HttpExecutor = undefined;
    el.http_executor = &dummy_executor;
    const deferrals_before = el.download_budget.downstream_deferrals;
    varuna.io.web_seed_handler.tryAssignWebSeedPieces(&el);
    el.http_executor = null;
    try testing.expect(el.download_budget.downstream_deferrals > deferrals_before);
    for (el.web_seed_slots) |slot| try testing.expectEqual(varuna.io.web_seed_handler.WebSeedSlot.State.free, slot.state);
    try testing.expectEqual(@as(u32, 1), hdd_pt.in_progress.count);
    try testing.expect(hdd_pt.in_progress.has(0));

    // Let the write finish: its byte charge is released with a checked assert.
    try pump(&el, 100 * ns_per_ms, 1 * ns_per_ms);
    try testing.expectEqual(@as(usize, 0), el.pending_writes.count());
    try testing.expectEqual(@as(usize, 0), hdd_d.write_bytes);
    try testing.expectEqual(@as(u32, 0), hdd_d.totalOutstanding());
}

test "disk scheduler phase2: slow reads cannot consume the 12.5% seed buffer reserve" {
    const allocator = testing.allocator;
    const piece_len: u32 = 64 * 1024;
    const class_len: usize = @import("varuna").io.buffer_pools.PieceBufferPool.preferredStorageSize(piece_len);
    const slow_fd: posix.fd_t = 241;
    const nvme_fd: posix.fd_t = 242;
    const dev_slow = StorageDevice{ .backing = 0x321, .mount = 0x321 };
    const dev_nvme = StorageDevice{ .backing = 0x322, .mount = 0x322 };
    const slow_data = try allocator.alloc(u8, piece_len);
    defer allocator.free(slow_data);
    const nvme_data = try allocator.alloc(u8, piece_len);
    defer allocator.free(nvme_data);
    fillPattern(slow_data, 10);
    fillPattern(nvme_data, 11);
    const slow_torrent = try buildSingleFileTorrent(allocator, "slow.bin", piece_len, piece_len, 1);
    defer allocator.free(slow_torrent);
    const nvme_torrent = try buildSingleFileTorrent(allocator, "nvme.bin", piece_len, piece_len, 1);
    defer allocator.free(nvme_torrent);
    const slow_session = try Session.load(allocator, slow_torrent, "/tmp");
    defer slow_session.deinit(allocator);
    const nvme_session = try Session.load(allocator, nvme_torrent, "/tmp");
    defer nvme_session.deinit(allocator);
    var slow_complete = try Bitfield.init(allocator, 1);
    defer slow_complete.deinit(allocator);
    var nvme_complete = try Bitfield.init(allocator, 1);
    defer nvme_complete.deinit(allocator);
    try slow_complete.set(0);
    try nvme_complete.set(0);

    var el = try initLoop(allocator, .{ .hostility = .none, .pending_capacity = 4096 });
    defer el.deinit();
    defer cleanupLoop(&el);
    try el.io.setDiskQueue(1, 8);
    try el.io.setDiskQueue(2, 1);
    try el.io.setFileDiskProfile(slow_fd, .{ .queue_id = 2, .read_ns = 25 * ns_per_ms });
    try el.io.setFileDiskProfile(nvme_fd, .{ .queue_id = 1, .read_ns = 200 * ns_per_us });
    try el.io.setFileBytes(slow_fd, slow_data);
    try el.io.setFileBytes(nvme_fd, nvme_data);
    const slow_fds = [_]posix.fd_t{slow_fd};
    const slow_devs = [_]?StorageDevice{dev_slow};
    const nvme_fds = [_]posix.fd_t{nvme_fd};
    const nvme_devs = [_]?StorageDevice{dev_nvme};
    const tid_slow = try el.addTorrentContext(.{
        .session = &slow_session,
        .shared_fds = &slow_fds,
        .shared_file_devices = &slow_devs,
        .complete_pieces = &slow_complete,
        .info_hash = slow_session.metainfo.info_hash,
        .peer_id = @splat(21),
    });
    const tid_nvme = try el.addTorrentContext(.{
        .session = &nvme_session,
        .shared_fds = &nvme_fds,
        .shared_file_devices = &nvme_devs,
        .complete_pieces = &nvme_complete,
        .info_hash = nvme_session.metainfo.info_hash,
        .peer_id = @splat(22),
    });
    armSeedPeer(&el, 0, tid_slow);
    armSeedPeer(&el, 1, tid_nvme);
    const now_ms = el.clock.monotonicMs();
    const slow_id = el.disk_scheduler.resolve(dev_slow, now_ms);
    const nvme_id = el.disk_scheduler.resolve(dev_nvme, now_ms);
    el.disk_scheduler.setProfile(slow_id, .rotational);
    el.disk_scheduler.setProfile(nvme_id, .nonrotational);

    // Fill the shared pool to exactly 7/8 of its limit.
    const limit = 8 * class_len;
    el.piece_buffer_pool.live_limit = limit;
    var held: [7]*@import("varuna").io.buffer_pools.PieceBuffer = undefined;
    for (&held) |*buf| buf.* = try el.createPieceBuffer(piece_len);
    try testing.expectEqual(@as(usize, 7 * class_len), el.piece_buffer_pool.live_bytes);

    serveRequest(&el, 0, 0, 0, piece_len);
    try testing.expectEqual(@as(usize, 0), el.pending_reads.items.len);
    try testing.expect(el.piece_buffer_pool.deferrals > 0);

    serveRequest(&el, 1, 0, 0, piece_len);
    try testing.expectEqual(@as(usize, 1), el.pending_reads.items.len);
    const nvme_d = el.disk_scheduler.domain(nvme_id);
    const slow_d = el.disk_scheduler.domain(slow_id);
    try testing.expectEqual(@as(usize, piece_len), nvme_d.seed_read_bytes);
    try testing.expectEqual(@as(usize, 0), slow_d.seed_read_bytes);
    _ = try pumpUntilCached(&el, tid_nvme, 0, 5 * ns_per_ms, 20 * ns_per_us);
    try testing.expectEqual(@as(usize, 0), nvme_d.seed_read_bytes);
    try testing.expectEqual(@as(usize, 0), slow_d.seed_read_bytes);

    el.seed_cache.dropAll(&el);
    seed_handler.dropQueuedResponses(&el);
    for (held) |buf| el.releasePieceBuffer(buf);
    try testing.expect(el.piece_buffer_pool.live_bytes < limit);
    try testing.expectEqual(@as(u32, 0), nvme_d.totalOutstanding());
    try testing.expectEqual(@as(u32, 0), slow_d.totalOutstanding());
}

test "disk scheduler phase2: slow rechecks leave the 7/8 global read reserve for fast disks" {
    const allocator = testing.allocator;
    const piece_len: u32 = 64 * 1024;
    const piece_count: u32 = 8;
    const slow_fd: posix.fd_t = 243;
    const nvme_fd: posix.fd_t = 244;
    const dev_slow = StorageDevice{ .backing = 0x331, .mount = 0x331 };
    const dev_nvme = StorageDevice{ .backing = 0x332, .mount = 0x332 };
    const slow1 = try buildRecheckSession(allocator, piece_count, piece_len);
    defer slow1.session.deinit(allocator);
    defer allocator.free(slow1.data);
    const nvme = try buildRecheckSession(allocator, piece_count, piece_len);
    defer nvme.session.deinit(allocator);
    defer allocator.free(nvme.data);

    var el = try initLoop(allocator, .{ .hostility = .none, .pending_capacity = 4096 });
    defer el.deinit();
    try el.io.setDiskQueue(1, 8);
    try el.io.setDiskQueue(2, 8);
    try el.io.setFileDiskProfile(slow_fd, .{ .queue_id = 2, .read_ns = 10 * ns_per_ms });
    try el.io.setFileDiskProfile(nvme_fd, .{ .queue_id = 1, .read_ns = 200 * ns_per_us });
    try el.io.setFileBytes(slow_fd, slow1.data);
    try el.io.setFileBytes(nvme_fd, nvme.data);
    const slow_fds = [_]posix.fd_t{slow_fd};
    const slow_devs = [_]?StorageDevice{dev_slow};
    const nvme_fds = [_]posix.fd_t{nvme_fd};
    const nvme_devs = [_]?StorageDevice{dev_nvme};
    const now_ms = el.clock.monotonicMs();
    const slow_id = el.disk_scheduler.resolve(dev_slow, now_ms);
    const nvme_id = el.disk_scheduler.resolve(dev_nvme, now_ms);
    el.disk_scheduler.setProfile(slow_id, .rotational);
    el.disk_scheduler.setProfile(nvme_id, .nonrotational);
    const slow_d = el.disk_scheduler.domain(slow_id);
    const nvme_d = el.disk_scheduler.domain(nvme_id);
    // Keep the ordinary read window well above the reserve so it cannot mask
    // the 7/8 global read reserve.
    slow_d.cwnd = 128;
    nvme_d.cwnd = 128;

    el.recheck_budget.max_reads = 64;
    el.recheck_budget.max_bytes = 64 * 1024 * 1024;
    const Done = struct {
        fn cb(_: *EL.AsyncRecheck) void {}
    };
    // 15 slow rechecks can ask for 60 reads; only 56 = 7/8 of the budget fit.
    for (0..15) |_| {
        try el.startRecheckOf(&slow1.session, &slow_fds, &slow_devs, 0, null, null, Done.cb, null);
    }
    try testing.expectEqual(@as(u32, 56), el.recheck_budget.reads);
    try testing.expectEqual(@as(u32, 56), slow_d.outstanding[@backingInt(ds.Lane.recheck)]);
    try testing.expectEqual(@as(u32, 1), el.disk_scheduler.activeDomainCount());
    try testing.expectEqual(@as(usize, 56 * piece_len), slow_d.recheck_bytes);
    try testing.expectEqual(@as(usize, 15), el.rechecks.items.len);
    try testing.expectEqual(
        @as(u32, 0),
        el.rechecks.items[14].in_flight_reads + el.rechecks.items[14].in_flight_hashes,
    );

    // Fast NVMe rechecks admit into the remaining 8 reserved reads (4 slots
    // each, two rechecks), even with the slow domain still at 56.
    try el.startRecheckOf(&nvme.session, &nvme_fds, &nvme_devs, 0, null, null, Done.cb, null);
    try testing.expectEqual(@as(u32, 60), el.recheck_budget.reads);
    try testing.expectEqual(@as(u32, 4), nvme_d.outstanding[@backingInt(ds.Lane.recheck)]);
    try el.startRecheckOf(&nvme.session, &nvme_fds, &nvme_devs, 0, null, null, Done.cb, null);
    try testing.expectEqual(@as(u32, 64), el.recheck_budget.reads);
    try testing.expectEqual(@as(u32, 8), nvme_d.outstanding[@backingInt(ds.Lane.recheck)]);
    try testing.expectEqual(@as(u32, 56), slow_d.outstanding[@backingInt(ds.Lane.recheck)]);
    try testing.expectEqual(@as(u32, 2), el.disk_scheduler.activeDomainCount());
    try testing.expectEqual(@as(usize, 8 * piece_len), nvme_d.recheck_bytes);

    el.cancelAllRechecks();
    try pump(&el, 300 * ns_per_ms, 5 * ns_per_ms);
    try testing.expectEqual(@as(u32, 0), el.recheck_budget.reads);
    try testing.expectEqual(@as(u64, 0), el.recheck_budget.bytes);
    try testing.expectEqual(@as(usize, 0), slow_d.recheck_bytes);
    try testing.expectEqual(@as(usize, 0), nvme_d.recheck_bytes);
    try testing.expectEqual(@as(u32, 0), slow_d.totalOutstanding());
    try testing.expectEqual(@as(u32, 0), nvme_d.totalOutstanding());
}

test "disk scheduler phase2: recheck 50% per-domain cap applies below the 7/8 global reserve" {
    const allocator = testing.allocator;
    const piece_len: u32 = 64 * 1024;
    const fd_a: posix.fd_t = 245;
    const fd_b: posix.fd_t = 246;
    const dev_a = StorageDevice{ .backing = 0x341, .mount = 0x341 };
    const dev_b = StorageDevice{ .backing = 0x342, .mount = 0x342 };
    const sess_a = try buildRecheckSession(allocator, 8, piece_len);
    defer sess_a.session.deinit(allocator);
    defer allocator.free(sess_a.data);
    const sess_b = try buildRecheckSession(allocator, 1, piece_len);
    defer sess_b.session.deinit(allocator);
    defer allocator.free(sess_b.data);
    var el = try initLoop(allocator, .{ .hostility = .none, .pending_capacity = 4096 });
    defer el.deinit();
    try el.io.setDiskQueue(1, 16);
    try el.io.setFileDiskProfile(fd_a, .{ .queue_id = 1, .read_ns = 1 * ns_per_ms });
    try el.io.setFileDiskProfile(fd_b, .{ .queue_id = 1, .read_ns = 1 * ns_per_ms });
    try el.io.setFileBytes(fd_a, sess_a.data);
    try el.io.setFileBytes(fd_b, sess_b.data);
    const fds_a = [_]posix.fd_t{fd_a};
    const devs_a = [_]?StorageDevice{dev_a};
    const fds_b = [_]posix.fd_t{fd_b};
    const devs_b = [_]?StorageDevice{dev_b};
    const now_ms = el.clock.monotonicMs();
    const id_a = el.disk_scheduler.resolve(dev_a, now_ms);
    const id_b = el.disk_scheduler.resolve(dev_b, now_ms);
    el.disk_scheduler.setProfile(id_a, .nonrotational);
    el.disk_scheduler.setProfile(id_b, .nonrotational);
    const d_a = el.disk_scheduler.domain(id_a);
    const d_b = el.disk_scheduler.domain(id_b);
    d_a.cwnd = 128;
    d_b.cwnd = 128;
    el.recheck_budget.max_reads = 64;
    el.recheck_budget.max_bytes = 64 * 1024 * 1024;
    const Done = struct {
        fn cb(_: *EL.AsyncRecheck) void {}
    };
    // 8 fast rechecks on A fill half the global budget: 32 reads, well below
    // the 56-read 7/8 reserve.
    for (0..8) |_| {
        try el.startRecheckOf(&sess_a.session, &fds_a, &devs_a, 0, null, null, Done.cb, null);
    }
    try testing.expectEqual(@as(u32, 32), el.recheck_budget.reads);
    try testing.expectEqual(@as(u32, 32), d_a.outstanding[@backingInt(ds.Lane.recheck)]);
    // One read on B makes activeDomainCount() == 2 (budget.reads = 33 < 56).
    try el.startRecheckOf(&sess_b.session, &fds_b, &devs_b, 0, null, null, Done.cb, null);
    try testing.expectEqual(@as(u32, 33), el.recheck_budget.reads);
    try testing.expectEqual(@as(u32, 2), el.disk_scheduler.activeDomainCount());
    // A 33rd read on A exceeds half the budget; B's second read still admits.
    try el.startRecheckOf(&sess_a.session, &fds_a, &devs_a, 0, null, null, Done.cb, null);
    try testing.expectEqual(@as(u32, 33), el.recheck_budget.reads);
    try testing.expectEqual(@as(u32, 32), d_a.outstanding[@backingInt(ds.Lane.recheck)]);
    try testing.expectEqual(@as(usize, 10), el.rechecks.items.len);
    try testing.expectEqual(
        @as(u32, 0),
        el.rechecks.items[9].in_flight_reads + el.rechecks.items[9].in_flight_hashes,
    );
    try el.startRecheckOf(&sess_b.session, &fds_b, &devs_b, 0, null, null, Done.cb, null);
    try testing.expectEqual(@as(u32, 34), el.recheck_budget.reads);
    try testing.expectEqual(@as(u32, 2), d_b.outstanding[@backingInt(ds.Lane.recheck)]);
    el.cancelAllRechecks();
    try pump(&el, 300 * ns_per_ms, 5 * ns_per_ms);
    try testing.expectEqual(@as(u32, 0), el.recheck_budget.reads);
    try testing.expectEqual(@as(u64, 0), el.recheck_budget.bytes);
    try testing.expectEqual(@as(usize, 0), d_a.recheck_bytes);
    try testing.expectEqual(@as(usize, 0), d_b.recheck_bytes);
    try testing.expectEqual(@as(u32, 0), d_a.totalOutstanding());
    try testing.expectEqual(@as(u32, 0), d_b.totalOutstanding());
}

test "disk scheduler phase2: recheck global reserve counts spans with unresolved devices" {
    const allocator = testing.allocator;
    const piece_len: u32 = 64 * 1024;
    const slow_fd: posix.fd_t = 247;
    const unknown_fd: posix.fd_t = 248;
    const dev_slow = StorageDevice{ .backing = 0x351, .mount = 0x351 };
    const initial = try buildRecheckSession(allocator, 2, piece_len);
    defer initial.session.deinit(allocator);
    defer allocator.free(initial.data);
    const mixed_torrent = try buildMultiFileTorrent(allocator, "mix", 2, piece_len, 2 * piece_len, 1);
    defer allocator.free(mixed_torrent);
    const mixed = try Session.load(allocator, mixed_torrent, "/tmp");
    defer mixed.deinit(allocator);
    var el = try initLoop(allocator, .{ .hostility = .none, .pending_capacity = 4096 });
    defer el.deinit();
    try el.io.setDiskQueue(1, 8);
    try el.io.setFileDiskProfile(slow_fd, .{ .queue_id = 1, .read_ns = 10 * ns_per_ms });
    try el.io.setFileBytes(slow_fd, initial.data);
    const slow_fds = [_]posix.fd_t{slow_fd};
    const slow_devs = [_]?StorageDevice{dev_slow};
    const mixed_fds = [_]posix.fd_t{ slow_fd, unknown_fd };
    const mixed_devs = [_]?StorageDevice{ dev_slow, null };
    const id = el.disk_scheduler.resolve(dev_slow, el.clock.monotonicMs());
    el.disk_scheduler.setProfile(id, .rotational);
    const d = el.disk_scheduler.domain(id);
    d.cwnd = 128;
    el.recheck_budget.max_reads = 4;
    el.recheck_budget.max_bytes = 64 * 1024 * 1024;
    const Done = struct {
        fn cb(_: *EL.AsyncRecheck) void {}
    };
    try el.startRecheckOf(&initial.session, &slow_fds, &slow_devs, 0, null, null, Done.cb, null);
    try testing.expectEqual(@as(u32, 2), el.recheck_budget.reads);
    // The mixed piece has one slow span and one unresolved (domain 0) span:
    // planned_reads = 2 takes the slow domain to 4 > 7/8 of 4 (=3).
    try el.startRecheckOf(&mixed, &mixed_fds, &mixed_devs, 0, null, null, Done.cb, null);
    try testing.expectEqual(@as(u32, 2), el.recheck_budget.reads);
    try testing.expectEqual(@as(u32, 2), d.outstanding[@backingInt(ds.Lane.recheck)]);
    try testing.expectEqual(
        @as(u32, 0),
        el.rechecks.items[1].in_flight_reads + el.rechecks.items[1].in_flight_hashes,
    );
    el.cancelAllRechecks();
    try pump(&el, 200 * ns_per_ms, 5 * ns_per_ms);
    try testing.expectEqual(@as(u32, 0), el.recheck_budget.reads);
}

test "disk scheduler phase2: hashing-only domain counts active and is not recycled" {
    var sched: ds.Scheduler = .{};
    const dev_a = StorageDevice{ .backing = 0x601, .mount = 0x601 };
    const id_a = sched.resolve(dev_a, 1_000);
    try testing.expect(id_a != 0);
    const gen = sched.domain(id_a).generation;
    const charge = ds.Charge{ .domain = id_a, .generation = gen, .spans = 1, .bytes = 4096 };
    sched.admitChargeUnconditional(charge, .recheck, 1_000);
    sched.releaseChargedSpans(charge, .recheck);
    const da = sched.domain(id_a);
    try testing.expectEqual(@as(u32, 0), da.totalOutstanding());
    try testing.expectEqual(@as(u32, 0), da.totalPhysical());
    try testing.expectEqual(@as(usize, 4096), da.recheck_bytes);
    try testing.expectEqual(@as(usize, 4096), da.totalLiveBytes());
    try testing.expect(da.hasLiveWork());
    try testing.expectEqual(@as(u32, 1), sched.activeDomainCount());

    var i: u32 = 1;
    while (i < ds.reserved_domain_count) : (i += 1) {
        const dev = StorageDevice{ .backing = 0x700 + i, .mount = 0x700 + i };
        const id = sched.resolve(dev, 2_000);
        try testing.expect(id != 0 and id != id_a);
        try testing.expect(sched.tryAdmit(id, .write, 1, 2_000));
    }
    try testing.expectEqual(@as(u32, 64), sched.activeDomainCount());
    // All slots are filled; the hashing-only domain must not be recycled even
    // after 60 s idle, so the new device overflows to domain 0.
    const overflow = sched.resolve(.{ .backing = 0x999, .mount = 0x999 }, 120_000);
    try testing.expectEqual(@as(ds.DomainId, 0), overflow);
    try testing.expectEqual(@as(u64, 1), sched.overflow_count);
    try testing.expectEqual(@as(?u64, 0x601), sched.domain(id_a).backing);
    try testing.expectEqual(@as(usize, 4096), sched.domain(id_a).recheck_bytes);

    sched.releaseChargedBytes(charge, .recheck);
    try testing.expectEqual(@as(usize, 0), sched.domain(id_a).recheck_bytes);
    try testing.expectEqual(@as(u32, 63), sched.activeDomainCount());
}

fn appendV2TreeFile(
    allocator: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    name: []const u8,
    length: u64,
    root: [32]u8,
) !void {
    try buf.print(allocator, "{d}:{s}", .{ name.len, name });
    try buf.appendSlice(allocator, "d0:d6:lengthi");
    try buf.print(allocator, "{d}", .{length});
    try buf.appendSlice(allocator, "e11:pieces root32:");
    try buf.appendSlice(allocator, &root);
    try buf.appendSlice(allocator, "ee");
}

fn buildTwoFileV2Torrent(allocator: std.mem.Allocator, file_len: u64, piece_len: u32) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try buf.appendSlice(allocator, "d4:infod9:file treed");
    try appendV2TreeFile(allocator, &buf, "a", file_len, @splat('a'));
    try appendV2TreeFile(allocator, &buf, "b", file_len, @splat('b'));
    try buf.appendSlice(allocator, "e12:meta versioni2e4:name6:v2root12:piece lengthi");
    try buf.print(allocator, "{d}", .{piece_len});
    try buf.appendSlice(allocator, "eee");
    return buf.toOwnedSlice(allocator);
}

test "disk scheduler phase2: oversized slow seed read still progresses on an idle pool" {
    const allocator = testing.allocator;
    const piece_len: u32 = 64 * 1024;
    const class_len: usize = @import("varuna").io.buffer_pools.PieceBufferPool.preferredStorageSize(piece_len);
    const fd: posix.fd_t = 251;
    const dev = StorageDevice{ .backing = 0x411, .mount = 0x411 };
    const data = try allocator.alloc(u8, piece_len);
    defer allocator.free(data);
    fillPattern(data, 12);
    const torrent = try buildSingleFileTorrent(allocator, "big.bin", piece_len, piece_len, 1);
    defer allocator.free(torrent);
    const session = try Session.load(allocator, torrent, "/tmp");
    defer session.deinit(allocator);
    var complete = try Bitfield.init(allocator, 1);
    defer complete.deinit(allocator);
    try complete.set(0);
    var el = try initLoop(allocator, .{ .hostility = .none, .pending_capacity = 4096 });
    defer el.deinit();
    defer cleanupLoop(&el);
    try el.io.setDiskQueue(1, 1);
    try el.io.setFileDiskProfile(fd, .{ .queue_id = 1, .read_ns = 200 * ns_per_us });
    try el.io.setFileBytes(fd, data);
    const fds = [_]posix.fd_t{fd};
    const devs = [_]?StorageDevice{dev};
    const tid = try el.addTorrentContext(.{
        .session = &session,
        .shared_fds = &fds,
        .shared_file_devices = &devs,
        .complete_pieces = &complete,
        .info_hash = session.metainfo.info_hash,
        .peer_id = @splat(31),
    });
    armSeedPeer(&el, 0, tid);
    const id = el.disk_scheduler.resolve(dev, el.clock.monotonicMs());
    el.disk_scheduler.setProfile(id, .rotational);
    // The window storage alone exceeds 7/8 of the pool limit; with live_bytes
    // zero it must still make progress rather than starve forever.
    try testing.expect(class_len > (class_len * 7) / 8);
    el.piece_buffer_pool.live_limit = class_len;
    serveRequest(&el, 0, 0, 0, piece_len);
    try testing.expectEqual(@as(usize, 1), el.pending_reads.items.len);
    // The buffer is larger than the cache cap, so the read completes and
    // answers directly without caching.
    try pump(&el, 2 * ns_per_ms, 20 * ns_per_us);
    try testing.expectEqual(@as(usize, 0), el.pending_reads.items.len);
    const d = el.disk_scheduler.domain(id);
    try testing.expectEqual(@as(u32, 0), d.totalOutstanding());
    try testing.expectEqual(@as(usize, 0), d.seed_read_bytes);
    el.seed_cache.dropAll(&el);
    seed_handler.dropQueuedResponses(&el);
}

test "disk scheduler phase2: oversized slow recheck still progresses on globally idle budget" {
    const allocator = testing.allocator;
    const piece_len: u32 = 64 * 1024;
    const fd: posix.fd_t = 252;
    const dev = StorageDevice{ .backing = 0x412, .mount = 0x412 };
    const built = try buildRecheckSession(allocator, 1, piece_len);
    defer built.session.deinit(allocator);
    defer allocator.free(built.data);
    var el = try initLoop(allocator, .{ .hostility = .none, .pending_capacity = 4096 });
    defer el.deinit();
    try el.io.setDiskQueue(1, 1);
    try el.io.setFileDiskProfile(fd, .{ .queue_id = 1, .read_ns = 200 * ns_per_us });
    try el.io.setFileBytes(fd, built.data);
    const fds = [_]posix.fd_t{fd};
    const devs = [_]?StorageDevice{dev};
    const id = el.disk_scheduler.resolve(dev, el.clock.monotonicMs());
    el.disk_scheduler.setProfile(id, .rotational);
    const d = el.disk_scheduler.domain(id);
    el.recheck_budget.max_reads = 1;
    el.recheck_budget.max_bytes = piece_len / 2;
    const Done = struct {
        fn cb(_: *EL.AsyncRecheck) void {}
    };
    try el.startRecheckOf(&built.session, &fds, &devs, 0, null, null, Done.cb, null);
    try testing.expectEqual(@as(u32, 1), el.recheck_budget.reads);
    try testing.expectEqual(@as(u32, 1), d.outstanding[@backingInt(ds.Lane.recheck)]);
    try testing.expectEqual(@as(usize, piece_len), d.recheck_bytes);
    el.cancelAllRechecks();
    try pump(&el, 100 * ns_per_ms, 1 * ns_per_ms);
    try testing.expectEqual(@as(u32, 0), el.recheck_budget.reads);
    try testing.expectEqual(@as(u64, 0), el.recheck_budget.bytes);
    try testing.expectEqual(@as(usize, 0), d.recheck_bytes);
    try testing.expectEqual(@as(u32, 0), d.totalOutstanding());
}

test "disk scheduler phase2: multi-domain download piece defers if any touched domain is write-saturated" {
    const allocator = testing.allocator;
    const file_len: u64 = 64;
    const piece_len: u32 = 128;
    const fd1: posix.fd_t = 261;
    const fd2: posix.fd_t = 262;
    const write_fd: posix.fd_t = 263;
    const dev1 = StorageDevice{ .backing = 0x421, .mount = 0x421 };
    const dev2 = StorageDevice{ .backing = 0x422, .mount = 0x422 };
    const data1 = try allocator.alloc(u8, file_len);
    defer allocator.free(data1);
    const data2 = try allocator.alloc(u8, file_len);
    defer allocator.free(data2);
    const write_data = try allocator.alloc(u8, piece_len);
    defer allocator.free(write_data);
    fillPattern(data1, 13);
    fillPattern(data2, 14);
    fillPattern(write_data, 15);
    const torrent = try buildMultiFileTorrent(allocator, "m", 2, file_len, piece_len, 1);
    defer allocator.free(torrent);
    const session = try Session.load(allocator, torrent, "/tmp");
    defer session.deinit(allocator);
    const write_torrent = try buildSingleFileTorrent(allocator, "w.bin", piece_len, piece_len, 1);
    defer allocator.free(write_torrent);
    const write_session = try Session.load(allocator, write_torrent, "/tmp");
    defer write_session.deinit(allocator);

    var el = try initLoop(allocator, .{ .hostility = .none, .pending_capacity = 4096 });
    defer el.deinit();
    defer cleanupLoop(&el);
    try el.io.setDiskQueue(1, 1);
    try el.io.setFileDiskProfile(fd1, .{ .queue_id = 1, .read_ns = 200 * ns_per_us, .write_ns = 50 * ns_per_ms });
    try el.io.setFileDiskProfile(fd2, .{ .queue_id = 1, .read_ns = 200 * ns_per_us, .write_ns = 50 * ns_per_ms });
    try el.io.setFileDiskProfile(write_fd, .{ .queue_id = 1, .read_ns = 200 * ns_per_us, .write_ns = 50 * ns_per_ms });
    try el.io.setFileBytes(fd1, data1);
    try el.io.setFileBytes(fd2, data2);
    try el.io.setFileBytes(write_fd, write_data);
    const fds = [_]posix.fd_t{ fd1, fd2 };
    const devs = [_]?StorageDevice{ dev1, dev2 };
    const tid = try el.addTorrentContext(.{
        .session = &session,
        .shared_fds = &fds,
        .shared_file_devices = &devs,
        .info_hash = session.metainfo.info_hash,
        .peer_id = @splat(32),
    });
    const write_fds = [_]posix.fd_t{write_fd};
    const write_devs = [_]?StorageDevice{dev2};
    const write_tid = try el.addTorrentContext(.{
        .session = &write_session,
        .shared_fds = &write_fds,
        .shared_file_devices = &write_devs,
        .info_hash = write_session.metainfo.info_hash,
        .peer_id = @splat(33),
    });
    const id1 = el.disk_scheduler.resolve(dev1, el.clock.monotonicMs());
    const id2 = el.disk_scheduler.resolve(dev2, el.clock.monotonicMs());
    const d2 = el.disk_scheduler.domain(id2);
    d2.min_cwnd = 1;
    d2.cwnd = 1;
    const wbuf = try el.allocator.alloc(u8, piece_len);
    fillPattern(wbuf, 16);
    disk_io.startPieceWrite(&el, write_tid, 0, 0, wbuf);
    try testing.expect(d2.write_bytes > 0);
    try testing.expectEqual(@as(usize, 0), el.disk_scheduler.domain(id1).write_bytes);
    el.peers[0] = .{
        .address = net.Address.initIp4(.{ 10, 0, 2, 1 }, 6881),
        .state = .active_recv_header,
        .torrent_id = tid,
        .peer_choking = true,
        .send_stalled = true,
    };
    try testing.expectError(error.DownloadBackpressure, varuna.io.peer_policy.startPieceDownload(&el, 0, 0));
    try testing.expect(el.downloading_pieces.get(.{ .torrent_id = tid, .piece_index = 0 }) == null);
    try pump(&el, 100 * ns_per_ms, 1 * ns_per_ms);
    try testing.expectEqual(@as(usize, 0), el.pending_writes.count());
    try testing.expectEqual(@as(usize, 0), d2.write_bytes);
}

test "disk scheduler phase2: BEP 52 v2 download admission resolves files through v2FileOf" {
    const allocator = testing.allocator;
    const piece_len: u32 = 64 * 1024;
    const fd0: posix.fd_t = 271;
    const fd1: posix.fd_t = 272;
    const write_fd: posix.fd_t = 273;
    const dev0 = StorageDevice{ .backing = 0x431, .mount = 0x431 };
    const dev1 = StorageDevice{ .backing = 0x432, .mount = 0x432 };
    const data0 = try allocator.alloc(u8, piece_len);
    defer allocator.free(data0);
    const data1 = try allocator.alloc(u8, piece_len);
    defer allocator.free(data1);
    const write_data = try allocator.alloc(u8, piece_len);
    defer allocator.free(write_data);
    fillPattern(data0, 17);
    fillPattern(data1, 18);
    fillPattern(write_data, 19);
    const torrent = try buildTwoFileV2Torrent(allocator, piece_len, piece_len);
    defer allocator.free(torrent);
    const session = try Session.load(allocator, torrent, "/tmp");
    defer session.deinit(allocator);
    try testing.expectEqual(@as(usize, 2), session.pieceCount());
    try testing.expectEqual(@as(usize, 0), try session.layout.v2FileOf(0));
    try testing.expectEqual(@as(usize, 1), try session.layout.v2FileOf(1));
    const write_torrent = try buildSingleFileTorrent(allocator, "w.bin", piece_len, piece_len, 1);
    defer allocator.free(write_torrent);
    const write_session = try Session.load(allocator, write_torrent, "/tmp");
    defer write_session.deinit(allocator);

    var el = try initLoop(allocator, .{ .hostility = .none, .pending_capacity = 4096 });
    defer el.deinit();
    defer cleanupLoop(&el);
    try el.io.setDiskQueue(1, 1);
    try el.io.setFileDiskProfile(fd0, .{ .queue_id = 1, .read_ns = 200 * ns_per_us, .write_ns = 50 * ns_per_ms });
    try el.io.setFileDiskProfile(fd1, .{ .queue_id = 1, .read_ns = 200 * ns_per_us, .write_ns = 50 * ns_per_ms });
    try el.io.setFileDiskProfile(write_fd, .{ .queue_id = 1, .read_ns = 200 * ns_per_us, .write_ns = 50 * ns_per_ms });
    try el.io.setFileBytes(fd0, data0);
    try el.io.setFileBytes(fd1, data1);
    try el.io.setFileBytes(write_fd, write_data);
    const fds = [_]posix.fd_t{ fd0, fd1 };
    const devs = [_]?StorageDevice{ dev0, dev1 };
    const tid = try el.addTorrentContext(.{
        .session = &session,
        .shared_fds = &fds,
        .shared_file_devices = &devs,
        .info_hash = session.metainfo.info_hash,
        .peer_id = @splat(34),
    });
    const write_fds = [_]posix.fd_t{write_fd};
    const write_devs = [_]?StorageDevice{dev1};
    const write_tid = try el.addTorrentContext(.{
        .session = &write_session,
        .shared_fds = &write_fds,
        .shared_file_devices = &write_devs,
        .info_hash = write_session.metainfo.info_hash,
        .peer_id = @splat(35),
    });
    const id1 = el.disk_scheduler.resolve(dev1, el.clock.monotonicMs());
    const d1 = el.disk_scheduler.domain(id1);
    d1.min_cwnd = 1;
    d1.cwnd = 1;
    const wbuf = try el.allocator.alloc(u8, piece_len);
    fillPattern(wbuf, 20);
    disk_io.startPieceWrite(&el, write_tid, 0, 0, wbuf);
    el.peers[0] = .{
        .address = net.Address.initIp4(.{ 10, 0, 3, 1 }, 6881),
        .state = .active_recv_header,
        .torrent_id = tid,
        .peer_choking = true,
        .send_stalled = true,
    };
    el.peers[1] = .{
        .address = net.Address.initIp4(.{ 10, 0, 3, 2 }, 6881),
        .state = .active_recv_header,
        .torrent_id = tid,
        .peer_choking = true,
        .send_stalled = true,
    };
    // Piece 1 belongs to file 1 on the write-saturated domain.
    try testing.expectError(error.DownloadBackpressure, varuna.io.peer_policy.startPieceDownload(&el, 0, 1));
    try testing.expect(el.downloading_pieces.get(.{ .torrent_id = tid, .piece_index = 1 }) == null);
    // Piece 0 belongs to file 0 on the idle domain and proceeds.
    try varuna.io.peer_policy.startPieceDownload(&el, 1, 0);
    try testing.expect(el.downloading_pieces.get(.{ .torrent_id = tid, .piece_index = 0 }) != null);
    try pump(&el, 100 * ns_per_ms, 1 * ns_per_ms);
    try testing.expectEqual(@as(usize, 0), el.pending_writes.count());
    try testing.expectEqual(@as(usize, 0), d1.write_bytes);
}

test "disk scheduler phase2: unreferenced seed cache entries are evicted before slow reserve deferral" {
    const allocator = testing.allocator;
    const piece_len: u32 = 64 * 1024;
    const class_len: usize = @import("varuna").io.buffer_pools.PieceBufferPool.preferredStorageSize(piece_len);
    const fd: posix.fd_t = 281;
    const dev = StorageDevice{ .backing = 0x441, .mount = 0x441 };
    const data = try allocator.alloc(u8, piece_len);
    defer allocator.free(data);
    fillPattern(data, 21);
    const torrent = try buildSingleFileTorrent(allocator, "evict.bin", piece_len, piece_len, 1);
    defer allocator.free(torrent);
    const session = try Session.load(allocator, torrent, "/tmp");
    defer session.deinit(allocator);
    var complete = try Bitfield.init(allocator, 1);
    defer complete.deinit(allocator);
    try complete.set(0);
    var el = try initLoop(allocator, .{ .hostility = .none, .pending_capacity = 4096 });
    defer el.deinit();
    defer cleanupLoop(&el);
    try el.io.setDiskQueue(1, 1);
    try el.io.setFileDiskProfile(fd, .{ .queue_id = 1, .read_ns = 1 * ns_per_ms });
    try el.io.setFileBytes(fd, data);
    const fds = [_]posix.fd_t{fd};
    const devs = [_]?StorageDevice{dev};
    const tid = try el.addTorrentContext(.{
        .session = &session,
        .shared_fds = &fds,
        .shared_file_devices = &devs,
        .complete_pieces = &complete,
        .info_hash = session.metainfo.info_hash,
        .peer_id = @splat(36),
    });
    armSeedPeer(&el, 0, tid);
    const id = el.disk_scheduler.resolve(dev, el.clock.monotonicMs());
    el.disk_scheduler.setProfile(id, .rotational);

    // Limit 16 classes: cache cap is 8 classes. Eight cached entries plus six
    // raw held buffers reach exactly 7/8 of the limit.
    el.piece_buffer_pool.live_limit = 16 * class_len;
    const PieceBuffer = @import("varuna").io.buffer_pools.PieceBuffer;
    for (0..8) |i| {
        const buf = try el.createPieceBuffer(piece_len);
        try testing.expect(el.seed_cache.tryPut(&el, .{ .torrent_id = 77, .piece_index = @intCast(i) }, buf));
    }
    var held: [6]*PieceBuffer = undefined;
    for (&held) |*buf| buf.* = try el.createPieceBuffer(piece_len);
    try testing.expectEqual(@as(usize, 14 * class_len), el.piece_buffer_pool.live_bytes);
    try testing.expectEqual(@as(u8, 8), el.seed_cache.count);

    serveRequest(&el, 0, 0, 0, piece_len);
    try testing.expectEqual(@as(usize, 1), el.pending_reads.items.len);
    try testing.expect(el.seed_cache.count <= 6);
    _ = try pumpUntilCached(&el, tid, 0, 5 * ns_per_ms, 20 * ns_per_us);
    const d = el.disk_scheduler.domain(id);
    try testing.expectEqual(@as(u32, 0), d.totalOutstanding());
    try testing.expectEqual(@as(usize, 0), d.seed_read_bytes);
    el.seed_cache.dropAll(&el);
    seed_handler.dropQueuedResponses(&el);
    for (held) |buf| el.releasePieceBuffer(buf);
}

test "disk scheduler phase2: recheck byte charges stay live through hashing" {
    const allocator = testing.allocator;
    const piece_len: u32 = 64 * 1024;
    const fd: posix.fd_t = 291;
    const dev = StorageDevice{ .backing = 0x451, .mount = 0x451 };
    const built = try buildRecheckSession(allocator, 1, piece_len);
    defer built.session.deinit(allocator);
    defer allocator.free(built.data);
    var el = try initLoop(allocator, .{ .hostility = .none, .pending_capacity = 4096 });
    defer el.deinit();
    el.hasher.?.sim.faults = .{
        .verify_result_delay_ticks_min = 50,
        .verify_result_delay_ticks_max = 50,
    };
    try el.io.setDiskQueue(1, 1);
    try el.io.setFileDiskProfile(fd, .{ .queue_id = 1, .read_ns = 200 * ns_per_us });
    try el.io.setFileBytes(fd, built.data);
    const fds = [_]posix.fd_t{fd};
    const devs = [_]?StorageDevice{dev};
    const id = el.disk_scheduler.resolve(dev, el.clock.monotonicMs());
    el.disk_scheduler.setProfile(id, .nonrotational);
    const d = el.disk_scheduler.domain(id);
    el.recheck_budget.max_reads = 8;
    el.recheck_budget.max_bytes = 64 * 1024 * 1024;
    const Done = struct {
        fn cb(_: *EL.AsyncRecheck) void {}
    };
    try el.startRecheckOf(&built.session, &fds, &devs, 0, null, null, Done.cb, null);
    try testing.expectEqual(@as(u32, 1), d.outstanding[@backingInt(ds.Lane.recheck)]);
    try testing.expectEqual(@as(usize, piece_len), d.recheck_bytes);
    try testing.expectEqual(@as(u64, piece_len), el.recheck_budget.bytes);

    var waited: u64 = 0;
    while (waited < 50 * ns_per_ms) {
        el.clock.advanceNs(ns_per_ms);
        try el.io.advance(ns_per_ms);
        try el.tick();
        waited += ns_per_ms;
        if (el.rechecks.items[0].in_flight_reads == 0) break;
    }
    try testing.expectEqual(@as(u32, 0), el.rechecks.items[0].in_flight_reads);
    try testing.expect(el.rechecks.items[0].slots[0].state == .hashing);
    // Read spans are released before CPU hashing, but payload bytes remain
    // charged until the slot is cleared after the hash result.
    try testing.expectEqual(@as(u32, 0), d.outstanding[@backingInt(ds.Lane.recheck)]);
    try testing.expectEqual(@as(usize, piece_len), d.recheck_bytes);
    try testing.expectEqual(@as(u64, piece_len), el.recheck_budget.bytes);
    try pump(&el, 200 * ns_per_ms, 1 * ns_per_ms);
    try testing.expectEqual(@as(usize, 0), d.recheck_bytes);
    try testing.expectEqual(@as(u64, 0), el.recheck_budget.bytes);
}
