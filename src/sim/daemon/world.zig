//! The world outside the daemons in a whole-daemon simulation: one virtual
//! clock, one queue of events, hosts, TCP, UDP and disks.
//!
//! `WorldIO` implements the IO contract (`src/io/io_interface.zig`) on top of
//! it. Where the contract leaves freedom, the world uses it against the
//! daemon: operations take time, buffers are read and written as late as
//! possible, transfers are cut short, and a closed descriptor gives its number
//! to the next one. Memory is checked by `memory.zig`: the daemon may not free
//! what an operation still refers to.
//!
//! One process simulates one run. A failed check prints a report and ends the
//! process (see `World.fail`), so nothing here has to unwind.

const std = @import("std");
const printReport = @import("logging").report;
const varuna = @import("varuna");
const posix = @import("posix_compat");
const net = @import("net_compat");
const linux = std.os.linux;
const ifc = varuna.io.io_interface;
const utp = @import("utp.zig");
const Memory = @import("memory.zig").Memory;
const Disk = @import("disk.zig").Disk;
const Known = @import("known.zig").Known;

pub const ms = std.time.ns_per_ms;
pub const us = std.time.ns_per_us;
pub const sec = std.time.ns_per_s;

/// Virtual time starts here, so that times are plausible dates.
pub const epoch_ns: u64 = 1_700_000_000 * sec;

/// Memory of the simulator itself, outside the checked memory of the daemons.
pub const gpa = std.heap.c_allocator;

/// Every peer and every daemon listens here, for TCP and uTP.
pub const peer_port = 6881;

pub var world: *World = undefined;

/// What kinds of trouble the run has. All of it stops when `faults` is false.
pub const Trouble = struct {
    /// Extra delay for some segments, as after a lost packet.
    slow_segments: bool = false,
    /// Reads and writes on sockets are cut short more often.
    short_transfers: bool = false,
    /// Datagrams are lost, repeated and reordered.
    lossy_datagrams: bool = false,
    /// Disk operations sometimes take seconds.
    slow_disk: bool = false,
    /// How many of 100 uTP packets are lost. Some are also repeated or late.
    utp_loss: u8 = 0,
};

pub const Counter = enum {
    api_calls,
    api_ok,
    api_rejected,
    torrents_added,
    magnets_added,
    /// Added with skip_checking, over files that are there. Of these: with one
    /// wrong byte, and how often the daemon found it before it sent the piece.
    unchecked_adds,
    damaged_adds,
    damage_found,
    /// Blocks that a daemon sent to a peer that downloads, all of them right.
    blocks_taken,
    completions,
    queue_moves,
    downloads_completed,
    /// Of these: with no fault, restart or change on the way. Only these are
    /// checked for wasted bytes.
    clean_downloads,
    /// Of these: with a download limit all the time.
    limited_downloads,
    pieces_served,
    deletes,
    pauses,
    resumes,
    /// Paused or deleted torrents of which the trackers were asked.
    swarms_left,
    /// The same for running torrents.
    swarms_joined,
    rechecks,
    moves,
    restarts,
    kills,
    torrents_restored,
    unsure_restarts,
    /// Of torrents whose old files were not deleted yet.
    adds_during_deletion,
    announces,
    announces_ignored,
    announces_failed,
    dns_questions,
    dns_fallback,
    varlink_recovered,
    strict_varlink_recovered,
    udp_announces,
    udp_announces_ignored,
    idle_closes,
    peer_disconnects,
    connects_refused,
    connects_unanswered,
    slow_segments,
    datagrams_lost,
    short_transfers,
    slow_disk_ops,
    /// Requests with strange values, and torrent files with strange fields.
    hostile_calls,
    /// Limits of a torrent from strange but valid numbers, and from other text.
    odd_limits_taken,
    odd_limits_refused,
    crafted_torrents,
    /// A name, category or path with special characters came back unchanged.
    texts_kept,
    /// Operations that failed because of a broken or full disk.
    disk_errors,
    full_disks,
    /// Torrents that stopped with an error because of that.
    torrents_stopped,
    /// Of hostile peers.
    liars,
    wrong_blocks,
    unasked_blocks,
    noise,
    wrong_metadata,
    liars_banned,
    bans_kept,
    /// Connections that a hostile peer opened to a daemon.
    dialed_in,
    /// Peers that a daemon told about, and requests to its DHT node.
    gossip,
    dht_queries,
    dht_searches,
    dht_announces,
    /// In runs in which the DHT was silent at first.
    dht_late_searches,
    /// Requests to a peer that only PEX and the DHT know, for public torrents.
    strangers_asked,
    private_downloads,
    v2_downloads,
    /// Of torrents that came without the hashes of their pieces.
    hashless_downloads,
    v2_magnet_downloads,
    wrong_hashes,
    hybrid_downloads,
    hybrid_magnet_downloads,
    files_verified,
    /// Connections of the simulated peers over uTP, and blocks that they sent there.
    utp_connections,
    utp_blocks,
    /// Of these: from a seed that takes no TCP, to a daemon that prefers it.
    utp_blocks_after_tcp,
    /// Pieces of the metadata of a magnet link, asked for over uTP.
    utp_metadata,
    /// Packets with data between two daemons.
    utp_between_daemons,
    utp_lost,
    shutdowns,
    /// Exits with no operation of a tracker request in flight. Only these are
    /// checked for leaks.
    clean_exits,
};

const Event = struct {
    time: u64,
    seq: u64,
    what: What,

    const What = union(enum) {
        /// Try to finish an operation.
        op: u64,
        /// Finish an operation with `OperationCanceled`.
        op_canceled: u64,
        /// The deadline of a connect passed.
        op_deadline: u64,
        arrive: Arrival,
        datagram: Datagram,
        call: Call,
    };
    const Call = struct { ctx: *anyopaque, func: *const fn (*anyopaque) void };

    fn order(_: void, a: Event, b: Event) std.math.Order {
        if (a.time != b.time) return std.math.order(a.time, b.time);
        return std.math.order(a.seq, b.seq);
    }
};

const Arrival = struct { to: *Tcp, data: []u8, offset: u64 = 0, fin: bool = false, rst: bool = false };
const Datagram = struct { from: net.Address, to_ip: [4]u8, to_port: u16, data: []u8 };

const OpRecord = struct {
    id: u64,
    handle: *Handle,
    completion: *ifc.Completion,
    op: ifc.Operation,
    userdata: ?*anyopaque,
    callback: ifc.Callback,
    socket: ?*Tcp = null,
    udp: ?*Udp = null,
    submitted: u64,
    /// `closeSocket` or `cancel` ended it. Nothing else may complete it.
    canceled: bool = false,
    ready: bool = false,
    result: ifc.Result = undefined,
};

/// What `Completion._backend_state` holds for this backend.
const State = struct { id: u64 = 0, in_flight: bool = false };

/// A machine: an address, descriptors and a disk.
pub const Host = struct {
    name: []const u8,
    ip: [4]u8,
    /// A silent host answers nothing, but loses nothing either: what is sent
    /// to it arrives when it speaks again, as TCP would retransmit.
    silent: bool = false,
    /// What happens to new TCP connections to this host, with uTP as usual.
    tcp: enum { open, refused, dropped } = .open,
    /// Set for hosts that run a daemon.
    disk: ?*Disk = null,
    memory: ?*Memory = null,
    tcp_listeners: std.AutoArrayHashMapUnmanaged(u16, *Tcp) = .empty,
    udp_sockets: std.AutoArrayHashMapUnmanaged(u16, *Udp) = .empty,
    first_fd: posix.fd_t,
    fds: std.ArrayList(?Object) = .empty,
    next_port: u16 = 32768,
    /// Bytes sent and time of the last connection that the host opened.
    opened_connections: u64 = 0,
    datagrams_sent: u64 = 0,
    peer_bytes_sent: u64 = 0,

    pub const Object = union(enum) { tcp: *Tcp, udp: *Udp, file: *Disk.OpenFile, dir: *Disk.OpenDir };

    pub fn openFd(self: *Host, object: Object) posix.fd_t {
        for (self.fds.items, 0..) |*slot, i| {
            if (slot.* == null) {
                slot.* = object;
                return self.first_fd + @as(posix.fd_t, @intCast(i));
            }
        }
        self.fds.append(gpa, object) catch @panic("OOM");
        return self.first_fd + @as(posix.fd_t, @intCast(self.fds.items.len - 1));
    }

    pub fn openFdCount(self: *const Host) usize {
        var n: usize = 0;
        for (self.fds.items) |slot| n += @intFromBool(slot != null);
        return n;
    }

    fn freePort(self: *Host) u16 {
        while (true) {
            self.next_port = if (self.next_port >= 60000) 32768 else self.next_port + 1;
            const p = self.next_port;
            if (!self.tcp_listeners.contains(p) and !self.udp_sockets.contains(p)) return p;
        }
    }
};

