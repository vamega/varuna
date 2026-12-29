//! One run: a few daemons, trackers, seeds and API clients, a random operator,
//! faults, and then the checks.
//!
//! Nothing here knows a particular bug. The operator does what a user could
//! do, in random order. The promises that are checked are listed in
//! `docs/whole-daemon-simulation.md`, with the name that a failure prints.

const std = @import("std");
const printReport = @import("logging").report;
const varuna = @import("varuna");
const net = @import("net_compat");
const World = @import("world.zig");
const content = @import("content.zig");
const tracker_mod = @import("tracker.zig");
const seed_mod = @import("seed.zig");
const Dht = @import("dht.zig").Dht;
const Daemon = @import("daemon.zig").Daemon;
const daemon_mod = @import("daemon.zig");
const client_mod = @import("api_client.zig");
const Client = client_mod.Client;
const Torrent = content.Torrent;
const hostile = @import("hostile.zig");
const Disk = @import("disk.zig").Disk;
const Fault = @import("disk.zig").Fault;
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
    events: bool = false,
    db_dir: []const u8,
    known: Known = .{},
};

/// How often the API is asked for the torrents.
const poll_interval = 5 * sec;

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
    /// When it last told a tracker that it stops.
    stop_told_at: u64 = 0,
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
    /// Settings that must stay, also over a restart.
    up_limit: u64 = 0,
    tag: ?u32 = null,
    /// The API has listed it since the last start of the daemon.
    seen: bool = false,
    restarted_at: u64 = 0,
    /// The daemon went away so soon after a change that it may have saved it or
    /// not. What it lists after its restart counts.
    unsure: bool = false,
    /// Bytes of blocks that seeds sent for it.
    received: u64 = 0,
    /// The download limit that it has had since then, or 0.
    down_limit: u64 = 0,
    limited_since: u64 = 0,
    /// Whether anything happened that can make a download start over.
    disturbed: bool = false,
    /// What the last answer said, and how often the torrent went in or out of
    /// the queue since anything happened to any torrent of this daemon.
    queued: ?bool = null,
    was_done: bool = false,
    was_busy: bool = false,
    flips: u32 = 0,
    /// What the user called it and where it is filed. Null: never set.
    shown: ?[]const u8 = null,
    category: []const u8 = "",
    /// Before a move that a disk error may undo.
    old_path: []const u8 = "",
    next_path: []const u8 = "",
    /// The last time the disk failed for one of its files.
    disk_error_at: u64 = 0,
    /// The last time the user started it, as far as an answer confirmed.
    resumed_at: u64 = 0,
    /// The value `resumed_at` had before the latest start request, kept until
    /// the request is answered. A kill that loses the request, or the saved
    /// state, must not expect the start to have taken effect.
    resumed_before: ?u64 = null,
    /// Since when no write worked.
    writes_fail_since: u64 = 0,
    stopped_by_disk: bool = false,
    magnet: bool = false,
    /// When the daemon must have known the metadata.
    known_since: u64 = 0,
    /// Added with skip_checking, over files that were there.
    unchecked: bool = false,
    /// The piece in these files that has a wrong byte.
    damaged: ?u32 = null,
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
    hostile_call,
    hostile_preference,
    crafted_torrent,
    name,
    break_disk,
    fill_disk,
};

var run_state: *Run = undefined;

