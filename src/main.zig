const std = @import("std");
const builtin = @import("builtin");
const varuna = @import("varuna");

const posix = @import("posix_compat");
pub fn main(init: std.process.Init.Minimal) !void {
    // Install SEGV handler to get a stack trace instead of silent crash
    std.debug.attachSegfaultHandler();

    // The debug allocator reports leaks when the daemon ends. It maps memory for
    // each large allocation, which is too slow for a release.
    const finds_leaks = builtin.mode == .debug;
    var gpa_state = if (finds_leaks) std.heap.DebugAllocator(.{}){} else {};
    defer if (finds_leaks) {
        _ = gpa_state.deinit();
    };
    const allocator = if (finds_leaks) gpa_state.allocator() else std.heap.c_allocator;

    var args_arena = std.heap.ArenaAllocator.init(allocator);
    defer args_arena.deinit();
    const args = try allocArgs(args_arena.allocator(), init);

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = varuna.app.daemonOutput(std.Io.File.stdout(), &stdout_buffer);
    const stdout = &stdout_writer.interface;

    // Check for --help
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try stdout.print("varuna: BitTorrent daemon with io_uring and qBittorrent-compatible API\n\n", .{});
            try stdout.print("usage: varuna [--help]\n\n", .{});
            try stdout.print("Config: varuna.toml or ~/.config/varuna/config.toml\n", .{});
            try stdout.print("API: http://127.0.0.1:{} by default\n\n", .{(varuna.config.Config{}).daemon.api_port});
            try stdout.print("Use varuna-ctl to control the daemon.\n", .{});
            try stdout.print("Use varuna-tools for standalone operations.\n", .{});
            try stdout.flush();
            return;
        }
    }

    // Install fallback signal handler (for pre-event-loop startup errors).
    // The signalfd installed below replaces this for the main event loop.
    varuna.io.signal.installHandlers();
    var loaded_cfg = try varuna.config.loadDefault(allocator);
    defer loaded_cfg.deinit();
    const cfg = loaded_cfg.value;

    var startup_arena = std.heap.ArenaAllocator.init(allocator);
    defer startup_arena.deinit();
    const startup_summary = try varuna.runtime.probe.detectCurrent(startup_arena.allocator());

    // Banner
    try stdout.print("varuna daemon starting\n", .{});
    try varuna.app.writeStartupBannerForSummary(stdout, startup_summary);
    const requested_backend = try varuna.config.parseRuntimeIoBackend(cfg.daemon.io_backend);
    const selected_backend = varuna.runtime.probe.selectRuntimeIoBackend(requested_backend, startup_summary) catch |err| {
        switch (err) {
            error.UnsupportedKernel => {
                try stdout.print(
                    "startup blocked: requested io backend \"{s}\" requires kernel {s} to meet the supported minimum {}.{}\n",
                    .{
                        varuna.config.runtimeIoBackendName(requested_backend),
                        startup_summary.release,
                        varuna.runtime.requirements.minimum_supported.major,
                        varuna.runtime.requirements.minimum_supported.minor,
                    },
                );
            },
            error.IoUringUnavailable => {
                try stdout.print(
                    "startup blocked: requested io backend \"{s}\" requires io_uring, but io_uring is unavailable on this host\n",
                    .{varuna.config.runtimeIoBackendName(requested_backend)},
                );
            },
            error.UnsupportedIoBackend => {
                try stdout.print(
                    "startup blocked: requested io backend \"{s}\" is not supported on {s}\n",
                    .{ varuna.config.runtimeIoBackendName(requested_backend), @tagName(builtin.os.tag) },
                );
            },
        }
        try stdout.flush();
        return err;
    };
    try stdout.print("io backend: {s}\n", .{varuna.config.runtimeIoBackendName(selected_backend)});
    try stdout.flush();

    try runDaemonWithSelectedBackend(selected_backend, allocator, cfg, stdout);
}