/// Callbacks for the simulated programs that are not daemons.
pub const Handler = struct {
    ctx: *anyopaque,
    onOpen: *const fn (*anyopaque, *Tcp) void = ignoreOpen,
    /// New bytes are in `tcp.received()`; take them with `tcp.consume`.
    onData: *const fn (*anyopaque, *Tcp) void,
    /// The other side closed, or the connection failed.
    onClose: *const fn (*anyopaque, *Tcp) void,

    fn ignoreOpen(_: *anyopaque, _: *Tcp) void {}
};

pub const Tcp = struct {
    host: *Host,
    port: u16 = 0,
    remote_ip: [4]u8 = .{ 0, 0, 0, 0 },
    remote_port: u16 = 0,
    state: enum { idle, listening, connecting, open, closed } = .idle,
    peer: ?*Tcp = null,
    rx: std.ArrayList(u8) = .empty,
    rx_off: usize = 0,
    rx_fin: bool = false,
    rx_rst: bool = false,
    /// Bytes that the other side has not read yet.
    unread_by_peer: usize = 0,
    /// How many of them fit in the buffers of the kernels.
    window: usize = 256 * 1024,
    last_arrival: u64 = 0,
    /// What arrived while one of the hosts was silent, in order.
    held: std.ArrayList(Arrival) = .empty,
    /// Set if the bytes go over uTP and not over TCP.
    stream: ?*utp.Stream = null,
    sent: u64 = 0,
    arrived: u64 = 0,
    latency: u64 = ms,
    handler: ?Handler = null,
    /// On a listener: connections that were not accepted yet.
    backlog: std.ArrayList(*Tcp) = .empty,
    /// The descriptor and every operation in flight keep a socket open, as in
    /// the kernel.
    refs: u32 = 0,
    tag: u64 = 0,

    pub fn received(self: *const Tcp) []const u8 {
        return self.rx.items[self.rx_off..];
    }

    pub fn consume(self: *Tcp, n: usize) void {
        self.rx_off += n;
        if (self.rx_off == self.rx.items.len) {
            self.rx.clearRetainingCapacity();
            self.rx_off = 0;
        }
        if (self.peer) |p| {
            p.unread_by_peer -|= n;
            world.wake(p);
        }
    }

    pub fn isOpen(self: *const Tcp) bool {
        return self.state == .open and !self.rx_rst;
    }

    /// For programs that are not daemons: send all of it.
    pub fn write(self: *Tcp, bytes: []const u8) void {
        if (!self.isOpen()) return;
        if (self.stream) |s| return s.write(bytes);
        var rest = bytes;
        while (rest.len > 0) {
            const n = if (world.rng().boolean()) rest.len else world.between(1, rest.len);
            world.transmit(self, rest[0..n]);
            rest = rest[n..];
        }
    }

    pub fn close(self: *Tcp) void {
        world.hangUp(self);
    }

    pub fn reset(self: *Tcp) void {
        if (self.state == .open) {
            if (self.stream) |s| s.reset();
            if (self.peer) |p| world.sendSegment(self, p, &.{}, false, true);
        }
        self.state = .closed;
    }
};

pub const UdpHandler = struct {
    ctx: *anyopaque,
    onDatagram: *const fn (*anyopaque, from: net.Address, data: []const u8) void,
};

pub const Udp = struct {
    host: *Host,
    port: u16 = 0,
    v6: bool = false,
    remote: ?net.Address = null,
    queue: std.ArrayList(struct { from: net.Address, data: []u8 }) = .empty,
    handler: ?UdpHandler = null,
    refs: u32 = 0,
};

/// A thread of a simulated daemon. It is a real thread, but only one thread of
/// the process runs at a time: the scheduler hands over control, and gets it
/// back when the task waits. So a run is the same every time, and a task may
/// wait anywhere without holding up the rest of the world.
pub const Task = struct {
    name: []const u8,
    host: *Host,
    func: *const fn (*anyopaque) void,
    ctx: *anyopaque,
    wake: Semaphore = undefined,
    state: enum { waiting, running, finished, dropped } = .waiting,
    /// Runs again when this ring has completions, or at `until`.
    handle: ?*Handle = null,
    until: u64 = 0,
    /// Address of the condition variable that it waits for, and whether
    /// someone signalled it.
    condition: usize = 0,
    signalled: bool = false,
    turn_started: u64 = 0,
    turn_limit: u64 = std.math.maxInt(u64),
    turn_ticks: u64 = 0,
    turn_name: []const u8 = "",
    /// It exceeded its limit. It reports that itself, to show its stack.
    late: bool = false,

    fn ready(self: *const Task) bool {
        if (self.state != .waiting) return false;
        if (self.late or world.now >= self.until) return true;
        return if (self.handle) |h| h.ready.items.len > 0 or h.woken else false;
    }

    fn main(self: *Task) void {
        self.wake.wait();
        self.func(self.ctx);
        self.state = .finished;
        world.scheduler.post();
    }

    /// The thread has `limit` from now to come back here.
    pub fn beginTurn(self: *Task, name: []const u8, limit: u64) void {
        self.turn_started = world.now;
        self.turn_limit = limit;
        self.turn_ticks = 0;
        self.turn_name = name;
    }
};

const Semaphore = struct {
    raw: [32]u8 align(16),

    extern "c" fn sem_init(*Semaphore, c_int, c_uint) c_int;
    extern "c" fn sem_post(*Semaphore) c_int;
    extern "c" fn sem_wait(*Semaphore) c_int;

    fn post(self: *Semaphore) void {
        _ = sem_post(self);
    }

    fn wait(self: *Semaphore) void {
        while (sem_wait(self) != 0) {}
    }
};

