//! One run: a few daemons, trackers, seeds and API clients, a random operator,
//! faults, and then the checks.
//!
//! Nothing here knows a particular bug. The operator does what a user could
//! do, in random order. The promises that are checked are listed in
//! `docs/whole-daemon-simulation.md`, with the name that a failure prints.

const std = @import("std");
const varuna = @import("varuna");
const net = @import("net_compat");
const World = @import("world.zig");
const content = @import("content.zig");
const tracker_mod = @import("tracker.zig");
const seed_mod = @import("seed.zig");
const Daemon = @import("daemon.zig").Daemon;
const daemon_mod = @import("daemon.zig");
const client_mod = @import("api_client.zig");
const Client = client_mod.Client;
const Torrent = content.Torrent;
const Known = @import("known.zig").Known;
const gpa = World.gpa;
const sec = World.sec;
const ms = World.ms;

pub const max_operations = 45;

pub const Options = struct {
    seed: u64,
    /// Do only these operations.
    only: ?[]const u32 = null,
    verbose: bool = false,
    db_dir: []const u8,
    known: Known = .{},
};

/// What a torrent on a daemon should be like, from what the API accepted.
const Entry = struct {
    present: bool = false,
    paused: bool = false,
    path: []const u8 = daemon_mod.save_root,
    /// Last accepted call that changed anything.
    changed: u64 = 0,
    added_at: u64 = 0,
    /// When the user paused or deleted it while it was not paused.
    left_at: ?u64 = null,
    /// Since when the API says that it exchanges data, or could.
    active_since: ?u64 = null,
    progress: f64 = 0,
    complete: bool = false,
    state: [16]u8 = @splat(' '),
    /// When the API first reported each piece as verified.
    have_since: []u64 = &.{},
    /// Pieces that must survive the last restart.
    kept: []bool = &.{},
    announces: std.ArrayList(u64) = .empty,
    moving: bool = false,
    moved_at: u64 = 0,
    added_before: bool = false,
    /// Rises with each `add`.
    number: u32 = 0,
    /// The daemon refused it, because it still deletes the old files. The user
    /// tries again soon.
    retrying: bool = false,
    files_deleted_at: u64 = 0,
    /// Settings that must stay, also over a restart.
    up_limit: u64 = 0,
    tag: ?u32 = null,
    /// The API has listed it since the last start of the daemon.
    seen: bool = false,
    /// Not added since the last start of the daemon.
    restored: bool = false,
    restarted_at: u64 = 0,
    /// The daemon went away so soon after a change that it may have saved it or
    /// not. What it lists after its restart counts.
    unsure: bool = false,
    /// Bytes of blocks that seeds sent for it.
    received: u64 = 0,
    /// Whether anything happened that can make a download start over.
    disturbed: bool = false,
    /// What the last answer said, and how often the torrent went in or out of
    /// the queue since anything happened to any torrent of this daemon.
    queued: ?bool = null,
    was_done: bool = false,
    was_busy: bool = false,
    flips: u32 = 0,
};

const OpKind = enum {
    add,
    add_magnet,
    pause,
    @"resume",
    delete,
    recheck,
    reannounce,
    move,
    limits,
    query,
    restart,
    kill,
    silence_tracker,
    silence_seed,
    wait,
};

var run_state: *Run = undefined;