fn allocArgs(allocator: std.mem.Allocator, init: std.process.Init.Minimal) ![]const []const u8 {
    const raw_args = try init.args.toSlice(allocator);
    const args = try allocator.alloc([]const u8, raw_args.len);
    for (raw_args, 0..) |arg, i| {
        args[i] = arg;
    }
    return args;
}

fn runDaemonWithSelectedBackend(
    selected_backend: varuna.config.RuntimeIoBackend,
    allocator: std.mem.Allocator,
    cfg: varuna.config.Config,
    stdout: *std.Io.Writer,
) !void {
    switch (selected_backend) {
        .auto => unreachable,
        .io_uring => {
            if (comptime builtin.os.tag == .linux) {
                return runDaemonWithBackend(varuna.io.backend.IoUringBackend, allocator, cfg, stdout);
            }
            return error.UnsupportedIoBackend;
        },
        .epoll_posix => {
            if (comptime builtin.os.tag == .linux) {
                return runDaemonWithBackend(varuna.io.backend.EpollPosixBackend, allocator, cfg, stdout);
            }
            return error.UnsupportedIoBackend;
        },
        .epoll_mmap => {
            if (comptime builtin.os.tag == .linux) {
                return runDaemonWithBackend(varuna.io.backend.EpollMmapBackend, allocator, cfg, stdout);
            }
            return error.UnsupportedIoBackend;
        },
        .kqueue_posix => {
            if (comptime builtin.os.tag == .macos) {
                return runDaemonWithBackend(varuna.io.backend.KqueuePosixBackend, allocator, cfg, stdout);
            }
            return error.UnsupportedIoBackend;
        },
        .kqueue_mmap => {
            if (comptime builtin.os.tag == .macos) {
                return runDaemonWithBackend(varuna.io.backend.KqueueMmapBackend, allocator, cfg, stdout);
            }
            return error.UnsupportedIoBackend;
        },
    }
}