pub const World = struct {
    seed: u64,
    dns_mode: varuna.io.dns.Mode = .c_ares,
    unix_listener: ?struct { address: net.Address, handler: Handler } = null,
    prng: std.Random.DefaultPrng,
    dns_prng: std.Random.DefaultPrng,
    now: u64 = epoch_ns,
    seq: u64 = 0,
    events: std.PriorityQueue(Event, void, Event.order),
    hosts: std.ArrayList(*Host) = .empty,
    ops: std.AutoArrayHashMapUnmanaged(u64, *OpRecord) = .empty,
    /// Address of each completion in flight, to its operation.
    completions: std.AutoArrayHashMapUnmanaged(usize, u64) = .empty,
    trouble: Trouble = .{},
    faults: bool = true,
    /// The thread that runs at the moment; null in the scheduler.
    task: ?*Task = null,
    tasks: std.ArrayList(*Task) = .empty,
    scheduler: Semaphore = undefined,
    counters: std.EnumArray(Counter, u64) = .initFill(0),
    /// Grows with everything that happens. Equal for equal runs.
    history: std.hash.Wyhash = .init(0),
    history_events: u64 = 0,
    recent: [160][]u8 = @splat(&.{}),
    recent_next: usize = 0,
    verbose: bool = false,
    /// Print what goes into `history`.
    show_events: bool = false,
    known: Known = .{},
    onFail: ?*const fn () void = null,

    pub fn init(seed: u64) *World {
        const w = gpa.create(World) catch @panic("OOM");
        w.* = .{ .seed = seed, .prng = .init(seed), .dns_prng = .init(seed ^ 0xd05), .events = .empty };
        _ = Semaphore.sem_init(&w.scheduler, 0, 0);
        world = w;
        return w;
    }

    pub fn rng(self: *World) std.Random {
        return self.prng.random();
    }

    /// A value from `low` to `high`, both included.
    pub fn between(self: *World, low: u64, high: u64) u64 {
        return self.rng().intRangeAtMost(u64, low, high);
    }

    pub fn chance(self: *World, percent: u8) bool {
        return self.rng().uintLessThan(u8, 100) < percent;
    }

    pub fn count(self: *World, counter: Counter) void {
        self.counters.getPtr(counter).* += 1;
    }

    fn note(self: *World, kind: u8, a: u64, b: u64) void {
        self.history_events += 1;
        var buf: [25]u8 = undefined;
        buf[0] = kind;
        std.mem.writeInt(u64, buf[1..9], self.now, .little);
        std.mem.writeInt(u64, buf[9..17], a, .little);
        std.mem.writeInt(u64, buf[17..25], b, .little);
        self.history.update(&buf);
        if (self.show_events) printReport("{d} {c} {d} {x}\n", .{ self.now - epoch_ns, kind, a, b });
    }

    /// Record a line that a failure report shows.
    pub fn log(self: *World, comptime fmt: []const u8, args: anytype) void {
        const t = self.now - epoch_ns;
        const line = std.fmt.allocPrint(gpa, "[{d:>5}.{d:0>3}] " ++ fmt, .{ t / sec, (t % sec) / ms } ++ args) catch return;
        if (self.verbose) printReport("{s}\n", .{line});
        gpa.free(self.recent[self.recent_next]);
        self.recent[self.recent_next] = line;
        self.recent_next = (self.recent_next + 1) % self.recent.len;
    }

    /// Report a broken promise and end the process. `signature` names the
    /// kind of failure; shrinking keeps it the same.
    pub fn fail(self: *World, signature: []const u8, comptime fmt: []const u8, args: anytype) noreturn {
        printReport("\n", .{});
        if (!self.verbose) for (0..self.recent.len) |i| {
            const line = self.recent[(self.recent_next + i) % self.recent.len];
            if (line.len > 0) printReport("{s}\n", .{line});
        };
        if (self.onFail) |f| f();
        printReport("HISTORY {x:0>16}\n", .{self.history.final()});
        printReport("FAIL: {s}\n  " ++ fmt ++ "\n  at {d} s of virtual time\n", .{signature} ++ args ++ .{(self.now - epoch_ns) / sec});
        std.process.exit(70);
    }

    // ── Events ──────────────────────────────────────────────

    fn push(self: *World, time: u64, what: Event.What) void {
        self.seq += 1;
        self.events.push(gpa, .{ .time = @max(time, self.now), .seq = self.seq, .what = what }) catch @panic("OOM");
    }

    /// Call `func(ctx)` after `delay` nanoseconds.
    pub fn after(self: *World, delay: u64, ctx: anytype, comptime func: fn (@TypeOf(ctx)) void) void {
        const P = @TypeOf(ctx);
        self.push(self.now + delay, .{ .call = .{ .ctx = @ptrCast(ctx), .func = struct {
            fn call(p: *anyopaque) void {
                func(@as(P, @ptrCast(@alignCast(p))));
            }
        }.call } });
    }

    pub fn nextEventTime(self: *World) ?u64 {
        return if (self.events.peek()) |e| e.time else null;
    }

    /// Let the next event happen. The clock moves to its time.
    fn advance(self: *World) void {
        const event = self.events.pop().?;
        self.now = @max(self.now, event.time);
        self.happen(event);
        for (self.tasks.items) |t| {
            if (t.state == .waiting and self.now -| t.turn_started > t.turn_limit) t.late = true;
        }
    }

    /// Run one thread, or if all of them wait, the next event before `limit`.
    /// Returns the task that ran.
    pub fn step(self: *World, limit: u64) ?*Task {
        var ready: [64]*Task = undefined;
        var n: usize = 0;
        for (self.tasks.items) |t| if (n < ready.len and t.ready()) {
            ready[n] = t;
            n += 1;
        };
        if (n > 0) {
            const t = ready[if (n == 1) 0 else self.rng().uintLessThan(usize, n)];
            t.state = .running;
            t.handle = null;
            self.task = t;
            t.wake.post();
            self.scheduler.wait();
            self.task = null;
            if (t.state == .finished) self.forget(t);
            return t;
        }
        var time = self.nextEventTime() orelse limit;
        for (self.tasks.items) |t| if (t.state == .waiting) {
            time = @min(time, t.until);
        };
        if (time >= limit) self.now = limit else if (self.nextEventTime() == time) self.advance() else self.now = @max(self.now, time);
        return null;
    }

    fn forget(self: *World, t: *Task) void {
        for (self.tasks.items, 0..) |x, i| if (x == t) {
            _ = self.tasks.orderedRemove(i);
            return;
        };
    }

    pub fn spawn(self: *World, host: *Host, name: []const u8, ctx: *anyopaque, func: *const fn (*anyopaque) void, delay: u64) *Task {
        const t = gpa.create(Task) catch @panic("OOM");
        t.* = .{ .name = name, .host = host, .func = func, .ctx = ctx, .until = self.now + delay, .turn_name = name, .turn_started = self.now + delay };
        _ = Semaphore.sem_init(&t.wake, 0, 0);
        const thread = std.Thread.spawn(.{ .stack_size = 16 << 20 }, Task.main, .{t}) catch @panic("cannot start a thread");
        thread.detach();
        self.tasks.append(gpa, t) catch @panic("OOM");
        return t;
    }

    /// The running thread waits for completions on `handle`, or until a time.
    fn block(self: *World, handle: ?*Handle, until: u64) void {
        const t = self.task orelse @panic("the scheduler cannot wait");
        t.handle = handle;
        t.until = until;
        t.state = .waiting;
        self.scheduler.post();
        t.wake.wait();
        if (t.late) {
            std.debug.dumpCurrentStackTrace(.{});
            self.fail("thread-blocked", "{s}: {s} did not end within {d} s", .{ t.host.name, t.turn_name, t.turn_limit / sec });
        }
    }

    /// Returns whether a signal came before `until`.
    pub fn waitForSignal(self: *World, condition: usize, until: u64) bool {
        const t = self.task.?;
        t.condition = condition;
        t.signalled = false;
        self.block(null, until);
        t.condition = 0;
        return t.signalled;
    }

    /// Wake at most `max` threads that wait for the condition. A thread needs
    /// some time to wake up, and longer on a busy machine.
    pub fn signal(self: *World, condition: usize, max: usize) void {
        var left = max;
        for (self.tasks.items) |t| {
            if (left == 0) return;
            if (t.state != .waiting or t.condition != condition or t.signalled) continue;
            t.signalled = true;
            const delay = if (self.trouble.slow_disk and self.chance(10)) self.between(0, 2 * sec) else self.between(0, 20 * ms);
            t.until = @min(t.until, self.now + delay);
            left -= 1;
        }
    }

    pub fn pass(self: *World, duration: u64) void {
        self.block(null, self.now + duration);
    }

    fn happen(self: *World, event: Event) void {
        switch (event.what) {
            .op => |id| if (self.ops.get(id)) |rec| {
                if (!rec.ready and !rec.canceled) self.attempt(rec);
            },
            .op_canceled => |id| if (self.ops.get(id)) |rec| {
                if (!rec.ready) self.finish(rec, errorResult(rec.op, error.OperationCanceled));
            },
            .op_deadline => |id| if (self.ops.get(id)) |rec| {
                if (!rec.ready and !rec.canceled) {
                    rec.socket.?.state = .closed;
                    self.finish(rec, .{ .connect = error.ConnectionTimedOut });
                }
            },
            .arrive => |a| self.arrive(a),
            .datagram => |d| self.arriveDatagram(d),
            .call => |c| c.func(c.ctx),
        }
    }

    // ── Hosts ───────────────────────────────────────────────

    pub fn addHost(self: *World, name: []const u8, ip: [4]u8) *Host {
        const h = gpa.create(Host) catch @panic("OOM");
        h.* = .{ .name = name, .ip = ip, .first_fd = @intCast(1_000_000 * (self.hosts.items.len + 1)) };
        self.hosts.append(gpa, h) catch @panic("OOM");
        return h;
    }

    fn hostAt(self: *World, ip: [4]u8) ?*Host {
        for (self.hosts.items) |h| if (std.mem.eql(u8, &h.ip, &ip)) return h;
        return null;
    }

    const Found = struct { host: *Host, index: usize, object: Host.Object };

    pub fn find(self: *World, fd: posix.fd_t) ?Found {
        if (fd < 1_000_000) return null;
        const h = @as(usize, @intCast(@divTrunc(fd, 1_000_000))) - 1;
        if (h >= self.hosts.items.len) return null;
        const host = self.hosts.items[h];
        const index: usize = @intCast(@mod(fd, 1_000_000));
        if (index >= host.fds.items.len) return null;
        return .{ .host = host, .index = index, .object = host.fds.items[index] orelse return null };
    }

    /// `close(2)`: the number becomes free, but operations keep the object.
    pub fn closeFd(self: *World, fd: posix.fd_t) bool {
        if (fd < 1_000_000) return false;
        const f = self.find(fd) orelse
            self.fail("closed-twice", "descriptor {d} is closed, but it is not open", .{fd});
        f.host.fds.items[f.index] = null;
        switch (f.object) {
            .tcp => |t| self.release(t),
            .udp => |u| self.releaseUdp(u),
            .file => |file| file.close(),
            .dir => |dir| dir.close(),
        }
        return true;
    }

    fn release(self: *World, t: *Tcp) void {
        t.refs -= 1;
        if (t.refs == 0) self.hangUp(t);
    }

    fn releaseUdp(_: *World, u: *Udp) void {
        u.refs -= 1;
        if (u.refs == 0) {
            if (u.host.udp_sockets.get(u.port) == u) _ = u.host.udp_sockets.swapRemove(u.port);
            for (u.queue.items) |d| gpa.free(d.data);
            u.queue.clearRetainingCapacity();
        }
    }

    fn hangUp(self: *World, t: *Tcp) void {
        switch (t.state) {
            .listening => {
                if (t.host.tcp_listeners.get(t.port) == t) _ = t.host.tcp_listeners.swapRemove(t.port);
                for (t.backlog.items) |b| b.reset();
                t.backlog.clearRetainingCapacity();
            },
            .open => if (t.peer) |p| {
                // Closing with unread data resets the connection.
                const rst = t.received().len > 0;
                self.sendSegment(t, p, &.{}, !rst, rst);
            },
            else => {},
        }
        const stream = if (t.state == .open) t.stream else null;
        t.state = .closed;
        if (stream) |s| s.finish();
        t.rx.clearAndFree(gpa);
        t.rx_off = 0;
    }

    /// The machine loses power, or its daemon is killed. No callbacks run.
    pub fn dropHost(self: *World, host: *Host) void {
        var k: usize = 0;
        while (k < self.tasks.items.len) {
            const t = self.tasks.items[k];
            if (t.host == host) {
                // Its real thread waits for ever.
                t.state = .dropped;
                _ = self.tasks.orderedRemove(k);
            } else k += 1;
        }
        var i: usize = 0;
        while (i < self.ops.count()) {
            const rec = self.ops.values()[i];
            if (rec.handle.host == host) {
                _ = self.completions.swapRemove(@intFromPtr(rec.completion));
                _ = self.ops.swapRemove(rec.id);
            } else i += 1;
        }
        self.closeAll(host);
    }

    /// The kernel does this when a process ends.
    pub fn closeAll(self: *World, host: *Host) void {
        for (host.fds.items) |*slot| {
            if (slot.*) |object| switch (object) {
                .tcp => |t| if (t.state == .listening) self.hangUp(t) else t.reset(),
                .udp => |u| {
                    u.refs = 1;
                    self.releaseUdp(u);
                },
                .file => |f| f.close(),
                .dir => |d| d.close(),
            };
            slot.* = null;
        }
    }

    // ── TCP ─────────────────────────────────────────────────

    pub fn listen(_: *World, host: *Host, port: u16, handler: Handler) *Tcp {
        const t = gpa.create(Tcp) catch @panic("OOM");
        t.* = .{ .host = host, .port = port, .state = .listening, .handler = handler };
        host.tcp_listeners.put(gpa, port, t) catch @panic("OOM");
        return t;
    }

    /// Open a connection for a program that is not a daemon. `onClose` runs if
    /// it fails.
    pub fn dial(self: *World, host: *Host, ip: [4]u8, port: u16, handler: Handler) *Tcp {
        const t = gpa.create(Tcp) catch @panic("OOM");
        t.* = .{ .host = host, .port = host.freePort(), .remote_ip = ip, .remote_port = port, .state = .connecting, .handler = handler };
        self.after(self.randomLatency(), t, dialArrives);
        return t;
    }

    fn dialArrives(t: *Tcp) void {
        const self = world;
        if (t.state != .connecting) return;
        switch (self.knock(t)) {
            .open => t.handler.?.onOpen(t.handler.?.ctx, t),
            .silent => self.after(sec, t, dialArrives),
            .refused => {
                t.state = .closed;
                t.handler.?.onClose(t.handler.?.ctx, t);
            },
        }
    }

    fn randomLatency(self: *World) u64 {
        return switch (self.between(0, 3)) {
            0 => self.between(20 * us, 200 * us),
            1, 2 => self.between(ms, 20 * ms),
            else => self.between(20 * ms, 150 * ms),
        };
    }

    /// A SYN of `t` arrives at its destination.
    fn knock(self: *World, t: *Tcp) enum { open, refused, silent } {
        const host = if (t.remote_ip[0] == 127) t.host else self.hostAt(t.remote_ip) orelse {
            self.count(.connects_unanswered);
            return .silent;
        };
        if (host.silent or t.host.silent) {
            self.count(.connects_unanswered);
            return .silent;
        }
        if (host.tcp == .dropped) {
            self.count(.connects_unanswered);
            return .silent;
        }
        const listener = (if (host.tcp == .open) host.tcp_listeners.get(t.remote_port) else null) orelse {
            self.count(.connects_refused);
            return .refused;
        };
        const other = gpa.create(Tcp) catch @panic("OOM");
        const latency = self.randomLatency();
        other.* = .{
            .host = host,
            .port = listener.port,
            .remote_ip = t.host.ip,
            .remote_port = t.port,
            .state = .open,
            .peer = t,
            .latency = latency,
        };
        t.latency = latency;
        const window = @as(usize, 8 * 1024) << self.rng().uintLessThan(u5, 6);
        t.window = window;
        other.window = window;
        t.peer = other;
        t.state = .open;
        t.host.opened_connections += 1;
        self.note('c', t.port, t.remote_port);
        if (listener.handler) |h| {
            other.handler = h;
            h.onOpen(h.ctx, other);
        } else {
            listener.backlog.append(gpa, other) catch @panic("OOM");
            self.wake(listener);
        }
        return .open;
    }

    fn sendSegment(self: *World, from: *Tcp, to: *Tcp, bytes: []const u8, fin: bool, rst: bool) void {
        var delay = from.latency + self.between(0, from.latency / 4);
        if (self.faults and self.trouble.slow_segments and self.chance(3)) {
            self.count(.slow_segments);
            delay += self.between(200 * ms, 3 * sec);
        }
        from.last_arrival = @max(self.now + delay, from.last_arrival + 1);
        self.push(from.last_arrival, .{ .arrive = .{
            .to = to,
            .data = gpa.dupe(u8, bytes) catch @panic("OOM"),
            .offset = from.sent,
            .fin = fin,
            .rst = rst,
        } });
        from.sent += bytes.len;
    }

    fn transmit(self: *World, from: *Tcp, bytes: []const u8) void {
        from.unread_by_peer += bytes.len;
        self.sendSegment(from, from.peer.?, bytes, false, false);
    }

    fn arrive(self: *World, a: Arrival) void {
        const to = a.to;
        // What comes after the silence must not pass what still waits.
        if (to.held.items.len == 0 and !isSilent(to)) return self.deliver(a);
        to.held.append(gpa, a) catch @panic("OOM");
        if (to.held.items.len == 1) self.after(sec, to, deliverHeld);
    }

    fn deliverHeld(to: *Tcp) void {
        if (isSilent(to)) return world.after(sec, to, deliverHeld);
        for (to.held.items) |a| world.deliver(a);
        to.held.clearRetainingCapacity();
    }

    fn isSilent(t: *const Tcp) bool {
        return t.host.silent or (t.peer != null and t.peer.?.host.silent);
    }

    fn deliver(self: *World, a: Arrival) void {
        const to = a.to;
        defer gpa.free(a.data);
        if (a.data.len > 0) {
            if (a.offset != to.arrived) self.fail("simulator-mixed-bytes", "{s}: byte {d} arrives, not {d}", .{ to.host.name, a.offset, to.arrived });
            to.arrived += a.data.len;
        }
        self.note('a', a.data.len, std.hash.Wyhash.hash(@intFromBool(a.fin), a.data));
        if (to.state != .open) {
            if (a.data.len > 0 and to.state == .closed) {
                if (to.peer) |p| if (p.state == .open and !p.rx_rst)
                    self.push(self.now + to.latency, .{ .arrive = .{ .to = p, .data = &.{}, .rst = true } });
            }
            return;
        }
        if (a.rst) {
            to.rx_rst = true;
            to.rx.clearRetainingCapacity();
            to.rx_off = 0;
        }
        if (a.fin) to.rx_fin = true;
        to.rx.appendSlice(gpa, a.data) catch @panic("OOM");
        if (to.handler) |h| {
            if (a.data.len > 0) h.onData(h.ctx, to);
            if (a.rst or a.fin) {
                h.onClose(h.ctx, to);
                if (to.state == .open) self.hangUp(to);
            }
        } else self.wake(to);
    }

    /// Something changed on `t`: try the operations that wait on it.
    fn wake(self: *World, t: *Tcp) void {
        for (self.ops.values()) |rec| {
            if (rec.socket == t and !rec.ready and !rec.canceled) switch (rec.op) {
                .recv, .recvmsg, .send, .sendmsg, .accept, .poll => self.push(self.now + self.between(us, 50 * us), .{ .op = rec.id }),
                else => {},
            };
        }
    }

    // ── UDP ─────────────────────────────────────────────────

    pub fn bindUdp(_: *World, host: *Host, port: u16, handler: UdpHandler) *Udp {
        const u = gpa.create(Udp) catch @panic("OOM");
        u.* = .{ .host = host, .port = port, .handler = handler, .refs = 1 };
        host.udp_sockets.put(gpa, port, u) catch @panic("OOM");
        return u;
    }

    pub fn sendDatagram(self: *World, host: *Host, from_port: u16, to: net.Address, data: []const u8) void {
        host.datagrams_sent += 1;
        const ip = ip4Of(to) orelse return;
        if (host.silent) return;
        const is_utp = from_port == peer_port and to.getPort() == peer_port and data.len > 0 and data[0] != 'd';
        if (is_utp) return self.sendUtp(host, ip, data);
        var copies: u8 = 1;
        if (self.faults and self.trouble.lossy_datagrams) {
            if (self.chance(15)) {
                self.count(.datagrams_lost);
                copies = 0;
            } else if (self.chance(5)) copies = 2;
        }
        for (0..copies) |_| self.push(self.now + self.randomLatency(), .{ .datagram = .{
            .from = net.Address.initIp4(host.ip, from_port),
            .to_ip = ip,
            .to_port = to.getPort(),
            .data = gpa.dupe(u8, data) catch @panic("OOM"),
        } });
    }

    /// Packets of one connection take the same way, so most keep their order.
    fn sendUtp(self: *World, host: *Host, ip: [4]u8, data: []const u8) void {
        const a = std.mem.readInt(u32, &host.ip, .big);
        const b = std.mem.readInt(u32, &ip, .big);
        var way: std.Random.DefaultPrng = .init(self.seed ^ (@as(u64, @min(a, b)) << 32 | @max(a, b)));
        var delay = way.random().intRangeAtMost(u64, 100 * us, if (way.random().boolean()) 20 * ms else 150 * ms);
        if (data[0] >> 4 == 0 and host.memory != null) {
            const other = self.hostAt(ip);
            if (other != null and other.?.memory != null) self.count(.utp_between_daemons);
        }
        var copies: u8 = 1;
        if (self.faults and self.trouble.utp_loss > 0) {
            if (self.chance(self.trouble.utp_loss)) {
                self.count(.utp_lost);
                copies = 0;
            } else if (self.chance(2)) copies = 2;
            if (self.chance(3)) delay *= self.between(1, 4);
        }
        for (0..copies) |_| self.push(self.now + delay, .{ .datagram = .{
            .from = .initIp4(host.ip, peer_port),
            .to_ip = ip,
            .to_port = peer_port,
            .data = gpa.dupe(u8, data) catch @panic("OOM"),
        } });
    }

    fn arriveDatagram(self: *World, d: Datagram) void {
        const host = self.hostAt(d.to_ip);
        const udp = if (host) |h| (if (h.silent) null else h.udp_sockets.get(d.to_port)) else null;
        const u = udp orelse return gpa.free(d.data);
        self.note('d', d.data.len, std.hash.Wyhash.hash(d.to_port, d.data));
        if (u.handler) |h| {
            h.onDatagram(h.ctx, d.from, d.data);
            return gpa.free(d.data);
        }
        if (u.queue.items.len >= 256) return gpa.free(d.data);
        u.queue.append(gpa, .{ .from = d.from, .data = d.data }) catch @panic("OOM");
        for (self.ops.values()) |rec| {
            if (rec.udp == u and !rec.ready and !rec.canceled) self.push(self.now + self.between(us, 50 * us), .{ .op = rec.id });
        }
    }

    // ── Operations ──────────────────────────────────────────

    fn submit(self: *World, handle: *Handle, op: ifc.Operation, c: *ifc.Completion, ud: ?*anyopaque, cb: ifc.Callback) !*OpRecord {
        const state = c.backendStateAs(State);
        if (self.completions.get(@intFromPtr(c))) |id| {
            if (state.in_flight and state.id == id) return error.AlreadyInFlight;
            self.fail("completion-reused", "{s}: the completion of a {s} in flight was reset and used again for a {s}", .{
                handle.host.name, @tagName(self.ops.get(id).?.op), @tagName(op),
            });
        }
        self.seq += 1;
        const rec = gpa.create(OpRecord) catch @panic("OOM");
        rec.* = .{ .id = self.seq, .handle = handle, .completion = c, .op = op, .userdata = ud, .callback = cb, .submitted = self.now };
        c.arm(op, ud, cb);
        state.* = .{ .id = rec.id, .in_flight = true };
        self.ops.put(gpa, rec.id, rec) catch @panic("OOM");
        self.completions.put(gpa, @intFromPtr(c), rec.id) catch @panic("OOM");

        // Bind the operation to the object now, as the kernel does.
        const fd: posix.fd_t = switch (op) {
            inline .recv, .send, .recvmsg, .sendmsg, .connect, .accept, .bind, .listen, .setsockopt, .poll => |o| o.fd,
            else => -1,
        };
        if (self.find(fd)) |f| switch (f.object) {
            .tcp => |t| {
                rec.socket = t;
                t.refs += 1;
            },
            .udp => |u| {
                rec.udp = u;
                u.refs += 1;
            },
            else => {},
        };
        var delay: u64 = switch (op) {
            .timeout => |t| t.ns + self.between(0, 100 * us),
            .read, .write, .copy_file_chunk => self.between(20 * us, 3 * ms),
            .fsync => self.between(500 * us, 30 * ms),
            .fallocate, .truncate, .openat, .mkdirat, .renameat, .unlinkat, .statx, .getdents => self.between(5 * us, ms),
            .connect => self.randomLatency(),
            else => self.between(us, 40 * us),
        };
        switch (op) {
            .read, .write, .fsync, .copy_file_chunk => if (self.faults and self.trouble.slow_disk and self.chance(2)) {
                self.count(.slow_disk_ops);
                delay = self.between(200 * ms, 4 * sec);
            },
            .connect => |o| {
                const limit = o.deadline_ns orelse 127 * sec;
                self.push(self.now + limit, .{ .op_deadline = rec.id });
            },
            else => {},
        }
        self.push(self.now + delay, .{ .op = rec.id });
        return rec;
    }

    fn cancelOp(self: *World, rec: *OpRecord) void {
        if (rec.ready or rec.canceled) return;
        rec.canceled = true;
        if (rec.op == .connect) if (rec.socket) |t| {
            t.state = .closed;
        };
        // The kernel may take its time.
        const delay = if (self.chance(20)) self.between(ms, 50 * ms) else self.between(us, 100 * us);
        self.push(self.now + delay, .{ .op_canceled = rec.id });
    }

    fn finish(self: *World, rec: *OpRecord, result: ifc.Result) void {
        self.checkCompletion(rec);
        rec.ready = true;
        rec.result = result;
        rec.handle.ready.append(gpa, rec) catch @panic("OOM");
    }

    fn checkCompletion(self: *World, rec: *OpRecord) void {
        const state = rec.completion.backendStateAs(State);
        if (state.id != rec.id or !state.in_flight) {
            self.fail("completion-overwritten", "{s}: the completion of a {s} was overwritten while the operation was in flight", .{
                rec.handle.host.name, @tagName(rec.op),
            });
        }
    }

    /// An operation of `host` that refers to memory in this range.
    pub fn borrower(self: *World, host: *Host, start: usize, len: usize) ?*const OpRecord {
        for (self.ops.values()) |rec| {
            if (rec.handle.host != host) continue;
            var it: Borrowed = .{ .rec = rec };
            while (it.next()) |range| {
                if (range[0] < start + len and start < range[0] + range[1]) return rec;
            }
        }
        return null;
    }

    /// Forget an operation without a callback.
    fn drop(self: *World, rec: *OpRecord) void {
        _ = self.completions.swapRemove(@intFromPtr(rec.completion));
        _ = self.ops.swapRemove(rec.id);
        for (rec.handle.ready.items, 0..) |r, i| if (r == rec) {
            _ = rec.handle.ready.orderedRemove(i);
            break;
        };
        if (rec.socket) |t| self.release(t);
        if (rec.udp) |u| self.releaseUdp(u);
    }

    /// All bytes of a send, in one piece. Caller frees.
    fn sendData(rec: *const OpRecord) []u8 {
        var bytes: std.ArrayList(u8) = .empty;
        switch (rec.op) {
            .send => |o| bytes.appendSlice(gpa, o.buf) catch @panic("OOM"),
            .sendmsg => |o| for (0..@intCast(o.msg.iovlen)) |i| bytes.appendSlice(gpa, o.msg.iov[i].base[0..o.msg.iov[i].len]) catch @panic("OOM"),
            else => unreachable,
        }
        return bytes.toOwnedSlice(gpa) catch @panic("OOM");
    }

    const Borrowed = struct {
        rec: *const OpRecord,
        i: usize = 0,

        fn next(self: *Borrowed) ?[2]usize {
            defer self.i += 1;
            if (self.i == 0) return .{ @intFromPtr(self.rec.completion), @sizeOf(ifc.Completion) };
            // The result is known already: the kernel is done with the rest.
            if (self.rec.ready) return null;
            const k = self.i - 1;
            switch (self.rec.op) {
                .recv => |o| if (k == 0) return .{ @intFromPtr(o.buf.ptr), o.buf.len },
                .read => |o| if (k == 0) return .{ @intFromPtr(o.buf.ptr), o.buf.len },
                .send => |o| if (k == 0) return .{ @intFromPtr(o.buf.ptr), o.buf.len },
                .write => |o| if (k == 0) return .{ @intFromPtr(o.buf.ptr), o.buf.len },
                .getdents => |o| if (k == 0) return .{ @intFromPtr(o.buf.ptr), o.buf.len },
                .setsockopt => |o| if (k == 0) return .{ @intFromPtr(o.optval.ptr), o.optval.len },
                .openat => |o| if (k == 0) return .{ @intFromPtr(o.path.ptr), o.path.len + 1 },
                .mkdirat => |o| if (k == 0) return .{ @intFromPtr(o.path.ptr), o.path.len + 1 },
                .unlinkat => |o| if (k == 0) return .{ @intFromPtr(o.path.ptr), o.path.len + 1 },
                .renameat => |o| {
                    if (k == 0) return .{ @intFromPtr(o.old_path.ptr), o.old_path.len + 1 };
                    if (k == 1) return .{ @intFromPtr(o.new_path.ptr), o.new_path.len + 1 };
                },
                .statx => |o| {
                    if (k == 0) return .{ @intFromPtr(o.path.ptr), o.path.len + 1 };
                    if (k == 1) return .{ @intFromPtr(o.buf), @sizeOf(linux.Statx) };
                },
                .accept => |o| if (k == 0) if (o.addr) |a| return .{ @intFromPtr(a), @sizeOf(ifc.AcceptAddressBuffer) },
                .open_copy_file_session => |o| if (k == 0) return .{ @intFromPtr(o.session), @sizeOf(ifc.CopyFileSession) },
                .copy_file_chunk => |o| if (k == 0) return .{ @intFromPtr(o.session), @sizeOf(ifc.CopyFileSession) },
                .close_copy_file_session => |o| if (k == 0) return .{ @intFromPtr(o.session), @sizeOf(ifc.CopyFileSession) },
                .recvmsg => |o| return message(o.msg, k),
                .sendmsg => |o| return message(o.msg, k),
                else => {},
            }
            return null;
        }

        fn message(msg: anytype, k: usize) ?[2]usize {
            if (k == 0) return .{ @intFromPtr(msg), @sizeOf(posix.msghdr) };
            if (k == 1) return .{ @intFromPtr(msg.iov), @as(usize, @intCast(msg.iovlen)) * @sizeOf(posix.iovec) };
            if (k == 2) return .{ if (msg.name) |n| @intFromPtr(n) else 0, msg.namelen };
            const i = k - 3;
            if (i >= @as(usize, @intCast(msg.iovlen))) return null;
            return .{ @intFromPtr(msg.iov[i].base), msg.iov[i].len };
        }
    };

    fn shorten(self: *World, n: usize) usize {
        if (n <= 1) return n;
        const percent: u8 = if (self.faults and self.trouble.short_transfers) 40 else 5;
        if (!self.chance(percent)) return n;
        self.count(.short_transfers);
        return @intCast(self.between(1, n));
    }

    fn isStreamSend(rec: *const OpRecord, t: *const Tcp) bool {
        return rec.socket == t and !rec.ready and !rec.canceled and (rec.op == .send or rec.op == .sendmsg);
    }

    /// Do the work of an operation if it can be done now.
    fn attempt(self: *World, rec: *OpRecord) void {
        self.checkCompletion(rec);
        // Sends on one connection start in the order of submission. One that
        // had to be cut short does not hold back the next, as on Linux.
        if (rec.socket) |t| if (isStreamSend(rec, t)) {
            var first = rec;
            for (self.ops.values()) |other| if (other.id < first.id and isStreamSend(other, t)) {
                first = other;
            };
            if (first != rec) {
                self.attempt(first);
                if (!first.ready) return;
                return self.attempt(rec);
            }
        };
        const host = rec.handle.host;
        const disk = host.disk.?;
        switch (rec.op) {
            .none => unreachable,
            .timeout => self.finish(rec, .{ .timeout = {} }),
            .socket => |o| {
                const object: Host.Object = if (o.sock_type & 0xf == posix.SOCK.DGRAM) blk: {
                    const u = gpa.create(Udp) catch @panic("OOM");
                    u.* = .{ .host = host, .v6 = o.domain == posix.AF.INET6, .refs = 1 };
                    break :blk .{ .udp = u };
                } else blk: {
                    const t = gpa.create(Tcp) catch @panic("OOM");
                    t.* = .{ .host = host, .refs = 1 };
                    break :blk .{ .tcp = t };
                };
                self.finish(rec, .{ .socket = host.openFd(object) });
            },
            .bind => |o| {
                var port = o.addr.getPort();
                if (port == 0) port = host.freePort();
                if (rec.udp) |u| {
                    if (host.udp_sockets.contains(port)) return self.finish(rec, .{ .bind = error.AddressInUse });
                    u.port = port;
                    host.udp_sockets.put(gpa, port, u) catch @panic("OOM");
                } else if (rec.socket) |t| {
                    if (host.tcp_listeners.contains(port)) return self.finish(rec, .{ .bind = error.AddressInUse });
                    t.port = port;
                } else return self.finish(rec, .{ .bind = error.BadFileDescriptor });
                self.finish(rec, .{ .bind = {} });
            },
            .listen => {
                const t = rec.socket orelse return self.finish(rec, .{ .listen = error.BadFileDescriptor });
                t.state = .listening;
                host.tcp_listeners.put(gpa, t.port, t) catch @panic("OOM");
                self.finish(rec, .{ .listen = {} });
            },
            .setsockopt => self.finish(rec, .{ .setsockopt = {} }),
            .connect => |o| {
                // A local service shares the stream machinery, including
                // short IO and close, without a TCP port or a network route.
                if (o.addr.any.family == posix.AF.UNIX) {
                    const t = rec.socket orelse return self.finish(rec, .{ .connect = error.BadFileDescriptor });
                    const listener = self.unix_listener orelse return self.finish(rec, .{ .connect = error.ConnectionRefused });
                    if (!listener.address.eql(o.addr)) return self.finish(rec, .{ .connect = error.FileNotFound });
                    const other = gpa.create(Tcp) catch @panic("OOM");
                    other.* = .{ .host = host, .state = .open, .peer = t, .handler = listener.handler };
                    t.peer = other;
                    t.state = .open;
                    listener.handler.onOpen(listener.handler.ctx, other);
                    return self.finish(rec, .{ .connect = {} });
                }
                // Both UDP and TCP in the c-ares adapter connect first.
                // Check before the world can drop the packet.
                if (self.dns_mode == .varlink and o.addr.getPort() == 53)
                    self.fail("dns-leaked", "{s} tried {f} in Varlink-only mode", .{ host.name, o.addr });
                if (rec.udp) |u| {
                    u.remote = o.addr;
                    self.bindIfNeeded(u);
                    return self.finish(rec, .{ .connect = {} });
                }
                const t = rec.socket orelse return self.finish(rec, .{ .connect = error.BadFileDescriptor });
                if (t.port == 0) t.port = host.freePort();
                t.remote_ip = ip4Of(o.addr) orelse return self.finish(rec, .{ .connect = error.NetworkUnreachable });
                t.remote_port = o.addr.getPort();
                t.state = .connecting;
                switch (self.knock(t)) {
                    .open => self.finish(rec, .{ .connect = {} }),
                    .refused => {
                        t.state = .closed;
                        self.finish(rec, .{ .connect = error.ConnectionRefused });
                    },
                    .silent => self.push(self.now + sec, .{ .op = rec.id }),
                }
            },
            .accept => |o| {
                const t = rec.socket orelse return self.finish(rec, .{ .accept = error.BadFileDescriptor });
                if (t.backlog.items.len == 0) return;
                const new = t.backlog.orderedRemove(0);
                new.refs = 1;
                const addr = net.Address.initIp4(new.remote_ip, new.remote_port);
                if (o.addr) |buf| {
                    const bytes = std.mem.asBytes(&addr.in.sa);
                    @memcpy(std.mem.asBytes(&buf.storage)[0..bytes.len], bytes);
                    buf.len = bytes.len;
                }
                self.finish(rec, .{ .accept = .{ .fd = host.openFd(.{ .tcp = new }), .addr = addr } });
            },
            .recv => |o| if (rec.udp) |u| {
                if (u.queue.items.len == 0) return;
                const d = u.queue.orderedRemove(0);
                defer gpa.free(d.data);
                const n = @min(d.data.len, o.buf.len);
                @memcpy(o.buf[0..n], d.data[0..n]);
                self.finish(rec, .{ .recv = n });
            } else {
                const t = rec.socket orelse return self.finish(rec, .{ .recv = error.BadFileDescriptor });
                const n = self.take(t, o.buf) orelse return;
                self.finish(rec, .{ .recv = n });
            },
            .send => if (rec.udp) |u| {
                const bytes = sendData(rec);
                defer gpa.free(bytes);
                self.sendDatagram(host, u.port, u.remote orelse return self.finish(rec, .{ .send = error.DestinationAddressRequired }), bytes);
                self.finish(rec, .{ .send = bytes.len });
            } else {
                const bytes = sendData(rec);
                defer gpa.free(bytes);
                const t = rec.socket orelse return self.finish(rec, .{ .send = error.BadFileDescriptor });
                const n = self.give(t, bytes) orelse return;
                self.finish(rec, .{ .send = n });
            },
            .recvmsg => |o| if (rec.udp) |u| {
                self.bindIfNeeded(u);
                if (u.queue.items.len == 0) return;
                const d = u.queue.orderedRemove(0);
                defer gpa.free(d.data);
                const iov = o.msg.iov[0];
                const n = @min(d.data.len, iov.len);
                @memcpy(iov.base[0..n], d.data[0..n]);
                if (o.msg.name) |name| {
                    const from = if (u.v6) mapped(d.from) else d.from;
                    const len = @min(from.getOsSockLen(), o.msg.namelen);
                    @memcpy(@as([*]u8, @ptrCast(name))[0..len], @as([*]const u8, @ptrCast(&from))[0..len]);
                    o.msg.namelen = @intCast(len);
                }
                self.finish(rec, .{ .recvmsg = n });
            } else {
                const t = rec.socket orelse return self.finish(rec, .{ .recvmsg = error.BadFileDescriptor });
                const n = self.take(t, o.msg.iov[0].base[0..o.msg.iov[0].len]) orelse return;
                self.finish(rec, .{ .recvmsg = n });
            },
            .sendmsg => |o| {
                const bytes = sendData(rec);
                defer gpa.free(bytes);
                if (rec.udp) |u| {
                    self.bindIfNeeded(u);
                    const to = if (o.msg.name) |name| net.Address.initPosix(@ptrCast(@alignCast(name))) else u.remote orelse
                        return self.finish(rec, .{ .sendmsg = error.DestinationAddressRequired });
                    self.sendDatagram(host, u.port, to, bytes);
                    return self.finish(rec, .{ .sendmsg = bytes.len });
                }
                const t = rec.socket orelse return self.finish(rec, .{ .sendmsg = error.BadFileDescriptor });
                const n = self.give(t, bytes) orelse return;
                self.finish(rec, .{ .sendmsg = n });
            },
            .poll => |o| {
                const readable = if (rec.socket) |t|
                    t.received().len > 0 or t.rx_fin or t.rx_rst or t.backlog.items.len > 0
                else if (rec.udp) |u| u.queue.items.len > 0 else false;
                if (readable or o.events & linux.POLL.OUT != 0) self.finish(rec, .{ .poll = o.events });
            },
            .cancel => |o| {
                const target = if (self.completions.get(@intFromPtr(o.target))) |id| self.ops.get(id).? else null;
                if (target == null or target.?.ready or target.?.canceled) return self.finish(rec, .{ .cancel = error.OperationNotFound });
                self.cancelOp(target.?);
                self.finish(rec, .{ .cancel = {} });
            },
            .close => |o| {
                _ = self.closeFd(o.fd);
                self.finish(rec, .{ .close = {} });
            },
            .fchown => self.finish(rec, .{ .fchown = {} }),
            .fchmod => self.finish(rec, .{ .fchmod = {} }),
            .open_copy_file_session => self.finish(rec, .{ .open_copy_file_session = {} }),
            .close_copy_file_session => self.finish(rec, .{ .close_copy_file_session = {} }),
            inline .read, .write, .fsync, .fallocate, .truncate, .openat, .mkdirat, .renameat, .unlinkat, .statx, .getdents, .copy_file_chunk => |o, tag| {
                const run = @field(Disk, @tagName(tag));
                self.finish(rec, @unionInit(ifc.Result, @tagName(tag), run(disk, o)));
            },
        }
    }

    fn bindIfNeeded(_: *World, u: *Udp) void {
        if (u.port != 0) return;
        u.port = u.host.freePort();
        u.host.udp_sockets.put(gpa, u.port, u) catch @panic("OOM");
    }

    /// Receive on a stream. Null: nothing there yet.
    fn take(self: *World, t: *Tcp, buf: []u8) ?anyerror!usize {
        if (t.rx_rst) return error.ConnectionResetByPeer;
        if (t.state != .open) return if (t.state == .closed) 0 else error.SocketNotConnected;
        const have = t.received();
        if (have.len == 0) return if (t.rx_fin) 0 else null;
        const n = self.shorten(@min(have.len, buf.len));
        @memcpy(buf[0..n], have[0..n]);
        t.consume(n);
        return n;
    }

    /// Send on a stream. Null: no room yet.
    fn give(self: *World, t: *Tcp, bytes: []const u8) ?anyerror!usize {
        if (t.rx_rst) return error.ConnectionResetByPeer;
        if (t.state != .open) return error.BrokenPipe;
        if (bytes.len == 0) return 0;
        const room = t.window -| t.unread_by_peer;
        if (room == 0) return null;
        const n = @min(room, bytes.len);
        if (n < bytes.len) self.count(.short_transfers);
        self.transmit(t, bytes[0..n]);
        return n;
    }
};

