//! One varuna daemon inside the simulation: the event loop, the session
//! manager, the API server and the main loop of the real program, on a
//! simulated machine. This follows `runDaemonWithBackend` in `src/main.zig`.

const std = @import("std");
const printReport = @import("logging").report;
const varuna = @import("varuna");
const net = @import("net_compat");
const World = @import("world.zig");
const Disk = @import("disk.zig").Disk;
const Memory = @import("memory.zig").Memory;
const gpa = World.gpa;
const sec = World.sec;

const IO = World.WorldIO;
const EventLoop = varuna.io.event_loop.EventLoopOf(IO);
const SessionManager = varuna.daemon.session_manager.SessionManagerOf(IO);
const ApiHandler = varuna.rpc.handlers.ApiHandlerOf(IO);
const ApiServer = varuna.rpc.server.ApiServerOf(IO);
const MainLoop = varuna.daemon.main_loop.MainLoopOf(IO);
const Hasher = varuna.io.hasher.Hasher;
const dns = varuna.io.dns;
const dns_files: dns.files.Snapshot = blk: {
    var files: dns.files.Snapshot = .{ .ready = true };
    files.settings.servers.servers[0] = .initIp4(@import("hooks.zig").Hooks.dns_ip, 53);
    files.settings.servers.servers_len = 1;
    break :blk files;
};

/// One pass of the main loop may not take longer than this. The API, all
/// transfers and all timers stand still meanwhile.
const turn_limit = 5 * sec;
const exit_limit = 40 * sec;

pub const api_port = 8080;
pub const peer_port = World.peer_port;
pub const save_root = "/data";

pub const Settings = struct {
    encryption: varuna.crypto.mse.EncryptionMode = .preferred,
    /// The nodes to ask first. Without any, the DHT is off.
    dht: []const varuna.dht.bootstrap.BootstrapEntry = &.{},
    transport: varuna.config.TransportDisposition = .tcp_only,
    pex: bool = true,
    listen_for_peers: bool = true,
    queueing: bool = false,
};

/// Everything that exists while the program runs.
const Program = struct {
    event_loop: *EventLoop,
    sessions: SessionManager,
    handler: ApiHandler,
    server: ApiServer,
    main_loop: MainLoop,
    dht_engine: ?*varuna.dht.DhtEngine,
};