fn runDaemonWithBackend(
    comptime IO: type,
    allocator: std.mem.Allocator,
    file_cfg: varuna.config.Config,
    stdout: *std.Io.Writer,
) !void {
    const EventLoop = varuna.io.event_loop.EventLoopOf(IO);
    const ApiHandler = varuna.rpc.handlers.ApiHandlerOf(IO);

    // The event loop starts threads, which must not take the signals that
    // `installSignalFd` waits for.
    varuna.io.signal.blockSignals();

    var resume_db_buf: [1024]u8 = undefined;
    const resume_db_path = resolveDbPath(&resume_db_buf, file_cfg.storage.resume_db, "resume.db") catch |err| {
        std.log.err("no place for the resume DB: {t}. Set storage.resume_db, or set it to \":memory:\" to keep nothing", .{err});
        return err;
    };

    var preferences_arena = std.heap.ArenaAllocator.init(allocator);
    defer preferences_arena.deinit();
    const saved = loadSavedPreferences(preferences_arena.allocator(), resume_db_path) catch |err| {
        std.log.err("cannot use the resume DB {s}: {s}", .{
            std.mem.span(resume_db_path),
            if (err == error.SqliteSchemaTooNew) "a newer varuna has written it" else @errorName(err),
        });
        return err;
    };
    var cfg = file_cfg;
    cfg.applySavedPreferences(saved) catch |err| {
        std.log.err("cannot apply saved preferences in {s}: {t}", .{ std.mem.span(resume_db_path), err });
        return err;
    };

    // Shared event loop for all torrents (single-threaded I/O).
    // Heap-allocated because EventLoop is very large (peers array, torrent
    // contexts, etc.) and would overflow the stack alongside the GPA state.
    const shared_el_heap = allocator.create(EventLoop) catch |err| {
        try stdout.print("failed to allocate event loop: {s}\n", .{@errorName(err)});
        try stdout.flush();
        return err;
    };
    shared_el_heap.* = EventLoop.initBare(allocator, cfg.performance.hasher_threads) catch |err| {
        try stdout.print("failed to create event loop: {s}\n", .{@errorName(err)});
        try stdout.flush();
        allocator.destroy(shared_el_heap);
        return err;
    };
    const shared_el = shared_el_heap;
    defer {
        shared_el.deinit();
        allocator.destroy(shared_el_heap);
    }

    // Install signalfd for graceful shutdown via io_uring. SIGINT/SIGTERM
    // produce a POLL_ADD CQE that breaks submit_and_wait immediately.
    shared_el.installSignalFd() catch |err| {
        try stdout.print("warning: signalfd setup failed ({s}), falling back to signal handler\n", .{@errorName(err)});
        try stdout.flush();
        varuna.io.signal.unblockSignals();
    };

    shared_el.source = varuna.io.bound_socket.Source.init(cfg.network.bind_device, cfg.network.bind_address) catch |err| {
        // Without it, everything would go out of the default address.
        std.log.err("{t}: check network.bind_device and network.bind_address", .{err});
        return err;
    };
    shared_el.proxy = try cfg.network.parseProxy();
    if (shared_el.proxy) |*proxy| {
        proxy.trust = varuna.io.tls.TrustStore.init(allocator) catch |err| trust: {
            if (proxy.mode == .https) return err;
            break :trust null;
        };
    }
    logSource(shared_el);

    if (builtin.os.tag == .linux) {
        const limits = try std.posix.getrlimit(.NOFILE);
        const requested = cfg.storage.file_pool_size;
        const budget = varuna.io.data_files.Budget.forLimit(requested, limits.cur);
        const overhead = budget.handles + budget.workers * budget.batch + 32;
        if (budget.handles < requested or overhead + @as(u64, cfg.network.max_connections) > limits.cur)
            std.log.warn("file descriptor soft limit {d}, hard limit {d}: allowing {d} cached data files, {d} startup files and up to {d} peer connections. Raise LimitNOFILE or reduce connection limits if resources run short", .{ limits.cur, limits.max, budget.handles, budget.workers * budget.batch, cfg.network.max_connections });
        shared_el.data_files = .init(allocator, &shared_el.io, budget.handles);
        shared_el.data_files.start_workers = budget.workers;
        shared_el.data_files.start_batch = budget.batch;
    }

    // Apply MSE/PE encryption mode from config
    shared_el.encryption_mode = try varuna.config.parseEncryptionMode(cfg.network.encryption);

    // Apply connection limits from config
    shared_el.max_connections = cfg.network.max_connections;
    shared_el.max_peers_per_torrent = cfg.network.max_peers_per_torrent;
    shared_el.max_half_open = cfg.network.max_half_open;
    shared_el.peer_connect_timeout_ns = @as(u64, cfg.network.peer_connect_timeout_ms) * std.time.ns_per_ms;

    // Apply graceful shutdown timeout from config
    shared_el.shutdown_timeout = cfg.daemon.shutdown_timeout;

    // Apply global speed limits from config
    if (cfg.network.dl_limit > 0) shared_el.setGlobalDlLimit(cfg.network.dl_limit);
    if (cfg.network.ul_limit > 0) shared_el.setGlobalUlLimit(cfg.network.ul_limit);

    // Apply web seed batching limit from config
    shared_el.web_seed_max_request_bytes = cfg.network.web_seed_max_request_bytes;

    // Initialize the reusable piece cache. A zero size means the default 64 MB.
    shared_el.initHugePageCache(cfg.performance.piece_cache_size);

    const systemd_fds = varuna.daemon.systemd.listenFds();
    const systemd_sockets: ?varuna.daemon.systemd.Sockets = if (systemd_fds) |fds| varuna.daemon.systemd.divide(fds, cfg.daemon.api_port) else null;

    // TCP, uTP, DHT and tracker announces use the same incoming peer port.
    shared_el.port = cfg.network.port_min;
    shared_el.pex_enabled = cfg.network.pex;
    const transport_disp = cfg.network.resolveTransportDisposition();
    if (transport_disp.incoming_tcp and shared_el.proxy == null and !shared_el.source.isSet()) {
        if (if (systemd_sockets) |sockets| sockets.peer else null) |fd| {
            shared_el.port = try varuna.daemon.systemd.socketPort(fd);
        }
    }
    shared_el.transport_disposition = transport_disp;
    shared_el.utp_settings = .{
        .packet_pool_initial_bytes = cfg.network.utp_packet_pool_initial_bytes,
        .packet_pool_max_bytes = cfg.network.utp_packet_pool_max_bytes,
        .target_delay_ms = cfg.network.utp_target_delay_ms,
        .min_timeout_ms = cfg.network.utp_min_timeout_ms,
        .connect_timeout_ms = cfg.network.utp_connect_timeout_ms,
        .syn_resends = cfg.network.utp_syn_resends,
        .fin_resends = cfg.network.utp_fin_resends,
        .data_resends = cfg.network.utp_data_resends,
    };
    shared_el.utp_preallocate_packet_pool = transport_disp.toEnableUtp();

    var dht_state = try initDht(allocator, shared_el, cfg, file_cfg.network.dht, stdout);
    defer dht_state.deinit(allocator);

    // Start the shared UDP socket (used by both DHT and uTP). This must happen
    // before the event loop so that DHT bootstrap pings can be submitted and
    // inbound uTP connections can be accepted immediately when uTP is enabled.
    const utp_needed = transport_disp.toEnableUtp();
    if (shared_el.udpSupported() and (cfg.network.dht or utp_needed)) {
        shared_el.startUtpListener() catch |err| {
            try stdout.print("warning: failed to start UDP listener: {s}\n", .{@errorName(err)});
            try stdout.flush();
        };
    }

    const use_cares = comptime varuna.io.dns.uses_cares;
    const DnsFiles = if (use_cares) varuna.io.dns.files.FilesOf(IO) else void;
    var dns_files: ?DnsFiles = if (use_cares and shared_el.proxy == null)
        try DnsFiles.init(allocator, &shared_el.io)
    else
        null;
    defer if (use_cares) {
        if (dns_files) |*files| files.deinit();
    };

    // Session manager
    var session_manager = initSessionManager(IO, allocator, shared_el, cfg, resume_db_path);
    defer session_manager.deinit();
    session_manager.preference_origins.toml = file_cfg.configuredPreferences();
    session_manager.noteRestoredPreferences(saved);
    restoreState(&session_manager) catch |err| {
        // Without the database the torrents would seem to be gone, and adding
        // them again would download them again.
        std.log.err("cannot use the resume DB {s}: {s}", .{
            std.mem.span(resume_db_path),
            if (err == error.SqliteSchemaTooNew) "a newer varuna has written it" else @errorName(err),
        });
        return err;
    };
    if (use_cares) {
        if (dns_files) |*files| try initLinuxDns(&session_manager, &files.snapshot, cfg.network.dns);
    }
    if (shared_el.dht_engine != null and shared_el.udpSupported()) {
        // The event loop asks these, now and whenever nobody answers any more.
        shared_el.dht_bootstrap_nodes = &varuna.dht.bootstrap.bootstrap_nodes;
        if (shared_el.proxy == null) {
            _ = session_manager.ensureUdpTrackerExecutor() catch |err| {
                std.log.warn("the DHT cannot resolve its bootstrap nodes: {s}", .{@errorName(err)});
            };
        }
    }

    // API handler
    var api_handler = ApiHandler{
        .session_manager = &session_manager,
        .sync_state = varuna.rpc.sync.SyncState.init(allocator),
        .peer_sync_state = varuna.rpc.sync.PeerSyncState.init(allocator),
        .api_username = cfg.daemon.api_username,
        .api_password = cfg.daemon.api_password,
    };
    defer api_handler.sync_state.deinit();
    defer api_handler.peer_sync_state.deinit();

    // HTTP API server (all I/O via io_uring)
    var api_server = try initApiServer(IO, allocator, shared_el, cfg, if (systemd_sockets) |*sockets| sockets.api() else null);
    defer api_server.deinit();

    // Set handler via a closure-like wrapper
    // Since we can't capture api_handler in a fn pointer, we use a global
    setGlobalApiHandler(IO, &api_handler);
    defer api_handler_global = null;
    api_server.setHandler(globalApiHandler);

    try stdout.writeAll("api: ");
    try api_server.writeListening(stdout);
    try stdout.writeAll(if (systemd_sockets != null) " (sockets from systemd)\n" else "\n");
    try stdout.print("ready (Ctrl-C to stop)\n", .{});
    try stdout.flush();

    varuna.daemon.systemd.notifyReady();

    // Wire API server into event loop for CQE dispatch
    shared_el.api_server = &api_server;

    // Submit initial accept
    api_server.submitAccept() catch {};

    // Submit timeout for shared event loop
    shared_el.submitTimeout(100 * std.time.ns_per_ms) catch {};

    // Start the periodic torrent-durability sync sweep. Every
    // `sync_timer_interval_ms` (30 s by default), every torrent with
    // un-fsync'd writes gets one fsync per open file. Closes the gap
    // where the OS pagecache controlled durability — see
    // `docs/mmap-durability-audit.md` §R6.
    shared_el.startPeriodicSync();

    // Listen socket for accepting inbound peer connections (created once, shared across torrents).
    // Created at startup so both downloading and seeding torrents can receive inbound connections.
    if (transport_disp.incoming_tcp and shared_el.proxy == null) {
        if (if (systemd_sockets) |sockets| sockets.peer else null) |fd| {
            if (shared_el.source.isSet()) {
                std.log.warn("the peer socket of systemd is not used, because network.bind_device or network.bind_address is set", .{});
            } else {
                try shared_el.ensureAccepting(fd);
                shared_el.inherited_peer_listener = true;
            }
        }
        shared_el.startTcpListener() catch |err| {
            try stdout.print("warning: failed to start TCP listener: {s}\n", .{@errorName(err)});
            try stdout.flush();
        };
    }
    defer shared_el.stopTcpListener();

    // Main loop: tick shared event loop (API CQEs dispatched via shared ring)
    var main_loop = varuna.daemon.main_loop.MainLoopOf(IO){
        .event_loop = shared_el,
        .session_manager = &session_manager,
    };
    while (!varuna.io.signal.isShutdownRequested()) {
        if (main_loop.beginDrain()) {
            varuna.daemon.systemd.notifyStopping();
            try stdout.print("\ndraining in-flight transfers...\n", .{});
            try stdout.flush();
        }
        if (use_cares and !shared_el.draining) {
            if (dns_files) |*files| files.tick(shared_el.clock.monotonicMs());
        }
        main_loop.tick();
    }
    main_loop.persistAll();

    if (!main_loop.drain_announced) {
        varuna.daemon.systemd.notifyStopping();
    }
    try stdout.print("\nshutting down...\n", .{});
    try stdout.flush();
}