pub const Run = struct {
    world: *World.World,
    options: Options,
    daemons: []*Daemon,
    clients: []*Client,
    trackers: []*tracker_mod.Tracker,
    resolved: enum { starting, healthy, down, restarted } = .starting,
    seeds: []*seed_mod.Seed,
    /// Hostile peers. There is always an honest seed too.
    liars: []*seed_mod.Seed,
    /// A full seed that no tracker knows. Only PEX and the DHT tell about it.
    stranger: ?*seed_mod.Seed,
    /// Downloads from daemons that have torrents with unchecked files.
    taker: *seed_mod.Seed,
    look_again_at: u64 = 0,
    dht: ?*Dht,
    /// For each daemon and liar: since when it is banned, and how many wrong
    /// blocks it sent since then that the daemon had asked for.
    banned_since: [][]u64,
    /// The daemon stopped while this liar was banned, so it must be banned after
    /// the start.
    stays_banned: [][]bool,
    /// For each daemon: when the user last lifted all bans.
    bans_lifted_at: []u64,
    wrong_blocks: [][]u32,
    torrents: []*Torrent,
    entries: [][]Entry,
    /// No faults at all in this run, so everything has to be quick.
    quiet: bool,
    /// Clients send strange requests.
    hostile: bool,
    bad_disks: bool,
    crafted: std.ArrayList(Crafted) = .empty,
    /// Of torrents that the model does not know: their states, to see a change.
    strangers: []u64,
    /// Event-time slot summary of each daemon: what each torrent takes from the
    /// queue, whether it is finished, and the queue limits. A change means a
    /// place may have come free even if the next poll does not see it.
    slot_hashes: []u64,
    slot_known: []bool,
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
        w.show_events = options.events;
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
            .utp_loss = ([_]u8{ 0, 1, 3, 10 })[r.uintLessThan(usize, 4)],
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
            .liars = alloc(*seed_mod.Seed, if (r.boolean()) r.intRangeAtMost(usize, 1, 3) else 0),
            .stranger = null,
            .taker = undefined,
            .dht = null,
            .banned_since = undefined,
            .stays_banned = undefined,
            .bans_lifted_at = undefined,
            .wrong_blocks = undefined,
            .torrents = alloc(*Torrent, r.intRangeAtMost(usize, 1, 5)),
            .entries = undefined,
            .quiet = quiet,
            .calm_since = if (quiet) 0 else std.math.maxInt(u64),
            .hostile = r.boolean(),
            .bad_disks = !quiet and r.boolean(),
            .strangers = undefined,
            .slot_hashes = undefined,
            .slot_known = undefined,
            .restart_at = undefined,
            .stop_by = undefined,
        };
        // Hosts must exist before the daemons, whose addresses count from 1.
        self.clients = alloc(*Client, self.daemons.len);
        self.entries = alloc([]Entry, self.daemons.len);
        self.restart_at = alloc(?u64, self.daemons.len);
        self.stop_by = alloc(?u64, self.daemons.len);
        self.strangers = alloc(u64, self.daemons.len);
        @memset(self.strangers, 0);
        self.slot_hashes = alloc(u64, self.daemons.len);
        @memset(self.slot_hashes, 0);
        self.slot_known = alloc(bool, self.daemons.len);
        @memset(self.slot_known, false);
        daemon_mod.observeTick = observeTick;
        @memset(self.restart_at, null);
        @memset(self.stop_by, null);
        var rumour: seed_mod.Rumour = .{ 10, 0, 5, 1, 0, 0 };
        std.mem.writeInt(u16, rumour[4..], seed_mod.port, .big);
        if (r.boolean()) {
            self.stranger = seed_mod.Seed.create(w, "stranger", rumour[0..4].*, 0, w.between(5 * ms, 400 * ms));
            self.stranger.?.observe = onObserved;
            if (r.boolean()) {
                self.dht = Dht.create(w, rumour, onSearch);
                if (!quiet and r.boolean()) self.dht.?.silence(w.between(sec, 200 * sec));
            }
        }
        self.banned_since = alloc([]u64, self.daemons.len);
        self.stays_banned = alloc([]bool, self.daemons.len);
        self.bans_lifted_at = alloc(u64, self.daemons.len);
        @memset(self.bans_lifted_at, 0);
        self.wrong_blocks = alloc([]u32, self.daemons.len);
        for (self.banned_since, self.wrong_blocks, self.stays_banned) |*a, *b, *c| {
            c.* = alloc(bool, self.liars.len);
            @memset(c.*, false);
            a.* = alloc(u64, self.liars.len);
            b.* = alloc(u32, self.liars.len);
            @memset(a.*, 0);
            @memset(b.*, 0);
        }
        for (self.daemons, 0..) |*d, i| {
            d.* = Daemon.create(w, i, .{
                .encryption = encryption,
                .pex = r.boolean(),
                .listen_for_peers = r.uintLessThan(u8, 4) != 0,
                .transport = switch (r.uintLessThan(u8, 8)) {
                    0...3 => .tcp_only,
                    4 => .tcp_and_utp,
                    5 => .utp_only,
                    else => .{ .outgoing_tcp = false },
                },
                .queueing = r.uintLessThan(u8, 4) == 0,
                .dht = if (self.dht != null) &Dht.first else &.{},
            }, options.db_dir);
            d.*.disk.onOutcome = onDisk;
            for (foreign_files) |path| d.*.disk.putFile(path, path);
            self.clients[i] = Client.create(w, d.*);
            self.entries[i] = alloc(Entry, self.torrents.len);
            @memset(self.entries[i], .{});
        }
        // Keep numeric trackers in most runs. Named trackers exercise all
        // three policies, including a service restart during a lookup.
        const named_trackers = w.seed % 4 == 0;
        if (named_trackers) {
            w.dns_mode = switch (w.seed % 16) {
                4 => .auto,
                8 => .varlink,
                else => .c_ares,
            };
            if (w.dns_mode != .c_ares) self.listenResolved();
            const server = w.addHost("dns", @import("hooks.zig").Hooks.dns_ip);
            _ = w.bindUdp(server, 53, .{ .ctx = server, .onDatagram = answerDns });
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
            const name = std.fmt.allocPrint(gpa, "seed{d}", .{i}) catch @panic("OOM");
            s.* = seed_mod.Seed.create(w, name, .{ 10, 0, 2, @intCast(i + 1) }, if (quiet) 0 else r.uintLessThan(u8, 8), w.between(5 * ms, 400 * ms));
            s.*.observe = onObserved;
            if (self.stranger != null) s.*.rumour = rumour;
        }
        self.closeTcpPorts();
        self.taker = seed_mod.Seed.create(w, "taker", .{ 10, 0, 7, 1 }, 0, 0);
        self.taker.takes = true;
        for (self.liars, 0..) |*s, i| {
            const name = std.fmt.allocPrint(gpa, "liar{d}", .{i}) catch @panic("OOM");
            s.* = seed_mod.Seed.create(w, name, .{ 10, 0, 4, @intCast(i + 1) }, if (r.boolean()) 0 else 5, w.between(ms, 400 * ms));
            s.*.observe = onObserved;
            s.*.lie = r.enumValue(seed_mod.Lie);
            if (s.*.lie == .none) s.*.lie = .wrong_data;
            if (s.*.lie == .wrong_data) s.*.wrong = ([_]u8{ 10, 50, 100 })[r.uintLessThan(usize, 3)];
            s.*.wrong_metadata = r.boolean();
            w.count(.liars);
            if (r.boolean()) w.after(w.between(sec, 60 * sec), s.*, dialIn);
        }
        for (self.torrents, 0..) |*t, i| {
            var urls: std.ArrayList([]const u8) = .empty;
            const first = r.uintLessThan(usize, self.trackers.len);
            const n = r.intRangeAtMost(usize, 1, self.trackers.len);
            for (0..n) |k| {
                const host = self.trackers[(first + k) % self.trackers.len].host;
                const udp = r.uintLessThan(u8, 3) == 0;
                var buf: [64]u8 = undefined;
                const name = if (named_trackers)
                    std.fmt.bufPrint(&buf, "{s}.test", .{host.name}) catch @panic("OOM")
                else
                    std.fmt.bufPrint(&buf, "{d}.{d}.{d}.{d}", .{ host.ip[0], host.ip[1], host.ip[2], host.ip[3] }) catch @panic("OOM");
                urls.append(gpa, std.fmt.allocPrint(gpa, "{s}://{s}:{d}/announce", .{
                    if (udp) "udp" else "http", name, if (udp) tracker_mod.udp_port else tracker_mod.http_port,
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
                for (self.trackers) |tr| joinSwarms(tr, t.*, s);
            };
            for (self.liars) |s| {
                s.torrents.append(gpa, t.*) catch @panic("OOM");
                for (self.trackers) |tr| joinSwarms(tr, t.*, s);
            }
            self.taker.torrents.append(gpa, t.*) catch @panic("OOM");
            if (self.stranger) |s| s.torrents.append(gpa, t.*) catch @panic("OOM");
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

    /// If all daemons can dial over uTP, some seeds take nothing else.
    fn closeTcpPorts(self: *Run) void {
        for (self.daemons) |d| if (!d.settings.transport.outgoing_utp) return;
        var own: std.Random.DefaultPrng = .init(self.world.seed);
        const r = own.random();
        for (self.daemons) |d| if (d.settings.transport.incoming_tcp and r.boolean()) {
            d.settings.transport = .tcp_and_utp;
        };
        for (self.seeds) |s| s.host.tcp = r.enumValue(@TypeOf(s.host.tcp));
    }

    fn joinSwarms(tracker: *tracker_mod.Tracker, t: *const Torrent, s: *const seed_mod.Seed) void {
        const member: tracker_mod.Member = .{ .ip = s.host.ip, .port = seed_mod.port, .seen = 0, .left = 0 };
        for (t.swarms()) |hash| tracker.join(hash, member);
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
        if (unanswered) |at| if (self.bans_lifted_at[di] >= at) @memset(self.stays_banned[di], false);
        for (self.entries[di]) |*e| {
            if (unanswered) |at| if (e.changed >= at) {
                e.unsure = true;
            };
            if (e.unsure) {
                // The daemon may not have seen the start request, or may not
                // have saved it. Do not use its grace for the disk error.
                if (e.resumed_before) |before| {
                    e.resumed_at = before;
                    e.resumed_before = null;
                }
                @memset(e.kept, false);
                w.count(.unsure_restarts);
            }
        }
    }

    fn restarted(self: *Run, i: usize) void {
        self.daemons[i].start();
        _ = self.spin(10 * ms, null);
        self.forgetFlips(i);
        // How bad a peer is that is not banned yet, the daemon forgets.
        for (self.stays_banned[i], self.banned_since[i], self.wrong_blocks[i]) |stays, *since, *wrong| {
            if (stays) continue;
            since.* = 0;
            wrong.* = 0;
        }
        const now = self.world.now;
        for (self.entries[i]) |*e| {
            if (e.present and !e.unsure) self.world.count(.torrents_restored);
            e.changed = now;
            e.queued = null;
            e.active_since = null;
            e.seen = false;
            e.writes_fail_since = 0;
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
            .{ .add, 28 },          .{ .add_magnet, 12 },        .{ .pause, 6 },           .{ .@"resume", 6 },    .{ .delete, 10 },
            .{ .recheck, 5 },       .{ .reannounce, 5 },         .{ .move, 4 },            .{ .limits, 3 },       .{ .query, 8 },
            .{ .restart, 3 },       .{ .kill, 2 },               .{ .silence_tracker, 4 }, .{ .silence_seed, 3 }, .{ .wait, 3 },
            .{ .hostile_call, 25 }, .{ .hostile_preference, 6 }, .{ .crafted_torrent, 8 }, .{ .name, 6 },         .{ .break_disk, 12 },
            .{ .fill_disk, 6 },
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
            .hostile_call, .hostile_preference, .crafted_torrent, .name => if (!self.hostile) return,
            .break_disk, .fill_disk => if (!self.bad_disks) return,
            else => {},
        }
        if (d.program == null or d.stopping) return;
        for (self.entries[di]) |*x| if (x.unsure) {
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
                self.add(di, ti, if (self.hostile and r.boolean()) self.oddPath(r) else daemon_mod.save_root, magnet);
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
                client.call(.{
                    .method = "POST",
                    .path = "/api/v2/torrents/resume",
                    .body = std.fmt.allocPrint(gpa, "hashes={s}", .{hash}) catch @panic("OOM"),
                    .ctx = if (all) null else e,
                    .done = resumeAnswered,
                });
                w.count(.resumes);
            },
            .delete => {
                if (!e.present) return;
                const files = r.boolean();
                self.said(i, "{s} deletes {s}{s}", .{ d.host.name, if (all) "all" else t.name, if (files) " with files" else "" });
                self.change(di, ti, all, .delete);
                client.post("/api/v2/torrents/delete", "hashes={s}&deleteFiles={}", .{ hash, files });
                w.count(.deletes);
                // To start afresh. The daemon may still delete the old files.
                if (files and r.boolean()) {
                    self.said(i, "{s} adds {s} again", .{ d.host.name, t.name });
                    self.add(di, ti, e.path, false);
                }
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
                const path = if (self.hostile and r.boolean()) self.oddPath(r) else std.fmt.allocPrint(gpa, "{s}/moved{d}", .{ daemon_mod.save_root, r.uintLessThan(u8, 3) }) catch @panic("OOM");
                self.said(i, "{s} moves {s} to {s}", .{ d.host.name, t.name, path });
                self.change(di, ti, false, .move);
                e.moved_at = w.now;
                e.next_path = path;
                const req = gpa.create(Request) catch @panic("OOM");
                req.* = .{ .run = self, .entry = e, .path = path };
                client.call(.{ .method = "POST", .path = "/api/v2/torrents/setLocation", .ctx = req, .done = moveAnswered, .body = form("hashes", &t.hex, "location", path) });
                w.count(.moves);
            },
            .limits => {
                if (!e.present) return;
                const values = [_][]const u8{ "0", "1", "-1", "65536", "1000000", "9223372036854775807", "99999999999999999999", "", "18446744073709551615" };
                const value = values[r.uintLessThan(usize, values.len)];
                const which = r.uintLessThan(u8, 3);
                if (self.hostile and !e.unsure and r.boolean()) {
                    self.said(i, "{s} gives {s} the upload limit '{s}'", .{ d.host.name, t.name, value });
                    if (limitIn(value)) |limit| e.up_limit = limit;
                    e.changed = w.now;
                    const ctx = gpa.create([]const u8) catch @panic("OOM");
                    ctx.* = value;
                    client.call(.{ .method = "POST", .path = "/api/v2/torrents/setUploadLimit", .ctx = @ptrCast(ctx), .done = limitAnswered, .body = form("hashes", &t.hex, "limit", value) });
                    return;
                }
                if (r.boolean()) {
                    e.up_limit = r.intRangeAtMost(u64, 100_000, 10_000_000);
                    if (e.tag) |old| client.post("/api/v2/torrents/removeTags", "hashes={s}&tags=t{d}", .{ &t.hex, old });
                    e.tag = r.uintLessThan(u32, 1000);
                    self.said(i, "{s} gives {s} the upload limit {d} and the tag t{d}", .{ d.host.name, t.name, e.up_limit, e.tag.? });
                    e.changed = w.now;
                    client.post("/api/v2/torrents/setUploadLimit", "hashes={s}&limit={d}", .{ &t.hex, e.up_limit });
                    client.post("/api/v2/torrents/addTags", "hashes={s}&tags=t{d}", .{ &t.hex, e.tag.? });
                    return;
                }
                if (which == 0) e.down_limit = 0;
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
                self.keepBans(di, 0);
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
                self.keepBans(di, 10 * sec);
                for (self.entries[di]) |*x| if (x.changed + 10 * sec > w.now) {
                    x.unsure = true;
                };
                d.kill(power);
                self.stopped(d);
                self.restart_at[di] = w.now + r.intRangeAtMost(u64, 0, 20 * sec);
                w.count(.kills);
            },
            .hostile_call, .hostile_preference => {
                self.forgetFlips(di);
                e.changed = w.now;
                e.disturbed = true;
                const tracker = self.trackers[r.uintLessThan(usize, self.trackers.len)].host.ip;
                var limits_seeding = false;
                for (0..r.intRangeAtMost(usize, 1, 6)) |_| {
                    const text = if (kind == .hostile_call)
                        hostile.send(client, r, if (e.present) &t.hex else null, tracker)
                    else
                        hostile.setPreference(client, r);
                    self.said(i, "{s} is sent {s}", .{ d.host.name, text });
                    for ([_][]const u8{ "ShareLimits", "ratio", "seeding" }) |word| if (std.mem.indexOf(u8, text, word) != null) {
                        limits_seeding = true;
                    };
                }
                self.undoHostile(di);
                // Such a limit may have stopped a torrent before it was undone.
                if (limits_seeding) for (self.entries[di], self.torrents, 0..) |*x, other, k| if (x.present and !x.paused) {
                    self.change(di, k, false, .@"resume");
                    client.call(.{
                        .method = "POST",
                        .path = "/api/v2/torrents/resume",
                        .body = std.fmt.allocPrint(gpa, "hashes={s}", .{&other.hex}) catch @panic("OOM"),
                        .ctx = x,
                        .done = resumeAnswered,
                    });
                };
                if (e.present) hostile.undoFiles(client, t);
            },
            .crafted_torrent => {
                self.said(i, "{s} is sent a crafted torrent file", .{d.host.name});
                self.forgetFlips(di);
                const tracker = self.trackers[r.uintLessThan(usize, self.trackers.len)].host.ip;
                const hex = hostile.upload(client, r, tracker, t.name);
                self.crafted.append(gpa, .{ .di = di, .hex = hex }) catch @panic("OOM");
            },
            .name => {
                if (!e.present) return;
                const word = hostile.words[r.uintLessThan(usize, hostile.words.len)];
                const naming = gpa.create(Naming) catch @panic("OOM");
                naming.* = .{ .run = self, .entry = e, .number = e.number, .text = word };
                e.changed = w.now;
                if (r.boolean()) {
                    self.said(i, "{s} calls {s} {f}", .{ d.host.name, t.name, std.json.fmt(word, .{}) });
                    client.call(.{ .method = "POST", .path = "/api/v2/torrents/rename", .ctx = naming, .done = renamed, .body = form("hash", &t.hex, "name", word) });
                } else {
                    self.said(i, "{s} files {s} under {f}", .{ d.host.name, t.name, std.json.fmt(word, .{}) });
                    client.call(.{ .method = "POST", .path = "/api/v2/torrents/createCategory", .ctx = naming, .done = categoryMade, .body = form("category", word, "savePath", word) });
                    client.call(.{ .method = "POST", .path = "/api/v2/torrents/setCategory", .ctx = naming, .done = categorized, .body = form("hashes", &t.hex, "category", word) });
                    client.call(.{ .method = "GET", .path = "/api/v2/torrents/categories", .ctx = naming, .done = categoriesListed });
                }
            },
            .break_disk => {
                const fault = r.enumValue(Fault);
                const file: ?[]const u8 = if (e.present and r.boolean())
                    std.fmt.allocPrint(gpa, "{s}/{s}", .{ e.path, t.files[r.uintLessThan(usize, t.files.len)].path }) catch @panic("OOM")
                else
                    null;
                const time = r.intRangeAtMost(u64, sec, 200 * sec);
                self.said(i, "{s} of {s} is {s} for {d} s", .{ file orelse "the disk", d.host.name, @tagName(fault), time / sec });
                d.disk.fault = fault;
                d.disk.bad_file = file;
                w.after(time, d.disk, Disk.repair);
                // An idle disk has nothing to fail with.
                if (!e.present) self.add(di, ti, daemon_mod.save_root, false);
            },
            .fill_disk => {
                const left = r.uintLessThan(u64, 600_000);
                const time = r.intRangeAtMost(u64, sec, 200 * sec);
                self.said(i, "the disk of {s} has {d} bytes left for {d} s", .{ d.host.name, left, time / sec });
                d.disk.taken += d.disk.free() -| left;
                w.count(.full_disks);
                w.after(time, d.disk, Disk.repair);
                if (!e.present) self.add(di, ti, daemon_mod.save_root, false);
            },
            .silence_tracker, .silence_seed, .wait => unreachable,
        }
    }

    // ── Strange text ────────────────────────────────────────

    /// These may not change, whatever the daemon is asked to do.
    const foreign_files = [_][]const u8{ "/etc/passwd", "/data/keep", "/evil/keep" };

    const Crafted = struct { di: usize, hex: [40]u8 };
    const Naming = struct { run: *Run, entry: *Entry, number: u32, text: []const u8, made: bool = false };

    /// A folder below the save path with a name that must come back unchanged.
    fn oddPath(_: *Run, r: std.Random) []const u8 {
        const names = [_][]const u8{ "a&savepath=/evil", "a\r\nb", "%2e%2e%2f", "a+b c", "é日本", "100%", "\"]}", "\\n", "a|b,c;d=e", "'--", "$(x)`y`" };
        return std.fmt.allocPrint(gpa, "{s}/odd{s}{s}", .{ daemon_mod.save_root, if (r.boolean()) "/" else " ", names[r.uintLessThan(usize, names.len)] }) catch @panic("OOM");
    }

    fn form(a: []const u8, a_value: []const u8, b: []const u8, b_value: []const u8) []const u8 {
        var out: std.ArrayList(u8) = .empty;
        out.print(gpa, "{s}=", .{a}) catch @panic("OOM");
        content.percent(&out, a_value);
        out.print(gpa, "&{s}=", .{b}) catch @panic("OOM");
        content.percent(&out, b_value);
        return out.items;
    }

    /// The limit that the daemon has to read in this text. A negative one means
    /// no limit, as in qBittorrent.
    fn limitIn(text: []const u8) ?u64 {
        return @intCast(@max(0, std.fmt.parseInt(i64, text, 10) catch return null));
    }

    fn limitAnswered(client: *Client, call: client_mod.Call, status: u16, body: []const u8) void {
        const value = @as(*const []const u8, @ptrCast(@alignCast(call.ctx.?))).*;
        const right = limitIn(value) != null;
        if (right != (status < 300)) client.world.fail("wrong-answer", "the upload limit '{s}' is answered with {d} {s}", .{ value, status, body });
        client.world.count(if (right) .odd_limits_taken else .odd_limits_refused);
    }

    fn renamed(_: *Client, call: client_mod.Call, status: u16, _: []const u8) void {
        const n: *Naming = @ptrCast(@alignCast(call.ctx.?));
        if (status != 200 or n.entry.number != n.number) return;
        // A name is one line.
        const text = std.mem.replaceOwned(u8, gpa, std.mem.trim(u8, n.text, " \t\r\n"), "\r\n", " ") catch @panic("OOM");
        std.mem.replaceScalar(u8, text, '\n', ' ');
        n.entry.shown = text;
    }

    fn categoryMade(_: *Client, call: client_mod.Call, status: u16, _: []const u8) void {
        const n: *Naming = @ptrCast(@alignCast(call.ctx.?));
        n.made = status == 200;
    }

    fn categorized(_: *Client, call: client_mod.Call, status: u16, _: []const u8) void {
        const n: *Naming = @ptrCast(@alignCast(call.ctx.?));
        if (status == 200 and n.entry.number == n.number) n.entry.category = n.text;
    }

    fn categoriesListed(client: *Client, call: client_mod.Call, _: u16, body: []const u8) void {
        const n: *Naming = @ptrCast(@alignCast(call.ctx.?));
        if (!n.made) return;
        const parsed = std.json.parseFromSlice(std.json.Value, gpa, body, .{}) catch unreachable;
        defer parsed.deinit();
        if (parsed.value.object.get(n.text) == null)
            client.world.fail("text-changed", "{s}: the category {f} is not in {s}", .{ client.daemon.host.name, std.json.fmt(n.text, .{}), body });
    }

    /// Every file and folder must be where the user put a torrent.
    fn checkFolders(self: *Run) void {
        const w = self.world;
        for (self.daemons) |d| {
            for (foreign_files) |path| if (!std.mem.eql(u8, d.disk.contents(path) orelse "", path))
                w.fail("foreign-file-changed", "{s} changed {s}, which is not its own", .{ d.host.name, path });
            for (d.disk.files.keys()) |path| if (std.mem.indexOf(u8, path, "/.pad/") != null)
                w.fail("padding-on-disk", "{s} made the padding file {f}", .{ d.host.name, std.json.fmt(path, .{}) });
            for (d.disk.files.keys()) |path| if (!self.belongs(path) and !isOneOf(&foreign_files, path))
                w.fail("wrote-outside", "{s} made the file {f}", .{ d.host.name, std.json.fmt(path, .{}) });
            for (d.disk.dirs.keys()) |path| if (!self.belongs(path) and !isOneOf(&.{ "/", "/etc", "/evil", daemon_mod.save_root }, path))
                w.fail("wrote-outside", "{s} made the folder {f}", .{ d.host.name, std.json.fmt(path, .{}) });
        }
    }

    fn isOneOf(list: []const []const u8, path: []const u8) bool {
        for (list) |x| if (std.mem.eql(u8, x, path)) return true;
        return false;
    }

    fn belongs(self: *Run, path: []const u8) bool {
        if (std.mem.eql(u8, path, hostile.crafted_root) or std.mem.startsWith(u8, path, hostile.crafted_root ++ "/")) return true;
        const root = daemon_mod.save_root ++ "/";
        if (!std.mem.startsWith(u8, path, root)) return false;
        const below = path[root.len..];
        for ([_][]const u8{ "moved", "odd" }) |own| if (std.mem.startsWith(u8, below, own)) return true;
        for (self.torrents) |t| {
            const top = std.mem.sliceTo(t.files[0].path, '/');
            if (std.mem.startsWith(u8, below, top)) return true;
        }
        return false;
    }

    // ── Disks ───────────────────────────────────────────────

    fn onDisk(disk: *Disk, path: []const u8, kind: Disk.Kind, err: ?anyerror) void {
        const self = run_state;
        const now = self.world.now;
        for (self.daemons, 0..) |d, i| if (d.disk == disk) {
            for (self.entries[i], self.torrents) |*e, t| {
                const what = owns(e, t, path);
                if (what == .no) continue;
                if (err == null) {
                    e.writes_fail_since = 0;
                    continue;
                }
                e.disk_error_at = now;
                e.disturbed = true;
                if (kind != .read and what == .file and e.writes_fail_since == 0) e.writes_fail_since = now;
                @memset(e.have_since, 0);
                @memset(e.kept, false);
            }
        };
    }

    /// Whether an error state is right: the disk failed since the user started
    /// the torrent. What was on its way then is tried for 6 more seconds.
    fn diskMayStop(self: *Run, e: *const Entry) bool {
        return e.disk_error_at != 0 and (self.world.now < e.resumed_at + 20 * sec or e.disk_error_at + 10 * sec > e.resumed_at);
    }

    /// Whether the path is one of its files, or a folder on the way to one.
    fn owns(e: *const Entry, t: *const Torrent, path: []const u8) enum { no, folder, file } {
        for ([_][]const u8{ e.path, e.next_path, e.old_path }) |root| for (t.files) |f| {
            if (root.len == 0) continue;
            const full = std.fmt.allocPrint(gpa, "{s}/{s}", .{ root, f.path }) catch @panic("OOM");
            defer gpa.free(full);
            if (std.mem.eql(u8, full, path)) return .file;
            if (std.mem.startsWith(u8, full, path) and full[path.len] == '/') return .folder;
        };
        return .no;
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
            if (what == .@"resume") {
                e.resumed_before = e.resumed_at;
            } else {
                e.resumed_before = null;
            }
            switch (what) {
                .pause => {
                    if (!e.paused) e.left_at = self.world.now;
                    e.paused = true;
                },
                .@"resume" => {
                    e.paused = false;
                    e.left_at = null;
                    // `resumed_at` waits for the answer: a request that the
                    // kill lost must not give the disk error a new grace.
                    e.writes_fail_since = 0;
                    e.stopped_by_disk = false;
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
            if (what == .recheck) e.unchecked = false;
            // These may read or lose files, so nothing is certain about pieces.
            if (what != .reannounce and what != .pause and what != .@"resume") {
                @memset(e.have_since, 0);
                @memset(e.kept, false);
            }
        }
    }

    const Request = struct { run: *Run, entry: *Entry, path: []const u8 };

    fn resumeAnswered(client: *Client, call: client_mod.Call, status: u16, _: []const u8) void {
        if (status >= 300) return;
        const self = run_state;
        if (call.ctx) |ctx| {
            const e: *Entry = @ptrCast(@alignCast(ctx));
            e.resumed_at = client.world.now;
        } else {
            for (self.entries[client.daemon.index]) |*e| if (e.present and !e.paused) {
                e.resumed_at = client.world.now;
            };
        }
    }

    /// A daemon finished a pass of its main loop. Record what takes a queue
    /// place at this moment, so a completion or a stopped torrent between two
    /// polls resets the queue movement count even when both polls look the same.
    fn observeTick(d: *Daemon) void {
        const self = run_state;
        const p = d.program orelse return;
        const di = d.index;
        const Wyhash = std.hash.Wyhash;
        var h: u64 = 0;
        var it = p.sessions.sessions.iterator();
        while (it.next()) |entry| {
            const session = entry.value_ptr.*;
            const kind: u8 = if (session.force_start) 0 else switch (session.state) {
                .paused, .stopped => if (session.resume_after_move) (if (session.isFinished()) 5 else 4) else 1,
                .@"error" => 1,
                .checking => 2,
                .metadata_fetching => if (session.isFinished()) 9 else 8,
                .downloading, .seeding, .queued => if (session.isFinished()) 5 else 4,
            };
            h = Wyhash.hash(h, entry.key_ptr.*);
            h = Wyhash.hash(h, &[_]u8{kind});
        }
        const cfg = p.sessions.queue_manager.config;
        h = Wyhash.hash(h, std.mem.asBytes(&cfg.enabled));
        h = Wyhash.hash(h, std.mem.asBytes(&cfg.max_active_downloads));
        h = Wyhash.hash(h, std.mem.asBytes(&cfg.max_active_uploads));
        h = Wyhash.hash(h, std.mem.asBytes(&cfg.max_active_torrents));
        if (self.slot_known[di] and self.slot_hashes[di] != h) self.forgetFlips(di);
        self.slot_hashes[di] = h;
        self.slot_known[di] = true;
    }

    fn moveAnswered(_: *Client, call: client_mod.Call, status: u16, _: []const u8) void {
        const req: *Request = @ptrCast(@alignCast(call.ctx.?));
        if (status < 300) {
            req.entry.old_path = req.entry.path;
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
        e.shown = null;
        e.old_path = "";
        e.next_path = "";
        e.category = "";
        e.disk_error_at = 0;
        e.resumed_at = self.world.now;
        e.resumed_before = null;
        e.writes_fail_since = 0;
        e.stopped_by_disk = false;
        // Sooner or later the memory of the files is needed for something else.
        self.daemons[di].disk.dropAllCleanPages();
        // Some users give the settings with the torrent.
        const with_settings = (self.world.seed + ti + e.number) % 3 == 0;
        e.up_limit = if (with_settings) 1_000_000 + e.number else 0;
        e.tag = if (with_settings) e.number else null;
        // So that the download takes about 15 seconds.
        e.down_limit = if ((self.world.seed + ti + e.number) % 3 == 1) t.data.len / 15 + 1 else 0;
        e.limited_since = self.world.now;
        e.seen = false;
        e.progress = 0;
        e.magnet = magnet;
        e.known_since = 0;
        e.unchecked = false;
        e.damaged = null;
        e.announces.clearRetainingCapacity();
        if (magnet) {
            self.world.count(.magnets_added);
            var body: std.ArrayList(u8) = .empty;
            body.appendSlice(gpa, "savepath=") catch @panic("OOM");
            content.percent(&body, path);
            if (e.tag) |tag| body.print(gpa, "&upLimit={d}&tags=t{d}", .{ e.up_limit, tag }) catch @panic("OOM");
            if (e.down_limit > 0) body.print(gpa, "&dlLimit={d}", .{e.down_limit}) catch @panic("OOM");
            body.appendSlice(gpa, "&urls=") catch @panic("OOM");
            content.percent(&body, t.magnet);
            self.clients[di].call(.{ .method = "POST", .path = "/api/v2/torrents/add", .body = body.items, .ctx = t, .done = addAnswered });
            return;
        }
        self.world.count(.torrents_added);
        const file = if (t.comesWithoutHashes()) t.bytes_without_hashes else t.bytes;
        const unchecked = (self.world.seed + 3 * ti + e.number) % 4 == 1 and self.putFiles(di, ti);
        if (!with_settings and !unchecked and std.mem.eql(u8, path, daemon_mod.save_root) and (self.world.seed + ti) % 2 == 0) {
            // Some programs send only the file. No text in it is a parameter.
            e.down_limit = 0;
            const types = [_][]const u8{ "application/x-bittorrent", "application/x-www-form-urlencoded" };
            self.clients[di].call(.{ .method = "POST", .path = "/api/v2/torrents/add", .content_type = types[e.number % 2], .body = file, .ctx = t, .done = addAnswered });
            return;
        }
        const line = "--simulatedboundary";
        var body: std.ArrayList(u8) = .empty;
        body.print(gpa, line ++ "\r\nContent-Disposition: form-data; name=\"savepath\"\r\n\r\n{s}\r\n", .{path}) catch @panic("OOM");
        if (e.tag) |tag| {
            body.print(gpa, line ++ "\r\nContent-Disposition: form-data; name=\"upLimit\"\r\n\r\n{d}\r\n", .{e.up_limit}) catch @panic("OOM");
            body.print(gpa, line ++ "\r\nContent-Disposition: form-data; name=\"tags\"\r\n\r\nt{d}\r\n", .{tag}) catch @panic("OOM");
        }
        if (unchecked) body.print(gpa, line ++ "\r\nContent-Disposition: form-data; name=\"skip_checking\"\r\n\r\ntrue\r\n", .{}) catch @panic("OOM");
        if (e.down_limit > 0) body.print(gpa, line ++ "\r\nContent-Disposition: form-data; name=\"dlLimit\"\r\n\r\n{d}\r\n", .{e.down_limit}) catch @panic("OOM");
        body.appendSlice(gpa, line ++ "\r\nContent-Disposition: form-data; name=\"torrents\"; filename=\"t.torrent\"\r\nContent-Type: application/x-bittorrent\r\n\r\n") catch @panic("OOM");
        body.appendSlice(gpa, file) catch @panic("OOM");
        body.appendSlice(gpa, "\r\n" ++ line ++ "--\r\n") catch @panic("OOM");
        self.clients[di].call(.{
            .method = "POST",
            .path = "/api/v2/torrents/add",
            .content_type = "multipart/form-data; boundary=simulatedboundary",
            .body = body.items,
            .ctx = t,
            .done = addAnswered,
        });
    }

    /// The files of another client, for a torrent that is added now. In one of
    /// two cases a byte is wrong, and in some a file is missing or too short.
    fn putFiles(self: *Run, di: usize, ti: usize) bool {
        const w = self.world;
        const disk = self.daemons[di].disk;
        const e = &self.entries[di][ti];
        const t = self.torrents[ti];
        if (disk.fault != null or disk.free() < 2 * t.data.len) return false;
        for (t.files) |f| {
            const path = filePath(e, f);
            defer gpa.free(path);
            if (disk.contents(path) != null) return false;
        }
        const kind = w.between(0, 9);
        const odd = t.files[w.between(0, t.files.len - 1)];
        for (t.files) |f| {
            const is_odd = f.offset == odd.offset and f.length > 0;
            if (is_odd and kind == 0) continue;
            const bytes = gpa.dupe(u8, t.data[f.offset..][0..f.length]) catch @panic("OOM");
            defer gpa.free(bytes);
            if (is_odd and kind >= 5) {
                const at = w.between(0, f.length - 1);
                bytes[at] ^= 1;
                e.damaged = @intCast((f.offset + at) / t.piece_length);
                w.count(.damaged_adds);
            }
            const path = filePath(e, f);
            defer gpa.free(path);
            disk.putFile(path, if (is_odd and kind == 1) bytes[0 .. bytes.len - 1] else bytes);
        }
        w.count(.unchecked_adds);
        // Without hashes the daemon has to check it at once.
        e.unchecked = !t.comesWithoutHashes();
        w.after(w.between(sec, 30 * sec), e, takePieces);
        return true;
    }

    /// The caller owns it.
    fn filePath(e: *const Entry, f: Torrent.File) []const u8 {
        return std.fmt.allocPrint(gpa, "{s}/{s}", .{ e.path, f.path }) catch @panic("OOM");
    }

    fn takePieces(e: *Entry) void {
        const self = run_state;
        if (!self.polling or !e.unchecked) return;
        for (self.entries, self.daemons) |list, d| for (list, self.torrents) |*other, t| if (other == e) {
            if (e.present and !e.paused and d.running and d.settings.listen_for_peers and !self.taker.connectedTo(d.host.ip, t))
                self.taker.dial(d.host.ip, daemon_mod.peer_port, t, if (d.settings.transport.incoming_tcp) .tcp else .utp);
        };
        if (e.present) self.world.after(self.world.between(5 * sec, 60 * sec), e, takePieces);
    }

    fn filesAreRight(d: *Daemon, e: *const Entry, t: *const Torrent) bool {
        for (t.files) |f| {
            const path = filePath(e, f);
            defer gpa.free(path);
            if (!std.mem.eql(u8, d.disk.contents(path) orelse return false, t.data[f.offset..][0..f.length])) return false;
        }
        return true;
    }

    /// Reads files, so it looks once a second and not after each event.
    fn noDamage(self: *Run) bool {
        if (self.world.now < self.look_again_at or !self.allComplete()) return false;
        self.look_again_at = self.world.now + sec;
        for (self.entries, self.daemons) |list, d| for (list, self.torrents) |*e, t| {
            if (e.present and e.damaged != null and !filesAreRight(d, e, t)) return false;
        };
        return true;
    }

    /// A wrong piece that nobody asked for is still there. A check finds it.
    fn recheckDamaged(self: *Run) void {
        for (self.entries, self.daemons, self.clients, 0..) |list, d, c, di| for (list, self.torrents, 0..) |*e, t, ti| {
            if (!e.present or e.damaged == null) continue;
            if (filesAreRight(d, e, t)) {
                if (e.unchecked) self.world.count(.damage_found);
                continue;
            }
            self.change(di, ti, false, .recheck);
            e.complete = false;
            c.post("/api/v2/torrents/recheck", "hashes={s}", .{&t.hex});
        };
    }

    fn addAnswered(client: *Client, call: client_mod.Call, status: u16, body: []const u8) void {
        const t: *const Torrent = @ptrCast(@alignCast(call.ctx.?));
        // A magnet link is refused with 200 and "Fails.", as in qBittorrent.
        if (status >= 300 or std.mem.eql(u8, body, "Fails.")) client.world.fail("add-rejected", "{s}: a valid torrent was rejected: {d} {s}", .{ client.daemon.host.name, status, body });
        // A daemon that ends may have freed its sessions already.
        if (client.daemon.stopping) return;
        const program = client.daemon.program orelse return;
        const session = program.sessions.sessions.get(&t.hex) orelse return;
        if (session.waits_for_old_files) client.world.count(.adds_during_deletion);
    }

    fn undoHostile(self: *Run, di: usize) void {
        hostile.undo(self.clients[di], self.daemons[di].settings.queueing);
        // It takes the download limits of all torrents away.
        for (self.entries[di]) |*e| e.down_limit = 0;
        // And all bans.
        @memset(self.banned_since[di], 0);
        @memset(self.wrong_blocks[di], 0);
        @memset(self.stays_banned[di], false);
        self.bans_lifted_at[di] = self.world.now;
    }

    /// The daemon is about to stop. A kill may lose a ban of the last moments.
    fn keepBans(self: *Run, di: usize, age: u64) void {
        const now = self.world.now;
        // The call that lifts the bans may still be on its way.
        const settled = self.bans_lifted_at[di] + 10 * sec <= now;
        for (self.banned_since[di], self.stays_banned[di]) |since, *stays| stays.* = settled and since != 0 and since + age <= now;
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
            for (self.torrents, 0..) |t, k| if (t.has(hash)) return .{ &self.entries[i][k], d, t };
        };
        return null;
    }

    /// `grace` is for what was already on its way when the user called.
    fn mustBeQuiet(self: *Run, e: *Entry, grace: u64) bool {
        const w = self.world;
        return (e.paused or !e.present) and w.now > e.changed + grace and w.now > self.last_silence + 60 * sec;
    }

    /// A hostile peer connects to some daemon.
    fn dialIn(liar: *seed_mod.Seed) void {
        const self = run_state;
        const w = self.world;
        const d = self.daemons[w.rng().uintLessThan(usize, self.daemons.len)];
        const t = self.torrents[w.rng().uintLessThan(usize, self.torrents.len)];
        if (d.running and !liar.connectedTo(d.host.ip, t)) {
            w.count(.dialed_in);
            liar.dial(d.host.ip, daemon_mod.peer_port, t, if (d.settings.transport.incoming_utp and w.rng().boolean()) .utp else .tcp);
        }
        w.after(w.between(sec, 120 * sec), liar, dialIn);
    }

    fn liarOf(self: *Run, seed: *seed_mod.Seed) ?usize {
        return std.mem.indexOfScalar(*seed_mod.Seed, self.liars, seed);
    }

    /// Whether the daemon knows that this torrent is private, for some time.
    fn knowsPrivate(self: *Run, e: *const Entry, t: *const Torrent) bool {
        const since = if (e.magnet) e.known_since else e.changed;
        return t.private and e.present and since != 0 and self.world.now > since + 30 * sec;
    }

    fn onSearch(ip: [4]u8, hash: [20]u8) void {
        const self = run_state;
        const e, const d, const t = self.entryOf(ip, &hash) orelse return;
        if (self.knowsPrivate(e, t)) self.world.fail("private-leaked", "{s} asks the DHT for torrent {d}, which is private", .{ d.host.name, t.index });
    }

    fn onObserved(seed: *seed_mod.Seed, ip: [4]u8, opened: u64, torrent: *Torrent, what: seed_mod.Observed) void {
        const self = run_state;
        const e, const d, const t = self.entryOf(ip, &torrent.hash) orelse return;
        if (self.liarOf(seed)) |i| {
            // The user may have lifted the ban since the last look.
            const bans = if (d.program) |p| (if (d.stopping) null else p.sessions.ban_list) else null;
            const banned = if (bans) |list| list.isBanned(.initIp4(seed.host.ip, 0)) else false;
            const wrong = &self.wrong_blocks[d.index][i];
            // After a ban it still sends until it learns that the connection ended.
            if (what == .wrong_block and what.wrong_block and !banned) wrong.* += 1;
            if (wrong.* > 40) self.world.fail("liar-not-banned", "{s} took {d} wrong blocks from {s}", .{ d.host.name, wrong.*, seed.host.name });
            const since = if (banned) self.banned_since[d.index][i] else 0;
            if ((what == .handshake or what == .request) and since != 0 and since + 30 * sec < self.world.now)
                self.world.fail("banned-peer-used", "{s} sends a {s} to {s}, which it banned {d} s ago", .{ d.host.name, @tagName(what), seed.host.name, (self.world.now - since) / sec });
        }
        if (what == .wrong_block) return;
        if (what == .gossip) {
            if (t.private) self.world.fail("private-leaked", "{s} offers or sends PEX for torrent {d}, which is private", .{ d.host.name, t.index });
            return;
        }
        if (seed == self.stranger and what == .request) {
            if (t.private) self.world.fail("private-peer-source", "{s} asks a peer that no tracker told for torrent {d}, which is private", .{ d.host.name, t.index });
            self.world.count(.strangers_asked);
        }
        if (seed == self.stranger and what == .handshake and self.knowsPrivate(e, t))
            self.world.fail("private-peer-source", "{s} connects to a peer that no tracker told for torrent {d}, which is private", .{ d.host.name, t.index });
        if (what == .block) {
            if (seed.host.tcp != .open and d.settings.transport.outgoing_tcp) self.world.count(.utp_blocks_after_tcp);
            e.received += what.block;
            if (self.quiet and !e.disturbed and e.down_limit > 0) {
                // A second's worth may come at once, and the last blocks from
                // several peers.
                const allowed = e.down_limit + e.down_limit * (self.world.now - e.limited_since) / sec + 4 * 16 * 1024;
                if (e.received > allowed) self.world.fail("limit-exceeded", "{s} received {d} bytes from seeds for torrent {d}, but its download limit of {d} allows {d} by now", .{ d.host.name, e.received, t.index, e.down_limit, allowed });
            }
            return;
        }
        if (self.mustBeQuiet(e, 60 * sec)) self.world.fail(if (e.present) "paused-but-active" else "deleted-but-active", "{s} sends a {s} for torrent {d}", .{ d.host.name, @tagName(what), t.index });
        switch (what) {
            // Not what the last process sent and the network brings only now.
            .request => |piece| if (e.present and e.kept[piece] and e.damaged != piece and opened > e.restarted_at)
                self.world.fail("downloaded-again", "{s} asks for piece {d} of torrent {d}, which it had before it restarted", .{ d.host.name, piece, t.index }),
            else => {},
        }
    }

    fn listenResolved(self: *Run) void {
        self.world.unix_listener = .{
            .address = varuna.io.dns.varlink.endpoint,
            .handler = .{ .ctx = self, .onData = resolveHostname, .onClose = closeResolved },
        };
    }

    fn closeResolved(_: *anyopaque, _: *World.Tcp) void {}

    fn restartResolved(self: *Run) void {
        self.resolved = .restarted;
        self.listenResolved();
    }

    fn resolveHostname(ctx: *anyopaque, stream: *World.Tcp) void {
        const self: *Run = @ptrCast(@alignCast(ctx));
        const frame = stream.received();
        const end = std.mem.indexOfScalar(u8, frame, 0) orelse return;
        defer stream.close();
        const ResolveCall = struct { method: []const u8, parameters: struct { name: []const u8 } };
        const request = std.json.parseFromSlice(ResolveCall, gpa, frame[0..end], .{}) catch
            self.world.fail("varlink-request", "invalid ResolveHostname call", .{});
        defer request.deinit();
        defer stream.consume(end + 1); // The parsed strings borrow the frame.
        if (!std.mem.eql(u8, request.value.method, varuna.io.dns.varlink.method))
            self.world.fail("varlink-request", "unexpected method {s}", .{request.value.method});
        switch (self.resolved) {
            .starting => self.resolved = .healthy,
            .healthy => if (self.world.faults) {
                // Drop the second request before the first reply byte.
                self.resolved = .down;
                self.world.unix_listener = null;
                self.world.after(7 * sec, self, restartResolved);
                return;
            },
            .down => return, // Another connection was already open.
            .restarted => self.world.count(if (self.world.dns_mode == .varlink) .strict_varlink_recovered else .varlink_recovered),
        }
        const label = std.mem.cutSuffix(u8, request.value.parameters.name, ".test") orelse "";
        for (self.trackers) |tracker| {
            if (!std.ascii.eqlIgnoreCase(label, tracker.host.name)) continue;
            var buf: [192]u8 = undefined;
            var writer = std.Io.Writer.fixed(&buf);
            // The JSON writer can turn a byte array into a string. The
            // protocol requires an array of numbers for every address.
            const ip = tracker.host.ip;
            const answer = .{ .family = 2, .address = .{ ip[0], ip[1], ip[2], ip[3] } };
            std.json.Stringify.value(.{ .parameters = .{ .addresses = .{answer} } }, .{}, &writer) catch unreachable;
            writer.writeByte(0) catch unreachable;
            return stream.write(writer.buffered());
        }
        stream.write("{\"error\":\"io.systemd.Resolve.NoSuchResourceRecord\"}\x00");
    }

    fn answerDns(ctx: *anyopaque, from: net.Address, data: []const u8) void {
        const server: *World.Host = @ptrCast(@alignCast(ctx));
        if (data.len < 13 or data.len < 13 + @as(usize, data[12])) return;
        const label = data[13..][0..data[12]];
        const reply: varuna.sim.dns.Reply = for (run_state.trackers) |tracker| {
            if (std.ascii.eqlIgnoreCase(label, tracker.host.name)) break .{ .address = tracker.host.ip };
        } else .nx_domain;
        var buf: [512]u8 = undefined;
        const bytes = varuna.sim.dns.answer(&buf, data, reply) catch return;
        const w = World.world;
        if (w.dns_mode == .auto) {
            if (run_state.resolved == .starting or run_state.resolved == .healthy)
                w.fail("dns-leaked", "automatic DNS bypassed a working Varlink service", .{});
            w.count(.dns_fallback);
        }
        w.count(.dns_questions);
        w.sendDatagram(server, 53, from, bytes);
    }

    fn onAnnounce(a: tracker_mod.Announce) void {
        const self = run_state;
        const w = self.world;
        const e, const d, const t = self.entryOf(a.from, &a.hash) orelse return;
        if (a.event == .stopped) {
            e.stop_told_at = w.now;
            // Strange requests can give a torrent the same tracker twice.
            if (self.quiet and !self.hostile and !a.was_member) w.fail("left-twice", "{s} leaves the swarm of torrent {d}, but it is not in it", .{ d.host.name, t.index });
            return;
        }
        // BEP 15 repeats an unanswered request after 15, 30, 60 and 120 s.
        if (self.mustBeQuiet(e, if (self.quiet) 60 * sec else 300 * sec)) w.fail(if (e.present) "paused-but-active" else "deleted-but-active", "{s} announces torrent {d}", .{ d.host.name, t.index });
        // A tracker bans clients that ask much more often than it allows.
        e.announces.append(gpa, w.now) catch @panic("OOM");
        // A hybrid torrent is in two swarms.
        const limit: usize = if (t.hash2 == null) 20 else 40;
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
                for (t.trackers) |k| for (t.swarms()) |hash| {
                    const member = self.trackers[k].memberAt(hash, d.host.ip) orelse continue;
                    // A process that was killed, or a torrent that was deleted
                    // while a tracker was down, may have left it there.
                    // So may one that the queue stopped during the faults.
                    if (member.seen <= @max(e.restarted_at, e.added_at, self.calm_since)) continue;
                    w.fail("still-in-swarm", "{s} {s} torrent {d}, but {s} still has it in the swarm", .{
                        d.host.name, if (e.present) "paused" else "deleted", t.index, self.trackers[k].host.name,
                    });
                };
            };
            // The queue may have stopped it since the last poll. If not, the next one tells.
            const poll_is_old = e.stop_told_at != 0 and w.now <= e.stop_told_at + poll_interval;
            if (e.active_since) |since| if (self.quiet and w.now > since + grace and !poll_is_old) {
                w.count(.swarms_joined);
                if (t.private) {
                    self.checkPrivateSwarms(d, e, t);
                    continue;
                }
                for (t.trackers) |k| for (t.swarms()) |hash| if (self.trackers[k].memberAt(hash, d.host.ip) == null)
                    w.fail("not-in-swarm", "{s} runs torrent {d}, but {s} does not have it in the swarm", .{ d.host.name, t.index, self.trackers[k].host.name });
            };
        };
    }

    fn checkPrivateSwarms(self: *Run, d: *const Daemon, e: *const Entry, t: *const Torrent) void {
        // Old memberships can survive a crash or an outage.
        const fresh_after = @max(e.added_at, e.restarted_at, self.calm_since);
        var joined = false;
        for (t.trackers) |k| {
            var swarms_joined: usize = 0;
            for (t.swarms()) |hash| if (self.trackers[k].memberAt(hash, d.host.ip)) |member| {
                if (member.seen > fresh_after) swarms_joined += 1;
            };
            if (swarms_joined == 0) continue;
            if (joined) self.world.fail("private-multiple-trackers", "{s} runs torrent {d} on more than one tracker", .{ d.host.name, t.index });
            if (swarms_joined != t.swarms().len)
                self.world.fail("not-in-swarm", "{s} runs private torrent {d}, but {s} has only {d} of its swarms", .{ d.host.name, t.index, self.trackers[k].host.name, swarms_joined });
            joined = true;
        }
        if (!joined) self.world.fail("not-in-swarm", "{s} runs private torrent {d}, but no tracker has it in the swarm", .{ d.host.name, t.index });
    }

    fn poll(self: *Run) void {
        if (!self.polling) return;
        const w = self.world;
        self.checkSwarms();
        for (self.clients, self.daemons) |c, d| {
            const p = d.program orelse continue;
            if (d.stopping) continue;
            if (p.sessions.ban_list) |bans| {
                for (w.hosts.items) |h| if (bans.isBanned(.initIp4(h.ip, 0))) {
                    const liar = for (self.liars) |s| {
                        if (s.host == h) break true;
                    } else false;
                    if (!liar) w.fail("honest-peer-banned", "{s} banned {s}, which never sent anything wrong", .{ d.host.name, h.name });
                };
                for (self.liars, self.banned_since[d.index], self.stays_banned[d.index]) |s, *since, *stays| {
                    const banned = bans.isBanned(.initIp4(s.host.ip, 0));
                    if (stays.*) {
                        stays.* = false;
                        if (!banned) w.fail("ban-lost", "{s} does not ban {s} any more after a restart", .{ d.host.name, s.host.name });
                        w.count(.bans_kept);
                    }
                    if (!banned) {
                        since.* = 0;
                    } else if (since.* == 0) {
                        since.* = w.now;
                        w.count(.liars_banned);
                    }
                }
            }
            if (d.stopping) continue;
            c.call(.{ .method = "GET", .path = "/api/v2/torrents/info", .ctx = self, .done = listed });
        }
        w.after(poll_interval, self, poll);
    }

    fn listed(client: *Client, _: client_mod.Call, _: u16, body: []const u8) void {
        const self = run_state;
        const w = self.world;
        const di = client.daemon.index;
        const parsed = std.json.parseFromSlice(std.json.Value, gpa, body, .{}) catch unreachable;
        defer parsed.deinit();
        if (parsed.value != .array) w.fail("api-bad-json", "torrents/info is not a list: {s}", .{body});
        self.lookAtStrangers(di, parsed.value.array.items);
        for (self.entries[di], self.torrents) |*e, t| {
            const settled = w.now > e.changed + 20 * sec;
            const row = for (parsed.value.array.items) |v| {
                if (std.mem.eql(u8, v.object.get("hash").?.string, &t.hex)) break v.object;
            } else {
                if (settled and e.unsure) {
                    e.unsure = false;
                    e.left_at = null;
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
                // A strange value may have stayed.
                if (self.hostile) self.undoHostile(di);
                e.shown = null;
                e.category = gpa.dupe(u8, row.get("category").?.string) catch @panic("OOM");
                e.unsure = false;
                e.left_at = null;
                e.present = true;
                e.paused = stopped_now;
                // A move that did not end yet leads to the other place.
                e.old_path = if (std.mem.eql(u8, save_path, e.path)) e.next_path else e.path;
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
            if (e.progress > 0 and e.known_since == 0) e.known_since = w.now;
            if (e.progress < 0 or e.progress > 1) w.fail("api-bad-value", "progress is {d}", .{e.progress});
            const active = for ([_][]const u8{ "downloading", "stalled", "uploading" }) |s| {
                if (std.mem.startsWith(u8, state, s)) break true;
            } else false;
            e.active_since = if (active) e.active_since orelse w.now else null;
            if (std.mem.eql(u8, state, "error") and self.diskMayStop(e)) {
                if (!e.stopped_by_disk) w.count(.torrents_stopped);
                e.stopped_by_disk = true;
                self.forgetFlips(di);
                // It may show pieces that it will read again.
                @memset(e.have_since, 0);
                e.writes_fail_since = 0;
                e.complete = false;
                continue;
            } else if (std.mem.eql(u8, state, "error")) {
                // The answer can be about the torrent before it was added again.
                if (!settled) continue;
                w.fail("torrent-error", "{s} reports an error for torrent {d}, but nothing is wrong with it", .{ client.daemon.host.name, t.index });
            }
            const loads = std.mem.eql(u8, state, "downloading") or std.mem.eql(u8, state, "stalledDL");
            // Without a peer nothing is written, and so nothing fails.
            if (loads and e.writes_fail_since != 0 and e.disk_error_at > e.writes_fail_since + 60 * sec)
                w.fail("disk-error-hidden", "{s} still downloads torrent {d}, but no write worked for {d} s", .{ client.daemon.host.name, t.index, (w.now - e.writes_fail_since) / sec });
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
        const category = row.get("category").?.string;
        if (!std.mem.eql(u8, category, e.category)) w.fail("setting-lost", "{s}: the category of torrent {d} is {f}, but the user set {f}", .{ name, t.index, std.json.fmt(category, .{}), std.json.fmt(e.category, .{}) });
        if (e.shown) |shown| {
            const got = row.get("name").?.string;
            if (!std.mem.eql(u8, got, shown)) w.fail("setting-lost", "{s}: the name of torrent {d} is {f}, but the user set {f}", .{ name, t.index, std.json.fmt(got, .{}), std.json.fmt(shown, .{}) });
            w.count(.texts_kept);
        }
        // A move stops and starts the torrent, and it takes time.
        if (w.now < e.moved_at + 120 * sec) return;
        // A move that the disk stopped leaves it where it was, and a resume may
        // finish the move later.
        if (e.disk_error_at + 10 * sec > e.moved_at and std.mem.eql(u8, save_path, e.old_path)) std.mem.swap([]const u8, &e.path, &e.old_path);
        if (self.diskMayStop(e)) return;
        if (stopped_now != e.paused) w.fail("wrong-run-state", "{s}: torrent {d} is {s}, but the user {s} it", .{
            name, t.index, row.get("state").?.string, if (e.paused) "stopped" else "started",
        });
        if (!std.mem.eql(u8, save_path, e.path)) w.fail("wrong-path", "{s}: torrent {d} is in {s}, but the user put it in {s}", .{ name, t.index, save_path, e.path });
    }

    /// A torrent that the model does not know takes a place in the queue too.
    fn lookAtStrangers(self: *Run, di: usize, rows: []const std.json.Value) void {
        var sum: u64 = 0;
        next: for (rows) |v| {
            const hash = v.object.get("hash").?.string;
            for (self.torrents) |t| if (std.mem.eql(u8, hash, &t.hex)) continue :next;
            for ([_][]const u8{ hash, v.object.get("state").?.string }) |text| sum = std.hash.Wyhash.hash(sum, text);
        }
        if (sum != self.strangers[di]) self.forgetFlips(di);
        self.strangers[di] = sum;
    }

    fn pieces(client: *Client, call: client_mod.Call, status: u16, body: []const u8) void {
        const e: *Entry = @ptrCast(@alignCast(call.ctx.?));
        if (status != 200 or !e.present) return;
        // The daemon has to check its pieces before it goes on.
        if (e.stopped_by_disk) return;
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
        for (el.peerSlots(), 0..) |*p, i| if (p.state != .free) {
            printReport("  slot {d}: torrent {d}, {f}, {s}, {s}choking us, we are {s}interested, piece {?d}, {d} requests open, {d}/{d} blocks, next piece {?d}, last block {d} s ago\n", .{
                i,                                   p.torrent_id,                                                  p.address,           @tagName(p.state), if (p.peer_choking) "" else "not ",
                if (p.am_interested) "" else "not ", p.current_piece,                                               p.inflight_requests, p.blocks_received, p.blocks_expected,
                p.next_piece,                        @as(i64, @intCast(el.clock.now())) - p.last_piece_received_at,
            });
        };
        for (el.torrents.items, 0..) |maybe, i| if (maybe) |tc| if (tc.piece_tracker) |pt| {
            printReport("  torrent {d}: pieces", .{i});
            for (0..pt.piece_count) |k| {
                const piece: u32 = @intCast(k);
                printReport("{s}", .{if (pt.isPieceComplete(piece)) " have" else if (pt.in_progress.has(piece)) " BUSY" else " none"});
            }
            printReport("\n", .{});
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
        for (self.daemons) |d| d.disk.repair();
        // The last retries.
        if (self.bad_disks) _ = self.spin(15 * sec, null);
        w.log("no more faults", .{});
        // Requests from before may still wait for their time limit.
        if (!self.quiet) self.calm_since = w.now + 300 * sec;
        for (self.crafted.items) |x| self.clients[x.di].post("/api/v2/torrents/delete", "hashes={s}&deleteFiles=true", .{&x.hex});
        for (self.clients, 0..) |c, i| {
            if (self.hostile) {
                self.undoHostile(i);
                for (self.torrents) |t| hostile.undoFiles(c, t);
            }
            for (self.entries[i], 0..) |*e, k| {
                if (!e.present and w.rng().boolean()) self.add(i, k, daemon_mod.save_root, false);
            }
            const any = for (self.entries[i]) |*e| {
                if (e.present) break true;
            } else false;
            if (any) {
                self.change(i, 0, true, .@"resume");
                c.call(.{ .method = "POST", .path = "/api/v2/torrents/resume", .body = "hashes=all", .done = resumeAnswered });
            }
        }
        // After failures a daemon waits longer before each announce, at most 30
        // minutes, and a request times out after 2.
        const limit: u64 = if (self.quiet) 300 else 2400;
        if (self.spin(limit * sec, allComplete)) {
            _ = self.spin(120 * sec, noDamage);
            self.recheckDamaged();
        }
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
        // `checkSettings` learns only then where a move has ended.
        var settled = w.now + 60 * sec;
        for (self.entries) |list| for (list) |e| {
            if (e.moved_at != 0) settled = @max(settled, e.moved_at + 130 * sec);
        };
        _ = self.spin(settled - w.now, null);
        self.checkFolders();
        // What is only in memory because a sync failed does not count.
        for (self.daemons) |d| d.disk.dropAllCleanPages();
        for (self.entries, self.daemons) |list, d| for (list, self.torrents) |*e, t| {
            if (!e.present) continue;
            w.count(.downloads_completed);
            if (t.private) w.count(.private_downloads);
            switch (t.version) {
                .v1 => {},
                .v2 => {
                    w.count(.v2_downloads);
                    if (e.magnet) w.count(.v2_magnet_downloads) else if (t.comesWithoutHashes()) w.count(.hashless_downloads);
                },
                .hybrid => w.count(if (e.magnet) .hybrid_magnet_downloads else .hybrid_downloads),
            }
            if (self.quiet and !e.disturbed and self.liars.len == 0) {
                w.count(.clean_downloads);
                if (e.down_limit > 0) w.count(.limited_downloads);
                // The last blocks may come from two peers.
                const last_blocks = @max(4 * @as(usize, t.piece_length), 8 * 16 * 1024);
                const allowed = t.data.len + t.data.len / 10 + last_blocks;
                if (e.received > allowed)
                    w.fail("downloaded-too-much", "{s} received {d} bytes from seeds for the {d} bytes of torrent {d}, though nothing went wrong", .{ d.host.name, e.received, t.data.len, t.index });
            }
            for (t.files) |f| {
                const path = std.fmt.allocPrint(gpa, "{s}/{s}", .{ e.path, f.path }) catch @panic("OOM");
                const got = d.disk.contents(path) orelse {
                    printReport("it should have {d} bytes; the files are:\n", .{f.length});
                    for (d.disk.files.keys(), d.disk.files.values()) |name, inode| printReport("  {s} ({d} bytes)\n", .{ name, inode.data.items.len });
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
        var to_go: std.ArrayList(struct { *Daemon, []const u8 }) = .empty;
        for (self.clients, 0..) |c, i| {
            const any = for (self.entries[i]) |*e| {
                if (e.present) break true;
            } else false;
            if (!any) continue;
            for (self.entries[i], self.torrents) |*e, t| if (e.present and !e.moving) for (t.files) |f| {
                to_go.append(gpa, .{ self.daemons[i], std.fmt.allocPrint(gpa, "{s}/{s}", .{ e.path, f.path }) catch @panic("OOM") }) catch @panic("OOM");
            };
            self.change(i, 0, true, .delete);
            c.post("/api/v2/torrents/delete", "hashes=all&deleteFiles=true", .{});
        }
        _ = self.spin(150 * sec, null);
        self.polling = false;
        _ = self.spin(10 * sec, callsDone);
        for (self.clients) |c| _ = c.forget();
        _ = self.spin(5 * sec, null);
        self.checkFolders();
        for (to_go.items) |x| if (x[0].disk.contents(x[1]) != null)
            w.fail("file-not-deleted", "{s} was told to delete {f}, but it is still there", .{ x[0].host.name, std.json.fmt(x[1], .{}) });
        for (self.daemons) |d| {
            const p = d.program.?;
            const name = d.host.name;
            if (p.sessions.sessions.count() != 0) w.fail("not-given-back", "{s}: a session remains", .{name});
            // A hostile peer may have dialed just now.
            var just_dialed: usize = 0;
            for (p.event_loop.peerSlots(), 0..) |*peer, slot| if (peer.state != .free) {
                just_dialed += @intFromBool(peer.mode == .inbound and peer.transport == .tcp);
                if (p.event_loop.clock.now() - p.event_loop.peer_times[slot].last_activity > 120) w.fail("not-given-back", "{s}: peer {f} remains in slot {d}: {t}, {t}, {t}", .{ name, peer.address, slot, peer.state, peer.mode, peer.transport });
            };
            if (p.event_loop.utp_manager) |m| for (0..m.connections.len) |i| {
                const socket = m.getSocket(@intCast(i)) orelse continue;
                const slot: u16 = @intCast(i);
                if (varuna.io.utp_handler.findPeerByUtpSlot(p.event_loop, slot) == null and varuna.io.utp_handler.findFetchByUtpSlot(p.event_loop, slot) == null)
                    w.fail("not-given-back", "{s}: a uTP connection to {f} belongs to no peer: {t}", .{ name, socket.remote_addr, socket.state });
            };
            if (p.event_loop.active_torrent_ids.items.len != 0) w.fail("not-given-back", "{s}: the event loop has a torrent", .{name});
            if (p.sessions.tracker_executor) |x| for (x.slots) |*slot| {
                if (slot.state != .free) w.fail("not-given-back", "{s}: an HTTP request slot is {s}", .{ name, @tagName(slot.state) });
            };
            if (p.sessions.udp_tracker_executor) |x| for (x.slots) |*slot| {
                if (slot.state != .free) w.fail("not-given-back", "{s}: a UDP request slot is {s}", .{ name, @tagName(slot.state) });
            };
            // What stays open: two listeners, the UDP socket, and connections to
            // trackers, which the daemon keeps for the next request.
            var kept: usize = 0;
            for (d.host.fds.items) |slot| switch (slot orelse continue) {
                .tcp => |x| for (self.trackers) |t| {
                    kept += @intFromBool(x.state == .open and std.mem.eql(u8, &x.remote_ip, &t.host.ip));
                },
                else => {},
            };
            const others = d.host.openFdCount() - kept;
            if (others > 3 + just_dialed or kept > 3 * self.trackers.len)
                w.fail("not-given-back", "{s}: {d} descriptors are open, and {d} connections to trackers", .{ name, others, kept });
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
    printReport("\n{d} daemons, {d} trackers, {d} seeds, {d} torrents{s}\n", .{
        self.daemons.len, self.trackers.len, self.seeds.len, self.torrents.len, if (self.quiet) ", no faults" else "",
    });
    for (self.daemons) |d| printReport("{s}: encryption {s}, PEX {}, listens {}, queueing {}, transport {}\n", .{ d.host.name, @tagName(d.settings.encryption), d.settings.pex, d.settings.listen_for_peers, d.settings.queueing, d.settings.transport.toBitfield() });
    for (self.liars, 0..) |s, i| {
        printReport("{s}: {s}", .{ s.host.name, @tagName(s.lie) });
        if (s.wrong_metadata) printReport(", wrong metadata", .{});
        if (s.lie == .wrong_data) printReport(" in {d}% of the blocks", .{s.wrong});
        for (self.wrong_blocks) |list| printReport(", {d} wrong", .{list[i]});
        printReport("\n", .{});
    }
    if (self.stranger != null) printReport("a peer that no tracker knows{s}\n", .{if (self.dht != null) ", and a DHT" else ""});
    for (self.torrents) |t| printReport("torrent {d} is {s} {x} {s}{s}\n", .{ t.index, @tagName(t.version), t.hash[0..4], t.name, if (t.private) ", private" else "" });
    printReport("the operator did:\n", .{});
    for (self.operations.items) |line| printReport("{s}\n", .{line});
}