pub const Daemon = struct {
    world: *World.World,
    host: *World.Host,
    memory: *Memory,
    disk: *Disk,
    settings: Settings,
    index: usize,
    generation: u32 = 0,
    program: ?*Program = null,
    db_path: [:0]const u8 = "",
    db_dir: []const u8,
    running: bool = false,
    stopping: bool = false,

    pub fn create(world: *World.World, index: usize, settings: Settings, db_dir: []const u8) *Daemon {
        const self = gpa.create(Daemon) catch @panic("OOM");
        const name = std.fmt.allocPrint(gpa, "daemon{d}", .{index}) catch @panic("OOM");
        const host = world.addHost(name, .{ 10, 0, 0, @intCast(index + 1) });
        host.memory = Memory.init(host, index);
        host.disk = Disk.init(host);
        host.disk.?.makePath(save_root) catch unreachable;
        self.* = .{ .world = world, .host = host, .memory = host.memory.?, .disk = host.disk.?, .settings = settings, .index = index, .db_dir = db_dir };
        self.newDatabase(null);
        return self;
    }

    fn newDatabase(self: *Daemon, old: ?[]const u8) void {
        self.db_path = std.fmt.allocPrintSentinel(gpa, "{s}/{d}-{d}.db", .{ self.db_dir, self.index, self.generation }, 0) catch @panic("OOM");
        const from = old orelse return;
        // SQLite would recover from exactly these files after a crash.
        for ([_][]const u8{ "", "-wal", "-journal" }) |suffix| {
            const a = std.mem.concat(gpa, u8, &.{ from, suffix }) catch @panic("OOM");
            const b = std.mem.concat(gpa, u8, &.{ self.db_path, suffix }) catch @panic("OOM");
            defer gpa.free(a);
            defer gpa.free(b);
            const io = std.Io.Threaded.global_single_threaded.io();
            std.Io.Dir.copyFileAbsolute(a, b, io, .{}) catch {};
        }
    }

    /// Start the program. It ends by itself after `askToStop`.
    pub fn start(self: *Daemon) void {
        self.stopping = false;
        by_host[self.index] = self;
        self.running = true;
        _ = self.world.spawn(self.host, "the main thread", self, main, 0);
    }

    fn main(ctx: *anyopaque) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx));
        const w = self.world;
        const task = w.task.?;
        task.beginTurn("startup", exit_limit);
        self.setUp() catch |err| w.fail("start-failed", "{s}: {s}", .{ self.host.name, @errorName(err) });
        const p = self.program.?;
        while (true) {
            task.beginTurn("one pass of the main loop", turn_limit);
            if (p.main_loop.beginDrain()) w.log("{s}: draining", .{self.host.name});
            p.main_loop.tick();
            w.now += w.between(5 * World.us, 200 * World.us);
            // The flag is global, and other daemons share it.
            if (varuna.io.signal.isShutdownRequested()) {
                varuna.io.signal.uninstallForTest();
                break;
            }
        }
        task.beginTurn("shutdown", exit_limit);
        self.exit();
    }

    fn listensForTcp(self: *const Daemon) bool {
        return self.settings.listen_for_peers and self.settings.transport.incoming_tcp;
    }

    fn usesUtp(self: *const Daemon) bool {
        return self.settings.transport.incoming_utp or self.settings.transport.outgoing_utp;
    }

    fn setUp(self: *Daemon) !void {
        const w = self.world;
        const a = self.memory.allocator();
        const p = gpa.create(Program) catch @panic("OOM");

        const el = try a.create(EventLoop);
        el.* = try EventLoop.initBareWithIO(a, try IO.initForDaemon(a), 0);
        el.hasher = try Hasher.simInit(a, w.rng().int(u64));
        el.encryption_mode = self.settings.encryption;
        el.port = peer_port;
        el.pex_enabled = self.settings.pex;
        el.transport_disposition = self.settings.transport;
        el.transport_disposition.incoming_tcp = self.listensForTcp();
        el.peer_connect_timeout_ns = 3 * sec;
        el.shutdown_timeout = 10;
        el.utp_settings.packet_pool_initial_bytes = 1 << 20;
        el.initHugePageCache(4 << 20);
        p.event_loop = el;
        p.dht_engine = null;
        if (self.settings.dht.len > 0) {
            const engine = try varuna.dht.DhtEngine.create(a, &el.random, varuna.dht.node_id.generateRandom(&el.random));
            p.dht_engine = engine;
            el.dht_engine = engine;
        }
        if (self.settings.dht.len > 0 or self.usesUtp()) try el.startUtpListener();

        p.sessions = SessionManager.init(a);
        p.sessions.shared_event_loop = el;
        p.sessions.port = peer_port;
        p.sessions.hasher_threads = 0;
        p.sessions.resume_db_path = self.db_path.ptr;
        p.sessions.default_save_path = save_root;
        p.sessions.min_announce_interval = 10;
        p.sessions.queue_manager.config = .{ .enabled = self.settings.queueing, .max_active_downloads = 2, .max_active_uploads = 2 };
        if (w.dns_mode != .c_ares) {
            const http = try p.sessions.ensureTrackerExecutor();
            const udp = try p.sessions.ensureUdpTrackerExecutor();
            http.dns_resolver.configure(&dns_files, w.dns_mode, dns.varlink.endpoint);
            udp.dns_resolver.configure(&dns_files, w.dns_mode, dns.varlink.endpoint);
        }
        try p.sessions.loadCategoriesAndTags();
        try p.sessions.restoreTorrents();
        if (p.dht_engine != null) {
            el.dht_bootstrap_nodes = self.settings.dht;
            _ = try p.sessions.ensureUdpTrackerExecutor();
        }

        p.handler = .{
            .session_manager = &p.sessions,
            .sync_state = varuna.rpc.sync.SyncState.init(a),
            .peer_sync_state = varuna.rpc.sync.PeerSyncState.init(a),
            .api_username = "admin",
            .api_password = "adminadmin",
        };
        p.server = try ApiServer.init(a, &el.io, "0.0.0.0", api_port);
        p.server.setHandler(handleRequest);
        el.api_server = &p.server;
        try p.server.submitAccept();
        try el.submitTimeout(100 * World.ms);
        el.startPeriodicSync();
        if (self.listensForTcp()) try el.startTcpListener();
        p.main_loop = .{ .event_loop = el, .session_manager = &p.sessions };
        self.program = p;
        w.log("{s}: started", .{self.host.name});
    }

    /// The connections that the API server knows, for the report of a call
    /// that got no answer.
    pub fn describeApi(self: *Daemon) void {
        const p = self.program orelse return;
        for (p.server.listeners) |*l| printReport("  the API server listens on {d}, accept in flight: {}\n", .{ l.fd, World.world.ops.contains(@intFromPtr(&l.completion)) });
        for (&p.server.clients, 0..) |*c, i| if (c.fd >= 0) printReport("  API connection {d}: descriptor {d}, {d} bytes received, answer of {d} bytes\n", .{ i, c.fd, c.recv_offset, c.header_offset });
    }

    /// As SIGTERM. The daemon leaves its swarms and exits by itself.
    pub fn askToStop(self: *Daemon) void {
        self.stopping = true;
        const p = self.program orelse return;
        p.event_loop.startDraining(p.event_loop.shutdown_timeout);
    }

    fn exit(self: *Daemon) void {
        const w = self.world;
        const p = self.program.?;
        // The same order as the `defer`s of `runDaemonWithBackend`.
        p.main_loop.persistAll();
        p.event_loop.stopTcpListener();
        p.server.deinit();
        p.handler.peer_sync_state.deinit();
        p.handler.sync_state.deinit();
        const http = if (p.sessions.tracker_executor) |x| @intFromPtr(x) else 0;
        const udp = if (p.sessions.udp_tracker_executor) |x| @intFromPtr(x) else 0;
        p.sessions.deinit();
        // An executor frees itself when its last operation ends. After the last
        // turn of the loop nothing ends any more, and the end of the process
        // gives the memory back.
        const waiting = self.memory.live.contains(http) or self.memory.live.contains(udp);
        const a = self.memory.allocator();
        if (p.dht_engine) |engine| {
            engine.deinit();
            a.destroy(engine);
        }
        p.event_loop.deinit();
        a.destroy(p.event_loop);
        self.program = null;
        self.running = false;
        const open = self.host.openFdCount();
        // Its socket closes with the process.
        if (waiting) w.closeAll(self.host) else if (open != 0) w.fail("descriptors-leaked", "{s} exited with {d} open descriptors", .{ self.host.name, open });
        const blocks = self.memory.live.count();
        if (waiting) {
            self.memory.abandon();
        } else if (blocks == 0) {
            w.count(.clean_exits);
        } else {
            _ = self.memory.reportLeaks();
            w.fail("memory-leaked", "{s} exited with {d} blocks ({d} bytes) allocated", .{ self.host.name, blocks, self.memory.live_bytes });
        }
        w.count(.shutdowns);
        self.generation += 1;
        w.log("{s}: exited", .{self.host.name});
    }

    /// As SIGKILL, or as a power cut.
    pub fn kill(self: *Daemon, power_lost: bool) void {
        self.world.dropHost(self.host);
        self.disk.crash(power_lost);
        self.memory.abandon();
        self.program = null;
        self.running = false;
        self.generation += 1;
        // The old database connection stays open, but nothing uses it.
        self.newDatabase(self.db_path);
        self.world.log("{s}: killed{s}", .{ self.host.name, if (power_lost) ", and the machine lost power" else "" });
    }
};