fn logSource(el: anytype) void {
    if (el.proxy) |proxy| {
        std.log.info("outbound torrent traffic uses {t} proxy at {f}", .{ proxy.mode, proxy.endpoint });
        if (!el.udpSupported()) std.log.info("the HTTP proxy supports TCP tunnels only; torrent UDP is disabled", .{});
    }
    const source = &el.source;
    if (!source.isSet()) return;
    std.log.info("torrent sockets use {f}", .{source.*});
    if (el.proxy == null) if (source.address) |address| std.log.info("{s} peers, trackers, web seeds and DHT nodes are not contacted, because network.bind_address is of the other family", .{
        if (address.any.family == posix.AF.INET) "IPv6" else "IPv4",
    });
    if (el.proxy == null) varuna.io.dns.reportBinding(source, &el.status_log, el.clock.now());
}

// ── Initialization helpers ──────────────────────────────────

const sqlite = varuna.storage.sqlite3;

/// Return the path of a database: `config_path`, or the default place.
fn resolveDbPath(buf: *[1024]u8, config_path: ?[]const u8, filename: []const u8) ![*:0]const u8 {
    if (config_path) |path| return try std.fmt.bufPrintSentinel(buf, "{s}", .{path}, 0);
    return try varuna.storage.db_path.default(buf, posix.getenv("HOME"), filename);
}