pub fn ip4Of(addr: net.Address) ?[4]u8 {
    if (addr.any.family == posix.AF.INET) return @bitCast(addr.in.sa.addr);
    if (addr.any.family == posix.AF.INET6) {
        const a = addr.in6.sa.addr;
        if (std.mem.eql(u8, a[0..12], &(@as([10]u8, @splat(0)) ++ [2]u8{ 0xff, 0xff }))) return a[12..16].*;
    }
    return null;
}

fn mapped(addr: net.Address) net.Address {
    var ip: [16]u8 = @splat(0);
    ip[10] = 0xff;
    ip[11] = 0xff;
    ip[12..16].* = ip4Of(addr).?;
    return net.Address.initIp6(ip, addr.getPort(), 0, 0);
}

fn errorResult(op: ifc.Operation, err: anyerror) ifc.Result {
    switch (op) {
        .none => unreachable,
        inline else => |_, tag| return @unionInit(ifc.Result, @tagName(tag), err),
    }
}

/// One instance of the IO backend, as one io_uring ring.
const Handle = struct {
    host: *Host,
    ready: std.ArrayList(*OpRecord) = .empty,
    in_flight: usize = 0,
    /// See `ifc.Waker`.
    woken: bool = false,
};

pub const WorldIO = struct {
    handle: *Handle,

    pub const Completion = ifc.Completion;

    /// `backend.zig` calls this where it would create a ring.
    pub fn initForDaemon(_: std.mem.Allocator) !WorldIO {
        const h = gpa.create(Handle) catch @panic("OOM");
        h.* = .{ .host = world.task.?.host };
        return .{ .handle = h };
    }

    pub fn deinit(self: *WorldIO) void {
        for (world.ops.values()) |rec| if (rec.handle == self.handle) {
            // Its owner would free itself when it ends.
            if (self.handle.host.memory) |m| m.forgetOwner(@intFromPtr(rec.completion));
            world.log("{s}: a {s} is still in flight", .{ self.handle.host.name, @tagName(rec.op) });
        };
        var i: usize = 0;
        while (i < world.ops.count()) {
            const rec = world.ops.values()[i];
            if (rec.handle == self.handle) world.drop(rec) else i += 1;
        }
        self.handle.ready.clearRetainingCapacity();
    }

    pub fn tick(self: *WorldIO, wait_at_least: u32) !void {
        const w = world;
        const t = w.task orelse @panic("a daemon runs outside its thread");
        t.turn_ticks += 1;
        if (t.turn_ticks > 200_000) {
            std.debug.dumpCurrentStackTrace(.{});
            w.fail("busy-loop", "{s}: {s} polls without end", .{ t.host.name, t.turn_name });
        }
        if (wait_at_least == 0) {
            // Even a poll takes time, and other things happen in it.
            w.now += us;
            if (w.nextEventTime()) |next| if (next <= w.now) w.block(self.handle, w.now);
        }
        var done: usize = 0;
        while (true) {
            var batch = self.handle.ready.items.len;
            done += batch;
            while (batch > 0) : (batch -= 1) self.dispatch(self.handle.ready.orderedRemove(0));
            if (done >= wait_at_least) return;
            if (self.handle.woken) {
                self.handle.woken = false;
                return;
            }
            w.block(self.handle, std.math.maxInt(u64));
        }
    }

    pub fn flush(self: *WorldIO) !void {
        return self.tick(0);
    }

    pub fn waker(self: *WorldIO) ifc.Waker {
        return .{ .ctx = self.handle, .wake_fn = struct {
            fn wake(ctx: ?*anyopaque) void {
                const handle: *Handle = @ptrCast(@alignCast(ctx.?));
                handle.woken = true;
            }
        }.wake };
    }

    fn dispatch(_: *WorldIO, rec: *OpRecord) void {
        const w = world;
        w.checkCompletion(rec);
        w.note('o', @backingInt(rec.op), rec.id);
        const c = rec.completion;
        _ = w.ops.swapRemove(rec.id);
        _ = w.completions.swapRemove(@intFromPtr(c));
        c.backendStateAs(State).* = .{};
        const action = rec.callback(rec.userdata, c, rec.result);
        // After `disarm` the completion may not exist any more.
        if (action == .rearm) {
            if (w.completions.contains(@intFromPtr(c)))
                w.fail("rearm-after-submit", "{s}: a callback submitted a {s} and returned .rearm", .{ rec.handle.host.name, @tagName(c.op) });
            if (rec.socket != null and rec.op == .accept and c.op == .accept and c.op.accept.multishot and rec.socket.?.state == .closed) {} else _ = w.submit(rec.handle, c.op, c, c.userdata, c.callback.?) catch unreachable;
        }
        if (rec.socket) |t| w.release(t);
        if (rec.udp) |u| w.releaseUdp(u);
        gpa.destroy(rec);
    }

    pub fn closeSocket(self: *WorldIO, fd: posix.fd_t) void {
        _ = self;
        const w = world;
        const f = w.find(fd) orelse {
            if (fd >= 1_000_000) w.fail("closed-twice", "descriptor {d} is closed, but it is not open", .{fd});
            return posix.close(fd);
        };
        for (w.ops.values()) |rec| {
            const same = switch (f.object) {
                .tcp => |t| rec.socket == t,
                .udp => |u| rec.udp == u,
                else => false,
            };
            if (same) w.cancelOp(rec);
        }
        // The peer hears of it now, even if the last operation ends later.
        if (f.object == .tcp) w.hangUp(f.object.tcp);
        _ = w.closeFd(fd);
    }

    fn Submit(comptime name: []const u8, comptime Op: type) type {
        return struct {
            fn call(self: *WorldIO, op: Op, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) anyerror!void {
                _ = try world.submit(self.handle, @unionInit(ifc.Operation, name, op), c, ud, cb);
            }
        };
    }

    pub const recv = Submit("recv", ifc.RecvOp).call;
    pub const send = Submit("send", ifc.SendOp).call;
    pub const recvmsg = Submit("recvmsg", ifc.RecvmsgOp).call;
    pub const sendmsg = Submit("sendmsg", ifc.SendmsgOp).call;
    pub const read = Submit("read", ifc.ReadOp).call;
    pub const write = Submit("write", ifc.WriteOp).call;
    pub const fsync = Submit("fsync", ifc.FsyncOp).call;
    pub const close = Submit("close", ifc.CloseOp).call;
    pub const fallocate = Submit("fallocate", ifc.FallocateOp).call;
    pub const truncate = Submit("truncate", ifc.TruncateOp).call;
    pub const openat = Submit("openat", ifc.OpenAtOp).call;
    pub const mkdirat = Submit("mkdirat", ifc.MkdirAtOp).call;
    pub const renameat = Submit("renameat", ifc.RenameAtOp).call;
    pub const unlinkat = Submit("unlinkat", ifc.UnlinkAtOp).call;
    pub const statx = Submit("statx", ifc.StatxOp).call;
    pub const getdents = Submit("getdents", ifc.GetdentsOp).call;
    pub const open_copy_file_session = Submit("open_copy_file_session", ifc.OpenCopyFileSessionOp).call;
    pub const copy_file_chunk = Submit("copy_file_chunk", ifc.CopyFileChunkOp).call;
    pub const close_copy_file_session = Submit("close_copy_file_session", ifc.CloseCopyFileSessionOp).call;
    pub const fchown = Submit("fchown", ifc.FchownOp).call;
    pub const fchmod = Submit("fchmod", ifc.FchmodOp).call;
    pub const socket = Submit("socket", ifc.SocketOp).call;
    pub const connect = Submit("connect", ifc.ConnectOp).call;
    pub const accept = Submit("accept", ifc.AcceptOp).call;
    pub const bind = Submit("bind", ifc.BindOp).call;
    pub const listen = Submit("listen", ifc.ListenOp).call;
    pub const setsockopt = Submit("setsockopt", ifc.SetsockoptOp).call;
    pub const timeout = Submit("timeout", ifc.TimeoutOp).call;
    pub const poll = Submit("poll", ifc.PollOp).call;
    pub const cancel = Submit("cancel", ifc.CancelOp).call;
};