var by_host: [16]?*Daemon = @splat(null);

fn current() *Daemon {
    const host = (World.world.task orelse @panic("a daemon runs outside its thread")).host;
    for (by_host) |d| if (d) |daemon| if (daemon.host == host) return daemon;
    @panic("no daemon on this host");
}

fn handleRequest(allocator: std.mem.Allocator, request: varuna.rpc.server.Request) varuna.rpc.server.Response {
    return current().program.?.handler.handle(allocator, request);
}

/// Stands in for `std.Thread` where the daemon starts one for a single job
/// (`thread_compat.Worker`).
pub const Worker = struct {
    task: *World.Task,

    pub fn spawn(comptime function: anytype, context: anytype) !Worker {
        const P = @TypeOf(context);
        const w = World.world;
        const run = struct {
            fn run(ctx: *anyopaque) void {
                function(@as(P, @ptrCast(@alignCast(ctx))));
            }
        }.run;
        // Threads start late, and then they may be slow.
        return .{ .task = w.spawn(current().host, "a worker thread", @ptrCast(context), run, startDelay()) };
    }

    pub fn startDelay() u64 {
        return World.world.between(10 * World.us, 300 * World.ms);
    }

    pub fn join(self: Worker) void {
        while (self.task.state != .finished) World.world.pass(100 * World.us);
    }
};