/// Bundled DHT state: persistence DB, persistence layer, and engine.
/// Returned by `initDht` so that `main()` can defer a single `deinit` call.
const DhtState = struct {
    persist: ?varuna.dht.persistence.DhtPersistence = null,
    db: ?*sqlite.Db = null,
    engine: ?*varuna.dht.DhtEngine = null,

    fn deinit(self: *DhtState, allocator: std.mem.Allocator) void {
        // Save routing table on shutdown for fast restart
        if (self.engine) |engine| {
            if (self.persist) |*dp| {
                if (engine.exportNodes(allocator)) |nodes| {
                    defer allocator.free(nodes);
                    std.log.info("dht: saving {d} nodes to DB", .{nodes.len});
                    dp.saveNodes(nodes) catch |err| {
                        std.log.err("dht: failed to save nodes: {s}: {s}", .{ @errorName(err), dp.lastErrorMessage() });
                    };
                    dp.saveNodeId(engine.own_id) catch |err| {
                        std.log.err("dht: failed to save node ID: {s}: {s}", .{ @errorName(err), dp.lastErrorMessage() });
                    };
                } else |err| {
                    std.log.err("dht: failed to export nodes: {s}", .{@errorName(err)});
                }
            } else {
                std.log.warn("dht: no persistence DB, nodes not saved", .{});
            }
            engine.deinit();
            allocator.destroy(engine);
        }
        if (self.persist) |*dp| dp.deinit();
        if (self.db) |d| _ = sqlite.sqlite3_close(d);
    }
};