pub const Run = struct {
    world: *World.World,
    options: Options,
    daemons: []*Daemon,
    clients: []*Client,
    trackers: []*tracker_mod.Tracker,
    seeds: []*seed_mod.Seed,
    torrents: []*Torrent,
    entries: [][]Entry,
    /// No faults at all in this run, so everything has to be quick.
    quiet: bool,
    polling: bool = true,
    last_silence: u64 = 0,
    /// Since when every tracker request gets an answer.
    calm_since: u64 = std.math.maxInt(u64),
    operations: std.ArrayList([]u8) = .empty,
    restart_at: []?u64,
    stop_by: []?u64,

    fn alloc(comptime T: type, n: usize) []T {
        return gpa.alloc(T, n) catch @panic("OOM");
    }

    pub fn execute(options: Options) void {
        const w = World.World.init(options.seed);
        w.verbose = options.verbose;
        const r = w.rng();
        const known = options.known;
        w.known = known;
        const self = gpa.create(Run) catch @panic("OOM");
        run_state = self;
        const quiet = r.uintLessThan(u8, 4) == 0;
        w.faults = !quiet;
        w.trouble = .{
            .slow_segments = r.boolean(),
            .short_transfers = r.boolean(),
            .lossy_datagrams = r.boolean(),
            .slow_disk = r.boolean(),
        };
        w.onFail = report;

        const encryption: varuna.crypto.mse.EncryptionMode = switch (r.uintLessThan(u8, 3)) {
            0 => .preferred,
            1 => .enabled,
            else => .disabled,
        };
        self.* = .{
            .world = w,
            .options = options,
            .daemons = alloc(*Daemon, r.intRangeAtMost(usize, 1, 3)),
            .clients = undefined,
            .trackers = alloc(*tracker_mod.Tracker, r.intRangeAtMost(usize, 1, 2)),
            .seeds = alloc(*seed_mod.Seed, r.intRangeAtMost(usize, 1, 3)),
            .torrents = alloc(*Torrent, r.intRangeAtMost(usize, 1, 5)),
            .entries = undefined,
            .quiet = quiet,
            .calm_since = if (quiet) 0 else std.math.maxInt(u64),
            .restart_at = undefined,
            .stop_by = undefined,
        };
        // Hosts must exist before the daemons, whose addresses count from 1.
        self.clients = alloc(*Client, self.daemons.len);
        self.entries = alloc([]Entry, self.daemons.len);
        self.restart_at = alloc(?u64, self.daemons.len);
        self.stop_by = alloc(?u64, self.daemons.len);
        @memset(self.restart_at, null);
        @memset(self.stop_by, null);
        for (self.daemons, 0..) |*d, i| {
            d.* = Daemon.create(w, i, .{
                .encryption = encryption,
                .pex = r.boolean(),
                .listen_for_peers = r.uintLessThan(u8, 4) != 0,
                .utp = false,
                .queueing = r.uintLessThan(u8, 4) == 0,
            }, options.db_dir);
            self.clients[i] = Client.create(w, d.*);
            self.entries[i] = alloc(Entry, self.torrents.len);
            @memset(self.entries[i], .{});
        }
        for (self.trackers, 0..) |*t, i| {
            t.* = tracker_mod.Tracker.create(w, i, .{
                .ignore = if (quiet) 0 else r.uintLessThan(u8, 40),
                .refuse = if (quiet) 0 else r.uintLessThan(u8, 40),
                .interval = ([_]u32{ 30, 60, 90 })[r.uintLessThan(usize, 3)],
                .idle_timeout = ([_]u64{ 5, 20, 60, 120 })[r.uintLessThan(usize, 4)] * sec,
            });
            t.*.onAnnounce = onAnnounce;
        }
        for (self.seeds, 0..) |*s, i| {
            s.* = seed_mod.Seed.create(w, i, if (quiet) 0 else r.uintLessThan(u8, 8), w.between(5 * ms, 400 * ms));
            s.*.observe = onObserved;
        }
        for (self.torrents, 0..) |*t, i| {
            var urls: std.ArrayList([]const u8) = .empty;
            const first = r.uintLessThan(usize, self.trackers.len);
            const n = r.intRangeAtMost(usize, 1, self.trackers.len);
            for (0..n) |k| {
                const host = self.trackers[(first + k) % self.trackers.len].host;
                const udp = r.uintLessThan(u8, 3) == 0;
                urls.append(gpa, std.fmt.allocPrint(gpa, "{s}://{d}.{d}.{d}.{d}:{d}/announce", .{
                    if (udp) "udp" else "http",                               host.ip[0], host.ip[1], host.ip[2], host.ip[3],
                    if (udp) tracker_mod.udp_port else tracker_mod.http_port,
                }) catch @panic("OOM")) catch @panic("OOM");
            }
            const names: content.Names = switch (r.uintLessThan(u8, 4)) {
                0, 1 => .plain,
                2 => .text,
                else => .bytes,
            };
            t.* = content.generate(w, i, urls.items, names);
            t.*.trackers = alloc(usize, n);
            for (t.*.trackers, 0..) |*index, k| index.* = (first + k) % self.trackers.len;
            for (self.seeds, 0..) |s, k| if (k == i % self.seeds.len or r.boolean()) {
                s.torrents.append(gpa, t.*) catch @panic("OOM");
                for (self.trackers) |tr| tr.join(t.*.hash, .{ .ip = s.host.ip, .port = seed_mod.port, .seen = 0, .left = 0 });
            };
            for (self.entries) |list| {
                list[i].have_since = alloc(u64, t.*.pieceCount());
                list[i].kept = alloc(bool, t.*.pieceCount());
                @memset(list[i].have_since, 0);
                @memset(list[i].kept, false);
            }
        }
        for (self.daemons) |d| d.start();
        _ = self.spin(10 * ms, null);
        w.after(sec, self, poll);

        self.operate();
        self.settle();
        self.clean();
        self.stop();
    }

    // ── Time ────────────────────────────────────────────────

    /// Run everything until `done` holds or `duration` has passed. Returns
    /// whether it holds.
    fn spin(self: *Run, duration: u64, done: ?*const fn (*Run) bool) bool {
        const w = self.world;
        const until = w.now + duration;
        while (true) {
            if (done) |f| if (f(self)) return true;
            if (w.now >= until) return done == null;
            const ran = w.step(until);
            if (ran != null and ran.?.state == .finished) for (self.daemons) |d| {
                if (d.host == ran.?.host and !d.running) self.stopped(d);
            };
            for (self.daemons, 0..) |d, i| {
                if (self.stop_by[i]) |t| if (w.now > t and d.running)
                    w.fail("exit-late", "{s} was asked to stop and still runs", .{d.host.name});
                if (self.restart_at[i]) |t| if (w.now >= t) {
                    self.restart_at[i] = null;
                    self.restarted(i);
                };
            }
        }
    }

    fn stopped(self: *Run, d: *Daemon) void {
        const w = self.world;
        const di = d.index;
        self.stop_by[di] = null;
        const unanswered = self.clients[di].forget();
        for (self.entries[di]) |*e| {
            if (e.retrying) {
                e.retrying = false;
                e.present = false;
            } else if (unanswered) |at| if (e.changed >= at) {
                e.unsure = true;
            };
            if (e.unsure) @memset(e.kept, false);
            if (e.unsure) w.count(.unsure_restarts);
        }
    }

    fn restarted(self: *Run, i: usize) void {
        self.daemons[i].start();
        _ = self.spin(10 * ms, null);
        self.forgetFlips(i);
        const now = self.world.now;
        for (self.entries[i]) |*e| {
            if (e.present and !e.unsure) self.world.count(.torrents_restored);
            if (e.files_deleted_at != 0) e.files_deleted_at = now;
            e.changed = now;
            e.queued = null;
            e.active_since = null;
            e.seen = false;
            e.restored = true;
            e.restarted_at = now;
            e.complete = false;
            e.disturbed = true;
            e.progress = 0;
            e.announces.clearRetainingCapacity();
        }
    }

    /// Whether every daemon has said what it has since it started.
    fn sure(self: *Run) bool {
        for (self.entries) |list| for (list) |*e| if (e.unsure or (e.present and !e.seen)) return false;
        return true;
    }

    // ── The operator ────────────────────────────────────────

    fn operate(self: *Run) void {
        const w = self.world;
        const count = w.between(3, max_operations);
        for (0..count) |i| {
            // Each operation has its own source of randomness, so leaving one
            // out does not change what the others are.
            var prng: std.Random.DefaultPrng = .init(w.seed *% 0x9e3779b97f4a7c15 +% i +% 1);
            const r = prng.random();
            const gap = switch (r.uintLessThan(u8, 4)) {
                0 => 0,
                1 => r.uintLessThan(u64, 300 * ms),
                2 => r.uintLessThan(u64, 5 * sec),
                else => r.uintLessThan(u64, 60 * sec),
            };
            _ = self.spin(gap, null);
            if (self.options.only) |only| if (std.mem.indexOfScalar(u32, only, @intCast(i)) == null) continue;
            self.operation(i, r);
        }
        _ = self.spin(w.between(0, 60 * sec), null);
    }

    fn said(self: *Run, i: usize, comptime fmt: []const u8, args: anytype) void {
        const t = self.world.now - World.epoch_ns;
        self.operations.append(gpa, std.fmt.allocPrint(gpa, "  op {d:>2} at {d:>4}.{d:0>3} s: " ++ fmt, .{ i, t / sec, (t % sec) / ms } ++ args) catch @panic("OOM")) catch @panic("OOM");
        self.world.log("op {d}: " ++ fmt, .{i} ++ args);
    }

    fn operation(self: *Run, i: usize, r: std.Random) void {
        const w = self.world;
        const di = r.uintLessThan(usize, self.daemons.len);
        const ti = r.uintLessThan(usize, self.torrents.len);
        const d = self.daemons[di];
        const t = self.torrents[ti];
        const e = &self.entries[di][ti];
        const client = self.clients[di];
        const weights = [_]struct { OpKind, u8 }{
            .{ .add, 28 },    .{ .add_magnet, 12 }, .{ .pause, 6 },           .{ .@"resume", 6 },    .{ .delete, 10 },
            .{ .recheck, 5 }, .{ .reannounce, 5 },  .{ .move, 4 },            .{ .limits, 3 },       .{ .query, 8 },
            .{ .restart, 3 }, .{ .kill, 2 },        .{ .silence_tracker, 4 }, .{ .silence_seed, 3 }, .{ .wait, 3 },
        };
        var total: u32 = 0;
        for (weights) |x| total += x[1];
        var roll = r.uintLessThan(u32, total);
        const kind = for (weights) |x| {
            if (roll < x[1]) break x[0];
            roll -= x[1];
        } else unreachable;
        switch (kind) {
            .silence_tracker, .silence_seed => {
                if (self.quiet) return;
                const host = if (kind == .silence_tracker) self.trackers[r.uintLessThan(usize, self.trackers.len)].host else self.seeds[r.uintLessThan(usize, self.seeds.len)].host;
                const time = r.intRangeAtMost(u64, sec, 200 * sec);
                self.said(i, "{s} answers nothing for {d} s", .{ host.name, time / sec });
                host.silent = true;
                self.last_silence = w.now + time;
                w.after(time, host, speakAgain);
                return;
            },
            .wait => {
                const time = r.uintLessThan(u64, 300 * sec);
                self.said(i, "wait {d} s", .{time / sec});
                _ = self.spin(time, null);
                return;
            },
            else => {},
        }
        if (d.program == null or d.stopping) return;
        for (self.entries[di]) |*x| if (x.unsure or (x.present and !x.seen and x.restored and !self.options.known.early_calls)) {
            _ = self.spin(60 * sec, sure);
            if (d.program == null or d.stopping) return;
            break;
        };
        const hash: []const u8 = if (e.present and r.uintLessThan(u8, 8) == 0) "all" else &t.hex;
        const all = hash.len == 3;
        for (self.entries[di], 0..) |*x, k| if (x.present and (all or k == ti)) switch (kind) {
            // The API refuses these during a move.
            .delete, .pause, .recheck => if (x.moved_at + 60 * sec > w.now) return,
            else => {},
        };
        switch (kind) {
            .add, .add_magnet => {
                if (e.present) return;
                const magnet = kind == .add_magnet;
                self.said(i, "{s} adds torrent {d} ({s}{d} pieces)", .{ d.host.name, ti, if (magnet) "magnet, " else "", t.pieceCount() });
                self.add(di, ti, daemon_mod.save_root, magnet);
            },
            .pause => {
                if (!e.present) return;
                self.said(i, "{s} pauses {s}", .{ d.host.name, if (all) "all" else t.name });
                self.change(di, ti, all, .pause);
                client.call(.{ .method = "POST", .path = "/api/v2/torrents/pause", .body = std.fmt.allocPrint(gpa, "hashes={s}", .{hash}) catch @panic("OOM") });
                w.count(.pauses);
            },
            .@"resume" => {
                if (!e.present) return;
                self.said(i, "{s} resumes {s}", .{ d.host.name, if (all) "all" else t.name });
                self.change(di, ti, all, .@"resume");
                client.post("/api/v2/torrents/resume", "hashes={s}", .{hash});
                w.count(.resumes);
            },
            .delete => {
                if (!e.present) return;
                const files = r.boolean();
                self.said(i, "{s} deletes {s}{s}", .{ d.host.name, if (all) "all" else t.name, if (files) " with files" else "" });
                self.change(di, ti, all, .delete);
                if (files) for (self.entries[di], 0..) |*x, k| if (all or k == ti) {
                    x.files_deleted_at = w.now;
                };
                client.post("/api/v2/torrents/delete", "hashes={s}&deleteFiles={}", .{ hash, files });
                w.count(.deletes);
            },
            .recheck => {
                if (!e.present) return;
                self.said(i, "{s} rechecks {s}", .{ d.host.name, if (all) "all" else t.name });
                self.change(di, ti, all, .recheck);
                client.post("/api/v2/torrents/recheck", "hashes={s}", .{hash});
                w.count(.rechecks);
            },
            .reannounce => {
                if (!e.present) return;
                self.said(i, "{s} reannounces {s}", .{ d.host.name, if (all) "all" else t.name });
                self.change(di, ti, all, .reannounce);
                client.post("/api/v2/torrents/forceReannounce", "hashes={s}", .{hash});
            },
            .move => {
                if (!e.present) return;
                const path = std.fmt.allocPrint(gpa, "{s}/moved{d}", .{ daemon_mod.save_root, r.uintLessThan(u8, 3) }) catch @panic("OOM");
                self.said(i, "{s} moves {s} to {s}", .{ d.host.name, t.name, path });
                self.change(di, ti, false, .move);
                e.moved_at = w.now;
                const req = gpa.create(Request) catch @panic("OOM");
                req.* = .{ .run = self, .entry = e, .path = path };
                client.call(.{ .method = "POST", .path = "/api/v2/torrents/setLocation", .ctx = req, .done = moveAnswered, .body = std.fmt.allocPrint(gpa, "hashes={s}&location={s}", .{ &t.hex, path }) catch @panic("OOM") });
                w.count(.moves);
            },
            .limits => {
                if (!e.present) return;
                const values = [_][]const u8{ "0", "1", "-1", "65536", "1000000", "9223372036854775807", "99999999999999999999", "", "18446744073709551615" };
                const value = values[r.uintLessThan(usize, values.len)];
                const which = r.uintLessThan(u8, 3);
                if (r.boolean()) {
                    if (e.tag != null and e.progress == 0 and !self.options.known.cleared_settings) return;
                    e.up_limit = r.intRangeAtMost(u64, 100_000, 10_000_000);
                    if (e.tag) |old| client.post("/api/v2/torrents/removeTags", "hashes={s}&tags=t{d}", .{ &t.hex, old });
                    e.tag = r.uintLessThan(u32, 1000);
                    self.said(i, "{s} gives {s} the upload limit {d} and the tag t{d}", .{ d.host.name, t.name, e.up_limit, e.tag.? });
                    e.changed = w.now;
                    client.post("/api/v2/torrents/setUploadLimit", "hashes={s}&limit={d}", .{ &t.hex, e.up_limit });
                    client.post("/api/v2/torrents/addTags", "hashes={s}&tags=t{d}", .{ &t.hex, e.tag.? });
                    return;
                }
                self.said(i, "{s} sets limit {d} of {s} to {s} and back", .{ d.host.name, which, t.name, value });
                for ([_][]const u8{ value, "0" }) |v| switch (which) {
                    0 => client.post("/api/v2/torrents/setDownloadLimit", "hashes={s}&limit={s}", .{ &t.hex, v }),
                    1 => client.post("/api/v2/transfer/setUploadLimit", "limit={s}", .{v}),
                    else => client.post("/api/v2/torrents/setShareLimits", "hashes={s}&ratioLimit=-1&seedingTimeLimit={s}&inactiveSeedingTimeLimit=-1", .{ &t.hex, if (std.mem.eql(u8, v, "0")) "-1" else v }),
                };
            },
            .query => {
                const what = [_][]const u8{ "sync/maindata", "transfer/info", "app/preferences", "torrents/categories", "torrents/info?sort=name" };
                const each = [_][]const u8{ "properties", "trackers", "files", "webSeeds", "pieceStates", "pieceHashes", "connDiagnostics", "export", "pieceAvailability" };
                const path = if (e.present and r.boolean())
                    std.fmt.allocPrint(gpa, "/api/v2/torrents/{s}?hash={s}", .{ each[r.uintLessThan(usize, each.len)], &t.hex }) catch @panic("OOM")
                else
                    std.fmt.allocPrint(gpa, "/api/v2/{s}", .{what[r.uintLessThan(usize, what.len)]}) catch @panic("OOM");
                self.said(i, "{s} GET {s}", .{ d.host.name, path });
                client.call(.{ .method = "GET", .path = path });
            },
            .restart => {
                self.said(i, "{s} is stopped and starts again", .{d.host.name});
                self.keepPieces(di, 0);
                d.askToStop();
                self.stop_by[di] = w.now + 45 * sec;
                self.restart_at[di] = w.now + 46 * sec;
                w.count(.restarts);
            },
            .kill => {
                const power = r.boolean();
                // Sometimes in the middle of a change, sometimes after it.
                if (r.boolean()) {
                    _ = self.spin(10 * sec, null);
                    if (d.program == null or d.stopping) return;
                }
                self.said(i, "{s} is killed{s}, and starts again", .{ d.host.name, if (power) " by a power cut" else "" });
                self.keepPieces(di, 60 * sec);
                for (self.entries[di]) |*x| if (x.changed + 10 * sec > w.now) {
                    x.unsure = true;
                };
                d.kill(power);
                self.stopped(d);
                self.restart_at[di] = w.now + r.intRangeAtMost(u64, 0, 20 * sec);
                w.count(.kills);
            },
            .silence_tracker, .silence_seed, .wait => unreachable,
        }
    }

    fn speakAgain(host: *World.Host) void {
        host.silent = false;
    }

    const Change = enum { pause, @"resume", delete, recheck, reannounce, move };

    /// Every change can move other torrents through the queue.
    fn forgetFlips(self: *Run, di: usize) void {
        for (self.entries[di]) |*e| e.flips = 0;
    }

    fn change(self: *Run, di: usize, ti: usize, all: bool, what: Change) void {
        for (self.entries[di], 0..) |*e, k| {
            if (!e.present or !(all or k == ti)) continue;
            e.changed = self.world.now;
            self.forgetFlips(di);
            if (what != .reannounce and !(what == .@"resume" and !e.paused)) e.disturbed = true;
            e.announces.clearRetainingCapacity();
            e.active_since = null;
            switch (what) {
                .pause => {
                    if (!e.paused) e.left_at = self.world.now;
                    e.paused = true;
                },
                .@"resume" => {
                    e.paused = false;
                    e.left_at = null;
                },
                .delete => {
                    if (!e.paused) e.left_at = self.world.now;
                    e.present = false;
                    e.paused = false;
                    e.complete = false;
                    e.progress = 0;
                },
                else => {},
            }
            // These may read or lose files, so nothing is certain about pieces.
            if (what != .reannounce and what != .pause and what != .@"resume") {
                @memset(e.have_since, 0);
                @memset(e.kept, false);
            }
        }
    }

    const Request = struct { run: *Run, entry: *Entry, path: []const u8 };

    fn moveAnswered(_: *Client, call: client_mod.Call, status: u16, _: []const u8) void {
        const req: *Request = @ptrCast(@alignCast(call.ctx.?));
        if (status < 300) {
            req.entry.path = req.path;
            req.entry.moving = true;
        }
    }

    fn add(self: *Run, di: usize, ti: usize, path: []const u8, magnet: bool) void {
        const t = self.torrents[ti];
        const e = &self.entries[di][ti];
        e.present = true;
        e.paused = false;
        e.path = path;
        e.changed = self.world.now;
        e.added_at = self.world.now;
        e.left_at = null;
        e.active_since = null;
        self.forgetFlips(di);
        e.queued = null;
        e.complete = false;
        e.disturbed = e.added_before;
        e.added_before = true;
        e.number += 1;
        e.retrying = false;
        // Some users give the settings with the torrent.
        const with_settings = (self.world.seed + ti + e.number) % 3 == 0;
        e.up_limit = if (with_settings) 1_000_000 + e.number else 0;
        e.tag = if (with_settings) e.number else null;
        e.seen = false;
        e.restored = false;
        e.progress = 0;
        e.announces.clearRetainingCapacity();
        const again = gpa.create(Again) catch @panic("OOM");
        again.* = .{ .run = self, .di = di, .ti = ti, .path = path, .magnet = magnet, .number = e.number };
        if (magnet) {
            self.world.count(.magnets_added);
            var body: std.ArrayList(u8) = .empty;
            body.print(gpa, "savepath={s}", .{path}) catch @panic("OOM");
            if (e.tag) |tag| body.print(gpa, "&upLimit={d}&tags=t{d}", .{ e.up_limit, tag }) catch @panic("OOM");
            body.appendSlice(gpa, "&urls=") catch @panic("OOM");
            content.percent(&body, t.magnet);
            self.clients[di].call(.{ .method = "POST", .path = "/api/v2/torrents/add", .body = body.items, .ctx = again, .done = addAnswered });
            return;
        }
        self.world.count(.torrents_added);
        const line = "--simulatedboundary";
        var body: std.ArrayList(u8) = .empty;
        body.print(gpa, line ++ "\r\nContent-Disposition: form-data; name=\"savepath\"\r\n\r\n{s}\r\n", .{path}) catch @panic("OOM");
        if (e.tag) |tag| {
            body.print(gpa, line ++ "\r\nContent-Disposition: form-data; name=\"upLimit\"\r\n\r\n{d}\r\n", .{e.up_limit}) catch @panic("OOM");
            body.print(gpa, line ++ "\r\nContent-Disposition: form-data; name=\"tags\"\r\n\r\nt{d}\r\n", .{tag}) catch @panic("OOM");
        }
        body.appendSlice(gpa, line ++ "\r\nContent-Disposition: form-data; name=\"torrents\"; filename=\"t.torrent\"\r\nContent-Type: application/x-bittorrent\r\n\r\n") catch @panic("OOM");
        body.appendSlice(gpa, t.bytes) catch @panic("OOM");
        body.appendSlice(gpa, "\r\n" ++ line ++ "--\r\n") catch @panic("OOM");
        self.clients[di].call(.{
            .method = "POST",
            .path = "/api/v2/torrents/add",
            .content_type = "multipart/form-data; boundary=simulatedboundary",
            .body = body.items,
            .ctx = again,
            .done = addAnswered,
        });
    }

    const Again = struct { run: *Run, di: usize, ti: usize, path: []const u8, magnet: bool, number: u32 };

    fn addAgain(again: *Again) void {
        const e = &again.run.entries[again.di][again.ti];
        if (!e.retrying or e.number != again.number) return;
        again.run.add(again.di, again.ti, again.path, again.magnet);
    }

    fn addAnswered(client: *Client, call: client_mod.Call, status: u16, body: []const u8) void {
        const again: *Again = @ptrCast(@alignCast(call.ctx.?));
        const e = &again.run.entries[again.di][again.ti];
        const w = client.world;
        // The files of the same torrent must be gone first.
        // A magnet link is refused with 200 and "Fails.", as in qBittorrent.
        const refused = status == 409 or std.mem.eql(u8, body, "Fails.");
        if (refused and e.files_deleted_at != 0 and w.now < e.files_deleted_at + 60 * sec) {
            w.count(.adds_refused);
            // Someone deleted it again meanwhile, or the daemon has it already.
            if (e.number != again.number or !e.present) return;
            e.retrying = true;
            e.changed = w.now;
            w.after(2 * sec, again, addAgain);
            return;
        }
        if (status >= 300 or refused) client.world.fail("add-rejected", "{s}: a valid torrent was rejected: {d} {s}", .{ client.daemon.host.name, status, body });
    }

    fn keepPieces(self: *Run, di: usize, age: u64) void {
        for (self.entries[di]) |*e| {
            for (e.kept, e.have_since) |*kept, since| kept.* = since != 0 and since + age <= self.world.now;
            @memset(e.have_since, 0);
            e.restarted_at = std.math.maxInt(u64);
        }
    }

    // ── What others see of a daemon ─────────────────────────

    fn entryOf(self: *Run, ip: [4]u8, hash: *const [20]u8) ?struct { *Entry, *Daemon, *Torrent } {
        for (self.daemons, 0..) |d, i| if (std.mem.eql(u8, &d.host.ip, &ip)) {
            for (self.torrents, 0..) |t, k| if (std.mem.eql(u8, &t.hash, hash)) return .{ &self.entries[i][k], d, t };
        };
        return null;
    }

    /// `grace` is for what was already on its way when the user called.
    fn mustBeQuiet(self: *Run, e: *Entry, grace: u64) bool {
        const w = self.world;
        return (e.paused or !e.present) and w.now > e.changed + grace and w.now > self.last_silence + 60 * sec;
    }

    fn onObserved(ip: [4]u8, opened: u64, torrent: *Torrent, what: seed_mod.Observed) void {
        const self = run_state;
        const e, const d, const t = self.entryOf(ip, &torrent.hash) orelse return;
        if (what == .block) {
            e.received += what.block;
            return;
        }
        if (self.mustBeQuiet(e, 60 * sec)) self.world.fail(if (e.present) "paused-but-active" else "deleted-but-active", "{s} sends a {s} for torrent {d}", .{ d.host.name, @tagName(what), t.index });
        switch (what) {
            // Not what the last process sent and the network brings only now.
            .request => |piece| if (e.present and e.kept[piece] and opened > e.restarted_at)
                self.world.fail("downloaded-again", "{s} asks for piece {d} of torrent {d}, which it had before it restarted", .{ d.host.name, piece, t.index }),
            else => {},
        }
    }

    fn onAnnounce(a: tracker_mod.Announce) void {
        const self = run_state;
        const w = self.world;
        const e, const d, const t = self.entryOf(a.from, &a.hash) orelse return;
        if (a.event == .stopped) {
            if (self.quiet and !a.was_member) w.fail("left-twice", "{s} leaves the swarm of torrent {d}, but it is not in it", .{ d.host.name, t.index });
            return;
        }
        // BEP 15 repeats an unanswered request after 15, 30, 60 and 120 s.
        if (self.mustBeQuiet(e, if (self.quiet) 60 * sec else 300 * sec)) w.fail(if (e.present) "paused-but-active" else "deleted-but-active", "{s} announces torrent {d}", .{ d.host.name, t.index });
        // A tracker bans clients that ask much more often than it allows.
        e.announces.append(gpa, w.now) catch @panic("OOM");
        const limit = 20;
        const list = e.announces.items;
        if (list.len > limit and w.now - list[list.len - 1 - limit] < 60 * sec)
            w.fail("announce-flood", "{s} announced torrent {d} {d} times in one minute", .{ d.host.name, t.index, limit });
    }

    /// The trackers must know which torrents run. Private ones count the time
    /// that a peer is in the swarm, and others get its address from them.
    fn checkSwarms(self: *Run) void {
        const w = self.world;
        const grace = 60 * sec;
        for (self.daemons, self.entries) |d, list| for (list, self.torrents) |*e, t| {
            if (d.program == null or d.stopping or e.unsure) continue;
            if (e.left_at) |left_at| if (left_at >= self.calm_since and w.now > left_at + grace) {
                e.left_at = null;
                w.count(.swarms_left);
                for (t.trackers) |k| {
                    const member = self.trackers[k].memberAt(t.hash, d.host.ip) orelse continue;
                    // A process that was killed, or a torrent that was deleted
                    // while a tracker was down, may have left it there.
                    if (member.seen <= @max(e.restarted_at, e.added_at)) continue;
                    w.fail("still-in-swarm", "{s} {s} torrent {d}, but {s} still has it in the swarm", .{
                        d.host.name, if (e.present) "paused" else "deleted", t.index, self.trackers[k].host.name,
                    });
                }
            };
            if (e.active_since) |since| if (self.quiet and w.now > since + grace) {
                w.count(.swarms_joined);
                for (t.trackers) |k| if (self.trackers[k].memberAt(t.hash, d.host.ip) == null)
                    w.fail("not-in-swarm", "{s} runs torrent {d}, but {s} does not have it in the swarm", .{ d.host.name, t.index, self.trackers[k].host.name });
            };
        };
    }

    fn poll(self: *Run) void {
        if (!self.polling) return;
        const w = self.world;
        self.checkSwarms();
        for (self.clients, self.daemons) |c, d| {
            const p = d.program orelse continue;
            if (d.stopping) continue;
            if (p.sessions.ban_list) |bans| if (bans.ruleCount() > 0)
                w.fail("honest-peer-banned", "{s} banned a peer, but no peer ever sends wrong data", .{d.host.name});
            if (d.stopping) continue;
            c.call(.{ .method = "GET", .path = "/api/v2/torrents/info", .ctx = self, .done = listed });
        }
        w.after(5 * sec, self, poll);
    }

    fn listed(client: *Client, _: client_mod.Call, _: u16, body: []const u8) void {
        const self = run_state;
        const w = self.world;
        const di = client.daemon.index;
        const parsed = std.json.parseFromSlice(std.json.Value, gpa, body, .{}) catch unreachable;
        defer parsed.deinit();
        if (parsed.value != .array) w.fail("api-bad-json", "torrents/info is not a list: {s}", .{body});
        for (self.entries[di], self.torrents) |*e, t| {
            const settled = w.now > e.changed + 20 * sec;
            const row = for (parsed.value.array.items) |v| {
                if (std.mem.eql(u8, v.object.get("hash").?.string, &t.hex)) break v.object;
            } else {
                if (settled and e.unsure) {
                    e.unsure = false;
                    e.present = false;
                }
                // An answer can be older than the change.
                if (e.present and w.now > e.changed + 20 * sec) w.fail("torrent-lost", "{s} does not list torrent {d}", .{ client.daemon.host.name, t.index });
                continue;
            };
            const save_path = row.get("save_path").?.string;
            const stopped_now = for ([_][]const u8{ "stopped", "paused" }) |s| {
                if (std.mem.startsWith(u8, row.get("state").?.string, s)) break true;
            } else false;
            if (settled and e.unsure) {
                e.unsure = false;
                e.present = true;
                e.paused = stopped_now;
                e.path = gpa.dupe(u8, save_path) catch @panic("OOM");
                e.up_limit = @intCast(row.get("up_limit").?.integer);
                const tags = row.get("tags").?.string;
                e.tag = if (tags.len == 0) null else std.fmt.parseInt(u32, tags[1..], 10) catch null;
            }
            if (!e.present) {
                if (settled) w.fail("torrent-not-deleted", "{s} still lists torrent {d}", .{ client.daemon.host.name, t.index });
                continue;
            }
            e.seen = true;
            if (settled) self.checkSettings(client, e, t, row, stopped_now, save_path);
            const state = row.get("state").?.string;
            @memset(&e.state, ' ');
            @memcpy(e.state[0..@min(16, state.len)], state[0..@min(16, state.len)]);
            e.progress = switch (row.get("progress").?) {
                .float => |f| f,
                .integer => |n| @floatFromInt(n),
                else => w.fail("api-bad-json", "progress is not a number", .{}),
            };
            if (e.progress < 0 or e.progress > 1) w.fail("api-bad-value", "progress is {d}", .{e.progress});
            if (std.mem.eql(u8, state, "error")) w.fail("torrent-error", "{s} reports an error for torrent {d}, but nothing is wrong with it", .{ client.daemon.host.name, t.index });
            const active = for ([_][]const u8{ "downloading", "stalled", "uploading" }) |s| {
                if (std.mem.startsWith(u8, state, s)) break true;
            } else false;
            e.active_since = if (active) e.active_since orelse w.now else null;
            const queued = std.mem.startsWith(u8, state, "queued");
            // A torrent that is checked, moved or stopped leaves a place free.
            const busy = for ([_][]const u8{ "checking", "moving", "stopped", "paused" }) |s| {
                if (std.mem.startsWith(u8, state, s)) break true;
            } else false;
            if ((e.progress == 1) != e.was_done or busy != e.was_busy) self.forgetFlips(client.daemon.index);
            e.was_done = e.progress == 1;
            e.was_busy = busy;
            if (e.queued) |before| if (before != queued) {
                w.count(.queue_moves);
                e.flips += 1;
                // A torrent may wait for the next pass of the queue, so one way
                // in and out is allowed.
                if (e.flips > 2) w.fail("queue-flaps", "{s} moved torrent {d} in and out of the queue {d} times, but nothing happened", .{ client.daemon.host.name, t.index, e.flips });
            };
            e.queued = queued;
            if (w.now < e.changed + 20 * sec) continue;
            const done = e.progress == 1 and (std.mem.eql(u8, state, "uploading") or std.mem.eql(u8, state, "stalledUP") or std.mem.eql(u8, state, "queuedUP"));
            if (done and !e.complete) w.count(.completions);
            e.complete = done;
            if (e.progress > 0 and !e.paused) client.call(.{
                .method = "GET",
                .path = std.fmt.allocPrint(gpa, "/api/v2/torrents/pieceStates?hash={s}", .{&t.hex}) catch @panic("OOM"),
                .ctx = e,
                .done = pieces,
            });
        }
    }

    fn checkSettings(self: *Run, client: *Client, e: *Entry, t: *Torrent, row: std.json.ObjectMap, stopped_now: bool, save_path: []const u8) void {
        const w = self.world;
        const name = client.daemon.host.name;
        const up_limit = row.get("up_limit").?.integer;
        if (up_limit != e.up_limit) w.fail("setting-lost", "{s}: the upload limit of torrent {d} is {d}, but the user set {d}", .{ name, t.index, up_limit, e.up_limit });
        var buf: [16]u8 = undefined;
        const tag = if (e.tag) |n| std.fmt.bufPrint(&buf, "t{d}", .{n}) catch unreachable else "";
        const tags = row.get("tags").?.string;
        if (!std.mem.eql(u8, tags, tag)) w.fail("setting-lost", "{s}: the tags of torrent {d} are \"{s}\", but the user set \"{s}\"", .{ name, t.index, tags, tag });
        // A move stops and starts the torrent, and it takes time.
        if (w.now < e.moved_at + 120 * sec) return;
        if (stopped_now != e.paused) w.fail("wrong-run-state", "{s}: torrent {d} is {s}, but the user {s} it", .{
            name, t.index, row.get("state").?.string, if (e.paused) "stopped" else "started",
        });
        if (!std.mem.eql(u8, save_path, e.path)) w.fail("wrong-path", "{s}: torrent {d} is in {s}, but the user put it in {s}", .{ name, t.index, save_path, e.path });
    }

    fn pieces(client: *Client, call: client_mod.Call, status: u16, body: []const u8) void {
        const e: *Entry = @ptrCast(@alignCast(call.ctx.?));
        if (status != 200 or !e.present) return;
        const parsed = std.json.parseFromSlice([]const u8, gpa, "\"\"", .{}) catch unreachable;
        parsed.deinit();
        const list = std.json.parseFromSlice([]const std.json.Value, gpa, body, .{}) catch
            client.world.fail("api-bad-json", "pieceStates: {s}", .{body});
        defer list.deinit();
        for (list.value, 0..) |v, i| {
            if (i < e.have_since.len and v == .integer and v.integer == 2 and e.have_since[i] == 0) e.have_since[i] = client.world.now;
        }
    }

    // ── The end of a run ────────────────────────────────────

    fn allComplete(self: *Run) bool {
        for (self.entries) |list| for (list) |*e| if (e.present and !e.complete) return false;
        return true;
    }

    /// What the daemon thinks of its peers, for the report of a stall.
    fn describePeers(d: *Daemon) void {
        const el = d.program.?.event_loop;
        for (el.peers, 0..) |*p, i| if (p.state != .free) {
            std.debug.print("  slot {d}: torrent {d}, {f}, {s}, {s}choking us, we are {s}interested, piece {?d}, {d} requests open, {d}/{d} blocks, next piece {?d}, last block {d} s ago\n", .{
                i,                                   p.torrent_id,                                                  p.address,           @tagName(p.state), if (p.peer_choking) "" else "not ",
                if (p.am_interested) "" else "not ", p.current_piece,                                               p.inflight_requests, p.blocks_received, p.blocks_expected,
                p.next_piece,                        @as(i64, @intCast(el.clock.now())) - p.last_piece_received_at,
            });
        };
        for (el.torrents.items, 0..) |maybe, i| if (maybe) |tc| if (tc.piece_tracker) |pt| {
            std.debug.print("  torrent {d}: pieces", .{i});
            for (0..pt.piece_count) |k| {
                const piece: u32 = @intCast(k);
                std.debug.print("{s}", .{if (pt.isPieceComplete(piece)) " have" else if (pt.in_progress.has(piece)) " BUSY" else " none"});
            }
            std.debug.print("\n", .{});
        };
    }

    fn allRun(self: *Run) bool {
        for (self.daemons, self.restart_at) |d, at| if (d.program == null or at != null) return false;
        return true;
    }

    fn callsDone(self: *Run) bool {
        for (self.clients) |c| if (c.busy or c.queue.items.len > 0) return false;
        return true;
    }

    /// The trouble is over. Every torrent has a full source and a tracker that
    /// answers, so every download has to finish.
    fn settle(self: *Run) void {
        const w = self.world;
        w.faults = false;
        for (w.hosts.items) |h| h.silent = false;
        _ = self.spin(60 * sec, allRun);
        _ = self.spin(60 * sec, sure);
        w.log("no more faults", .{});
        // Requests from before may still wait for their time limit.
        if (!self.quiet) self.calm_since = w.now + 300 * sec;
        for (self.clients, 0..) |c, i| {
            for (self.entries[i], 0..) |*e, k| {
                if (!e.present and w.rng().boolean()) self.add(i, k, daemon_mod.save_root, false);
            }
            const any = for (self.entries[i]) |*e| {
                if (e.present) break true;
            } else false;
            if (any) {
                self.change(i, 0, true, .@"resume");
                c.post("/api/v2/torrents/resume", "hashes=all", .{});
            }
        }
        // After failures a daemon waits longer before each announce, at most 30
        // minutes, and a request times out after 2.
        const limit: u64 = if (self.quiet) 300 else 2400;
        if (!self.spin(limit * sec, allComplete)) {
            for (self.entries, self.daemons) |list, d| for (list, self.torrents) |*e, t| if (e.present and !e.complete) {
                var connected: usize = 0;
                for (self.seeds) |s| connected += @intFromBool(s.connectedTo(d.host.ip, t));
                describePeers(d);
                w.fail("not-completed", "{s}: torrent {d} is at {d:.4}, state {s}, {d} s after all trouble ended; connected to {d} seeds", .{
                    d.host.name, t.index, e.progress, std.mem.trim(u8, &e.state, " "), limit, connected,
                });
            };
        }
        _ = self.spin(60 * sec, null);
        for (self.entries, self.daemons) |list, d| for (list, self.torrents) |*e, t| {
            if (!e.present) continue;
            w.count(.downloads_completed);
            if (self.quiet and !e.disturbed) {
                w.count(.clean_downloads);
                // The last blocks may come from several peers at once.
                const allowed = t.data.len + t.data.len / 10 + 4 * @as(usize, t.piece_length);
                if (e.received > allowed and self.options.known.repeated_requests)
                    w.fail("downloaded-too-much", "{s} received {d} bytes from seeds for the {d} bytes of torrent {d}, though nothing went wrong", .{ d.host.name, e.received, t.data.len, t.index });
            }
            for (t.files) |f| {
                const path = std.fmt.allocPrint(gpa, "{s}/{s}", .{ e.path, f.path }) catch @panic("OOM");
                const got = d.disk.contents(path) orelse {
                    if (e.moving) continue; // A failed move is reported by the API.
                    std.debug.print("it should have {d} bytes; the files are:\n", .{f.length});
                    for (d.disk.files.keys(), d.disk.files.values()) |name, inode| std.debug.print("  {s} ({d} bytes)\n", .{ name, inode.data.items.len });
                    w.fail("file-missing", "{s}: torrent {d} is complete, but {s} does not exist", .{ d.host.name, t.index, path });
                };
                if (!std.mem.eql(u8, got, t.data[f.offset..][0..f.length]))
                    w.fail("wrong-content", "{s}: torrent {d} is complete, but {s} has other bytes", .{ d.host.name, t.index, path });
                w.count(.files_verified);
            }
        };
    }

    /// Delete everything. The daemon has to give back all that it took.
    fn clean(self: *Run) void {
        const w = self.world;
        for (self.clients, 0..) |c, i| {
            const any = for (self.entries[i]) |*e| {
                if (e.present) break true;
            } else false;
            if (!any) continue;
            self.change(i, 0, true, .delete);
            c.post("/api/v2/torrents/delete", "hashes=all&deleteFiles=true", .{});
        }
        _ = self.spin(150 * sec, null);
        self.polling = false;
        _ = self.spin(10 * sec, callsDone);
        for (self.clients) |c| _ = c.forget();
        _ = self.spin(5 * sec, null);
        for (self.daemons) |d| {
            const p = d.program.?;
            const name = d.host.name;
            if (p.sessions.sessions.count() != 0) w.fail("not-given-back", "{s}: a session remains", .{name});
            if (p.event_loop.peer_count != 0) w.fail("not-given-back", "{s}: {d} peers remain", .{ name, p.event_loop.peer_count });
            if (p.event_loop.active_torrent_ids.items.len != 0) w.fail("not-given-back", "{s}: the event loop has a torrent", .{name});
            if (p.sessions.tracker_executor) |x| for (x.slots) |*slot| {
                if (slot.state != .free) w.fail("not-given-back", "{s}: an HTTP request slot is {s}", .{ name, @tagName(slot.state) });
            };
            if (p.sessions.udp_tracker_executor) |x| for (x.slots) |*slot| {
                if (slot.state != .free) w.fail("not-given-back", "{s}: a UDP request slot is {s}", .{ name, @tagName(slot.state) });
            };
            // The listeners, and connections to trackers that are kept.
            const open = d.host.openFdCount();
            if (open > 8) w.fail("not-given-back", "{s}: {d} descriptors are open", .{ name, open });
        }
    }

    fn noneRuns(self: *Run) bool {
        for (self.daemons) |d| if (d.running) return false;
        return true;
    }

    fn stop(self: *Run) void {
        for (self.daemons) |d| d.askToStop();
        if (!self.spin(60 * sec, noneRuns)) self.world.fail("exit-late", "a daemon was asked to stop and still runs", .{});
    }
};

fn report() void {
    const self = run_state;
    std.debug.print("\n{d} daemons, {d} trackers, {d} seeds, {d} torrents{s}\n", .{
        self.daemons.len, self.trackers.len, self.seeds.len, self.torrents.len, if (self.quiet) ", no faults" else "",
    });
    for (self.daemons) |d| std.debug.print("{s}: encryption {s}, PEX {}, listens {}, queueing {}\n", .{ d.host.name, @tagName(d.settings.encryption), d.settings.pex, d.settings.listen_for_peers, d.settings.queueing });
    for (self.torrents) |t| std.debug.print("torrent {d} is {x} {s}\n", .{ t.index, t.hash[0..4], t.name });
    std.debug.print("the operator did:\n", .{});
    for (self.operations.items) |line| std.debug.print("{s}\n", .{line});
}