/// c-ares reads system DNS configuration when it opens a channel. Create both
/// executors during startup so no request has to load that configuration.
fn initLinuxDns(session_manager: anytype, files: *const varuna.io.dns.files.Snapshot, mode: varuna.io.dns.Mode) !void {
    const http = try session_manager.ensureTrackerExecutor();
    const udp = try session_manager.ensureUdpTrackerExecutor();
    const endpoint = varuna.io.dns.varlink.endpoint;
    http.dns_resolver.configure(files, mode, endpoint);
    udp.dns_resolver.configure(files, mode, endpoint);
}

/// Create the DHT persistence database, load persisted state, and create the
/// DHT engine. Wires the engine into `shared_el.dht_engine` on success.
fn initDht(
    allocator: std.mem.Allocator,
    shared_el: anytype,
    cfg: varuna.config.Config,
    dht_configured: bool,
    stdout: *std.Io.Writer,
) !DhtState {
    var state = DhtState{};
    errdefer state.deinit(allocator);

    // Open DHT DB — separate file so it can be blown away independently
    // from torrent resume state.
    {
        var dht_db_buf: [1024]u8 = undefined;
        const dht_db_path = resolveDbPath(&dht_db_buf, null, "dht.db");
        if (dht_db_path) |db_path| {
            const flags = sqlite.SQLITE_OPEN_READWRITE | sqlite.SQLITE_OPEN_CREATE | sqlite.SQLITE_OPEN_FULLMUTEX;
            if (sqlite.sqlite3_open_v2(db_path, &state.db, flags, null) != sqlite.SQLITE_OK) {
                if (state.db) |d| _ = sqlite.sqlite3_close(d);
                state.db = null;
            }
            // DHT data is ephemeral — trade durability for speed.
            if (state.db) |d| {
                _ = sqlite.sqlite3_exec(d, "PRAGMA synchronous = OFF", null, null, null);
                _ = sqlite.sqlite3_exec(d, "PRAGMA journal_mode = MEMORY", null, null, null);
            }
        } else |_| {}
    }

    if (state.db) |db| {
        if (varuna.dht.persistence.DhtPersistence.init(db)) |dp| {
            state.persist = dp;
        } else |_| {}
    }

    const dht_node_id: [20]u8 = blk: {
        if (state.persist) |*dp| {
            if (dp.loadNodeId() catch null) |saved_id| {
                break :blk saved_id;
            }
        }
        break :blk varuna.dht.node_id.generateRandom(&shared_el.random);
    };

    // Keep the engine available when an API override turns it off.
    if (cfg.network.dht or dht_configured) {
        const engine = varuna.dht.DhtEngine.create(allocator, &shared_el.random, dht_node_id) catch |err| {
            try stdout.print("warning: failed to create DHT engine: {s}\n", .{@errorName(err)});
            try stdout.flush();
            return state;
        };
        state.engine = engine;
        engine.enabled = cfg.network.dht;
        engine.listen_port = shared_el.port;
        engine.max_packets_per_second = cfg.network.dht_max_packets_per_second;

        // Load persisted routing table nodes — skip slow bootstrap if we have enough
        if (state.persist) |*dp| {
            if (dp.loadNodes(allocator)) |saved_nodes| {
                defer allocator.free(saved_nodes);
                engine.loadPersistedNodes(saved_nodes);
                if (saved_nodes.len > 0) {
                    try stdout.print("dht: loaded {d} persisted nodes\n", .{saved_nodes.len});
                    try stdout.flush();
                }
            } else |_| {}
        }

        // Wire the DHT engine into the shared event loop before starting the UDP socket.
        shared_el.dht_engine = engine;
    }

    return state;
}

/// Create and configure a SessionManager from the loaded config.
fn initSessionManager(
    comptime IO: type,
    allocator: std.mem.Allocator,
    shared_el: *varuna.io.event_loop.EventLoopOf(IO),
    cfg: varuna.config.Config,
    resume_db_path: [*:0]const u8,
) varuna.daemon.session_manager.SessionManagerOf(IO) {
    var sm = varuna.daemon.session_manager.SessionManagerOf(IO).init(allocator);
    sm.shared_event_loop = shared_el;
    sm.port = shared_el.port;
    sm.max_peers = cfg.network.max_peers;
    sm.hasher_threads = cfg.performance.hasher_threads;
    sm.resume_db_path = resume_db_path;
    sm.masquerade_as = cfg.network.masquerade_as;
    sm.disable_trackers = cfg.network.disable_trackers;
    sm.default_announce_interval = cfg.network.default_announce_interval;
    sm.min_announce_interval = cfg.network.min_announce_interval;
    if (cfg.storage.data_dir) |dir| sm.default_save_path = dir;
    sm.temp_path = cfg.storage.temp_path;
    sm.temp_path_enabled = cfg.storage.temp_path_enabled;
    // Apply queue config from TOML
    sm.queue_manager.config = .{
        .enabled = cfg.daemon.queueing_enabled,
        .max_active_downloads = cfg.daemon.max_active_downloads,
        .max_active_uploads = cfg.daemon.max_active_uploads,
        .max_active_torrents = cfg.daemon.max_active_torrents,
    };

    // Apply share ratio / seeding time limits from config
    sm.max_ratio_enabled = cfg.daemon.max_ratio_enabled;
    sm.max_ratio = cfg.daemon.max_ratio;
    sm.max_ratio_act = cfg.daemon.max_ratio_act;
    sm.max_seeding_time_enabled = cfg.daemon.max_seeding_time_enabled;
    sm.max_seeding_time = cfg.daemon.max_seeding_time;
    return sm;
}

fn loadSavedPreferences(arena: std.mem.Allocator, path: [*:0]const u8) !varuna.daemon.preferences.Update {
    var store = try varuna.storage.torrent_store.TorrentStore.open(path);
    defer store.close();
    return store.loadPreferences(arena);
}

fn restoreState(session_manager: anytype) !void {
    try session_manager.loadCategoriesAndTags();
    try session_manager.restoreTorrents();
}

/// The WebAPI listens on the sockets of systemd, or else where `api_bind` and
/// `api_device` say. Nothing in `[network]` holds for it.
fn initApiServer(
    comptime IO: type,
    allocator: std.mem.Allocator,
    shared_el: *varuna.io.event_loop.EventLoopOf(IO),
    cfg: varuna.config.Config,
    systemd_fds: ?[]const posix.fd_t,
) !varuna.rpc.server.ApiServerOf(IO) {
    const ApiServer = varuna.rpc.server.ApiServerOf(IO);
    const daemon = &cfg.daemon;

    var server = if (systemd_fds) |fds| server: {
        if (daemon.api_bind != null or daemon.api_device != null) {
            std.log.warn("the WebAPI uses the sockets of systemd, so daemon.api_bind and daemon.api_device are ignored", .{});
        }
        break :server try ApiServer.initWithFds(allocator, &shared_el.io, fds);
    } else server: {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        var problem: []const u8 = "";
        const places = varuna.rpc.listen_places.resolve(arena.allocator(), daemon.api_bind, daemon.api_device, daemon.api_port, &problem) catch |err| {
            if (err == error.InvalidApiPlace) std.log.err("{s}", .{problem});
            return err;
        };
        if (varuna.rpc.listen_places.isWiderThanBefore(places, cfg.network.bind_device)) {
            std.log.warn("the WebAPI listens on all networks. network.bind_device does not hold for it any more. To have it only there again, set daemon.api_device = \"{s}\"", .{cfg.network.bind_device.?});
        }
        break :server try ApiServer.initAt(allocator, &shared_el.io, places);
    };
    if (server.isRemote() and std.mem.eql(u8, daemon.api_password, (varuna.config.Config.Daemon{}).api_password)) {
        std.log.warn("other machines can connect to the WebAPI, and its password is the default one. Set daemon.api_password", .{});
    }
    return server;
}

// Global state for handler dispatch (Zig fn pointers can't capture state)
const ApiHandlerDispatch = struct {
    ctx: *anyopaque,
    handle: *const fn (*anyopaque, std.mem.Allocator, varuna.rpc.server.Request) varuna.rpc.server.Response,
};

var api_handler_global: ?ApiHandlerDispatch = null;

fn setGlobalApiHandler(comptime IO: type, handler: *varuna.rpc.handlers.ApiHandlerOf(IO)) void {
    api_handler_global = .{
        .ctx = handler,
        .handle = struct {
            fn handle(
                ctx: *anyopaque,
                allocator: std.mem.Allocator,
                request: varuna.rpc.server.Request,
            ) varuna.rpc.server.Response {
                const typed_handler: *varuna.rpc.handlers.ApiHandlerOf(IO) = @ptrCast(@alignCast(ctx));
                return typed_handler.handle(allocator, request);
            }
        }.handle,
    };
}

fn globalApiHandler(allocator: std.mem.Allocator, request: varuna.rpc.server.Request) varuna.rpc.server.Response {
    if (api_handler_global) |dispatch| {
        return dispatch.handle(dispatch.ctx, allocator, request);
    }
    return .{ .status = 500, .body = "{\"error\":\"handler not initialized\"}" };
}
