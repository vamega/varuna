const std = @import("std");
const Shell = @import("shell.zig");
const api_compat = @import("api_compat.zig");
const mutants = @import("mutants.zig");

const fs = @import("fs_compat");
const thread = @import("thread_compat");

fn processIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn wallNow() std.Io.Timestamp {
    return std.Io.Timestamp.now(processIo(), .real);
}

fn wallTimestamp() i64 {
    return wallNow().toSeconds();
}

fn wallMilliTimestamp() i64 {
    return wallNow().toMilliseconds();
}

fn wallNanoTimestamp() u64 {
    return @intCast(wallNow().toNanoseconds());
}

const default_torrents = [_]TorrentSource{
    .{
        .name = "proxmox-backup-server-4.2-1",
        .source = "https://distrowatch.com/dwres/torrents/proxmox-backup-server_4.2-1.iso.torrent",
    },
    .{
        .name = "ubuntu-26.04-desktop",
        .source = "https://distrowatch.com/dwres/torrents/ubuntu-26.04-desktop-amd64.iso.torrent",
    },
    .{
        .name = "deepin-desktop-community-25.1.0",
        .source = "https://distrowatch.com/dwres/torrents/deepin-desktop-community-25.1.0-amd64.iso.torrent",
    },
};

const TorrentSource = struct {
    name: []const u8,
    source: []const u8,
};

const DaemonPorts = struct {
    peer: u16,
    api: u16,
};

const SwarmPorts = struct {
    tracker: u16,
    seed_peer: u16,
    seed_api: u16,
    download_peer: u16,
    download_api: u16,
};

/// Ports the user chose. Null ones are picked when the swarm starts.
const SwarmPortChoices = struct {
    tracker: ?u16 = null,
    seed_peer: ?u16 = null,
    seed_api: ?u16 = null,
    download_peer: ?u16 = null,
    download_api: ?u16 = null,

    /// Uses five consecutive ports from `port_base`, or free ones if null.
    fn fromBase(port_base: ?u16) SwarmPortChoices {
        const base = port_base orelse return .{};
        return .{
            .tracker = base,
            .seed_peer = base + 1,
            .seed_api = base + 2,
            .download_peer = base + 3,
            .download_api = base + 4,
        };
    }

    fn resolve(self: SwarmPortChoices, shell: *Shell) !SwarmPorts {
        var ports: SwarmPorts = undefined;
        // Claim every chosen port first, so none is picked for another role.
        inline for (@typeInfo(SwarmPorts).@"struct".field_names) |name| {
            if (@field(self, name)) |port| shell.ports.reserve(port);
        }
        inline for (@typeInfo(SwarmPorts).@"struct".field_names) |name| {
            @field(ports, name) = try shell.portOrFree(@field(self, name));
        }
        return ports;
    }
};

const SwarmConfig = struct {
    backend: []const u8 = "io_uring",
    runtime_backend: []const u8 = "io_uring",
    transport: []const u8 = "tcp_and_utp",
    payload_bytes: u64 = 0,
    piece_length: ?u64 = null,
    /// Daemons that have the whole torrent.
    seeders: u32 = 1,
    timeout_seconds: u64 = 60,
    work_dir: ?[]const u8 = null,
    ports: SwarmPortChoices = .{},
    skip_build: bool = false,
    strace_dir: ?[]const u8 = null,
    zig_exe: []const u8 = "zig",
    build_extra_args: []const []const u8 = &.{},
};

const SwarmResult = struct {
    status: []const u8,
    work_dir: []const u8,
    elapsed_seconds: f64,
    transfer_seconds: f64,
    payload_bytes: u64,
    tracker_log: []const u8,
    seed_log: []const u8,
    download_log: []const u8,
};

const RealConfig = struct {
    transport: []const u8 = "tcp_and_utp",
    backend: []const u8 = "io_uring",
    runtime_backend: []const u8 = "io_uring",
    duration_seconds: u64 = 600,
    out_dir: ?[]const u8 = null,
    data_dir: ?[]const u8 = null,
    api_port: ?u16 = null,
    peer_port: ?u16 = null,
    zig_exe: []const u8 = "zig",
    skip_build: bool = false,
    build_extra_args: []const []const u8 = &.{},
    torrents: []const TorrentSource = &default_torrents,
};

const ParsedRealConfig = struct {
    config: RealConfig,
    torrents: std.ArrayList(TorrentSource),

    fn deinit(self: *ParsedRealConfig, allocator: std.mem.Allocator) void {
        allocator.free(self.config.build_extra_args);
        self.torrents.deinit(allocator);
    }
};

const RealRunSummary = struct {
    client: []const u8,
    transport: []const u8,
    out_dir: []const u8,
    elapsed_seconds: f64,
    downloaded: u64,
    total_size: u64,
    complete_count: usize,
    torrent_count: usize,

    fn avgMiBps(self: RealRunSummary) f64 {
        if (self.elapsed_seconds <= 0) return 0;
        return @as(f64, @floatFromInt(self.downloaded)) / 1048576.0 / self.elapsed_seconds;
    }
};

const ClientKind = enum {
    varuna,
    qbittorrent,

    fn label(self: ClientKind) []const u8 {
        return switch (self) {
            .varuna => "varuna",
            .qbittorrent => "qbittorrent",
        };
    }
};

const ParsedParityConfig = struct {
    base: RealConfig,
    transports: std.ArrayList([]const u8),
    clients: std.ArrayList(ClientKind),
    torrents: std.ArrayList(TorrentSource),

    fn deinit(self: *ParsedParityConfig, allocator: std.mem.Allocator) void {
        allocator.free(self.base.build_extra_args);
        self.transports.deinit(allocator);
        self.clients.deinit(allocator);
        self.torrents.deinit(allocator);
    }
};

const DockerConformanceConfig = struct {
    timeout_seconds: u64 = 180,
    poll_interval_seconds: u64 = 3,
    compose_file: ?[]const u8 = null,
    skip_build: bool = false,
    zig_exe: []const u8 = "zig",
};

const ConformanceReport = struct {
    shell: *Shell,
    tests: std.ArrayList([]const u8) = .empty,
    pass_count: usize = 0,
    fail_count: usize = 0,

    fn deinit(self: *ConformanceReport) void {
        self.tests.deinit(self.shell.allocator);
    }

    fn pass(self: *ConformanceReport, label: []const u8) !void {
        std.debug.print("[conformance] PASS: {s}\n", .{label});
        self.pass_count += 1;
        try self.tests.append(self.shell.allocator, try self.shell.fmt("PASS: {s}", .{label}));
    }

    fn fail(self: *ConformanceReport, label: []const u8) !void {
        std.debug.print("[conformance] FAIL: {s}\n", .{label});
        self.fail_count += 1;
        try self.tests.append(self.shell.allocator, try self.shell.fmt("FAIL: {s}", .{label}));
    }
};

const TorrentSnapshot = struct {
    hash: []const u8 = "",
    name: []const u8 = "",
    progress: f64 = 0,
    downloaded: u64 = 0,
    wasted: u64 = 0,
    total_size: u64 = 0,
    dl_speed: u64 = 0,
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    var shell = try Shell.init(allocator, init.minimal, init.io);
    defer shell.deinit();

    var args_arena = std.heap.ArenaAllocator.init(allocator);
    defer args_arena.deinit();
    const args = try allocArgs(args_arena.allocator(), init.minimal);

    if (args.len < 2 or std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h")) {
        printUsage();
        return;
    }

    if (std.mem.eql(u8, args[1], "swarm")) {
        const config = try parseSwarmConfig(&shell, args[2..]);
        defer allocator.free(config.build_extra_args);
        const result = try runSwarm(&shell, config);
        std.debug.print(
            \\swarm demo succeeded
            \\backend: {s}
            \\transport_mode: {s}
            \\payload_bytes: {d}
            \\transfer_seconds: {d:.3}
            \\work dir: {s}
            \\tracker log: {s}
            \\seed log: {s}
            \\download log: {s}
            \\
        , .{
            config.runtime_backend,
            config.transport,
            result.payload_bytes,
            result.transfer_seconds,
            result.work_dir,
            result.tracker_log,
            result.seed_log,
            result.download_log,
        });
    } else if (std.mem.eql(u8, args[1], "backend-swarm")) {
        try runBackendSwarmMatrix(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "real-torrents")) {
        try runRealTorrents(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "real-torrent-parity")) {
        try runRealTorrentParity(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "tracker")) {
        try runTrackerCommand(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "setup-worktree")) {
        try runSetupWorktree(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "validate-strace")) {
        try runValidateStrace(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "large-transfer")) {
        try runLargeTransfer(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "daemon-swarm")) {
        try runDaemonSwarm(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "daemon-seed")) {
        try runDaemonSeed(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "web-seed")) {
        try runWebSeed(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "ctl")) {
        try runCtl(&shell);
    } else if (std.mem.eql(u8, args[1], "selective-download")) {
        try runSelectiveDownload(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "e2e-downloads")) {
        try runE2eDownloads(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "docker-conformance")) {
        try runDockerConformance(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "api-compat")) {
        try api_compat.run(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "magnets")) {
        try runMagnets(&shell);
    } else if (std.mem.eql(u8, args[1], "mutants")) {
        try mutants.run(&shell, args[2..]);
    } else {
        std.debug.print("unknown automation command: {s}\n", .{args[1]});
        printUsage();
        return error.InvalidArgument;
    }
}

fn allocArgs(allocator: std.mem.Allocator, init: std.process.Init.Minimal) ![]const []const u8 {
    const raw_args = try init.args.toSlice(allocator);
    const args = try allocator.alloc([]const u8, raw_args.len);
    for (raw_args, 0..) |arg, i| {
        args[i] = arg;
    }
    return args;
}

fn printUsage() void {
    std.debug.print(
        \\usage: varuna-automation <command> [options]
        \\
        \\commands:
        \\  swarm          run one local tracker/seeder/downloader transfer
        \\  backend-swarm  run the local swarm transfer across IO backends
        \\  real-torrents  run a real-public-torrent Varuna performance sample
        \\  real-torrent-parity compare Varuna and qBittorrent public-torrent samples
        \\  tracker        run opentracker with an optional whitelist
        \\  setup-worktree prepare a git worktree for Varuna development
        \\  validate-strace validate strace -c output against daemon IO policy
        \\  large-transfer run daemon transfer stress cases
        \\  daemon-swarm   run tools-seeder to daemon-downloader smoke test
        \\  daemon-seed    verify daemon can serve after completing a download
        \\  web-seed       run the BEP 19 web seed integration scenarios
        \\  ctl            run varuna-ctl against a real daemon
        \\  selective-download run selective file priority integration scenario
        \\  e2e-downloads  run public-torrent daemon e2e checks
        \\  docker-conformance run Docker qBittorrent cross-client tests
        \\  api-compat     compare the WebAPI with qBittorrent's
        \\  magnets        download from a magnet link, also from and to qBittorrent
        \\  mutants        seed known bugs and report the ones the tests miss
        \\
        \\real-torrents useful options:
        \\  --duration <seconds>      default 600
        \\  --torrent <name=url|path> add one torrent source; defaults to Proxmox, Ubuntu 26, Deepin
        \\  --transport <mode>        tcp_and_utp, tcp_only, or utp_only
        \\  --out-dir <path>          default perf/output/real-torrents-<timestamp>
        \\
    , .{});
}

fn parseSwarmConfig(shell: *Shell, args: []const []const u8) !SwarmConfig {
    const base_ports = SwarmPortChoices.fromBase(try shell.envPort("PORT_BASE"));
    var config = SwarmConfig{
        .backend = shell.envString("IO_BACKEND", "io_uring"),
        .runtime_backend = shell.envString("RUNTIME_IO_BACKEND", shell.envString("IO_BACKEND", "io_uring")),
        .transport = normalizeTransport(shell.envString("TRANSPORT_MODE", "tcp_and_utp")),
        .payload_bytes = try shell.envInt(u64, "PAYLOAD_BYTES", 0),
        .piece_length = if (shell.envOpt("PIECE_LENGTH")) |raw| try std.fmt.parseInt(u64, raw, 10) else null,
        .seeders = try shell.envInt(u32, "SEEDERS", 1),
        .timeout_seconds = try shell.envInt(u64, "TIMEOUT", 60),
        .work_dir = shell.envOpt("WORK_DIR"),
        .ports = .{
            .tracker = try shell.envPort("TRACKER_PORT") orelse base_ports.tracker,
            .seed_peer = try shell.envPort("SEED_PORT") orelse base_ports.seed_peer,
            .seed_api = try shell.envPort("SEED_API_PORT") orelse base_ports.seed_api,
            .download_peer = try shell.envPort("DOWNLOAD_PORT") orelse base_ports.download_peer,
            .download_api = try shell.envPort("DOWNLOAD_API_PORT") orelse base_ports.download_api,
        },
        .skip_build = std.mem.eql(u8, shell.envString("SKIP_BUILD", "0"), "1"),
        .strace_dir = shell.envOpt("VARUNA_STRACE_DIR"),
        .zig_exe = shell.envString("ZIG_EXE", "zig"),
        .build_extra_args = try splitWords(shell.allocator, shell.envString("ZIG_BUILD_EXTRA_ARGS", "")),
    };

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--backend")) {
            i += 1;
            config.backend = args[i];
            config.runtime_backend = args[i];
        } else if (std.mem.eql(u8, args[i], "--runtime-backend")) {
            i += 1;
            config.runtime_backend = args[i];
        } else if (std.mem.eql(u8, args[i], "--transport")) {
            i += 1;
            config.transport = normalizeTransport(args[i]);
        } else if (std.mem.eql(u8, args[i], "--payload-bytes")) {
            i += 1;
            config.payload_bytes = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--piece-length")) {
            i += 1;
            config.piece_length = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--timeout")) {
            i += 1;
            config.timeout_seconds = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--work-dir")) {
            i += 1;
            config.work_dir = args[i];
        } else if (std.mem.eql(u8, args[i], "--port-base")) {
            i += 1;
            config.ports = .fromBase(try std.fmt.parseInt(u16, args[i], 10));
        } else if (std.mem.eql(u8, args[i], "--tracker-port")) {
            i += 1;
            config.ports.tracker = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--seed-port")) {
            i += 1;
            config.ports.seed_peer = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--seed-api-port")) {
            i += 1;
            config.ports.seed_api = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--download-port")) {
            i += 1;
            config.ports.download_peer = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--download-api-port")) {
            i += 1;
            config.ports.download_api = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--skip-build")) {
            config.skip_build = true;
        } else if (std.mem.eql(u8, args[i], "--strace-dir")) {
            i += 1;
            config.strace_dir = args[i];
        } else if (std.mem.eql(u8, args[i], "--zig-exe")) {
            i += 1;
            config.zig_exe = args[i];
        } else {
            std.debug.print("unknown swarm option: {s}\n", .{args[i]});
            return error.InvalidArgument;
        }
    }

    try validateTransport(config.transport);
    return config;
}

fn runBackendSwarmMatrix(shell: *Shell, args: []const []const u8) !void {
    var mode = shell.envString("SWARM_MATRIX_MODE", "test");
    var backends_raw = shell.envString("BACKENDS", "io_uring epoll_posix epoll_mmap");
    var runs = try shell.envInt(u32, "RUNS", 1);
    var payload_bytes = try shell.envInt(u64, "PAYLOAD_BYTES", if (std.mem.eql(u8, mode, "perf")) 16 * 1024 * 1024 else 1024 * 1024);
    var timeout_seconds = try shell.envInt(u64, "TIMEOUT", if (std.mem.eql(u8, mode, "perf")) 180 else 90);
    var port_base = try shell.envPort("PORT_BASE");
    var out_dir = shell.envOpt("OUT_DIR");
    var zig_exe = shell.envString("ZIG_EXE", "zig");

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--mode")) {
            i += 1;
            mode = args[i];
        } else if (std.mem.eql(u8, args[i], "--backends")) {
            i += 1;
            backends_raw = args[i];
        } else if (std.mem.eql(u8, args[i], "--runs")) {
            i += 1;
            runs = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--payload-bytes")) {
            i += 1;
            payload_bytes = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--timeout")) {
            i += 1;
            timeout_seconds = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--out-dir")) {
            i += 1;
            out_dir = args[i];
        } else if (std.mem.eql(u8, args[i], "--port-base")) {
            i += 1;
            port_base = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--zig-exe")) {
            i += 1;
            zig_exe = args[i];
        } else {
            std.debug.print("unknown backend-swarm option: {s}\n", .{args[i]});
            return error.InvalidArgument;
        }
    }

    if (!std.mem.eql(u8, mode, "test") and !std.mem.eql(u8, mode, "perf")) return error.InvalidArgument;
    if (runs == 0) return error.InvalidArgument;
    if (std.mem.eql(u8, mode, "test") and runs != 1) return error.InvalidArgument;

    const backends = try splitWords(shell.allocator, backends_raw);
    defer shell.allocator.free(backends);
    if (backends.len == 0) return error.InvalidArgument;

    const dir = out_dir orelse try shell.fmt(
        "perf/output/{s}-{d}",
        .{ if (std.mem.eql(u8, mode, "perf")) "backend-swarm-perf" else "backend-swarm", wallTimestamp() },
    );
    try shell.makePath(dir);
    const summary_path = try shell.path(&.{ dir, "summary.tsv" });

    if (std.mem.eql(u8, mode, "perf")) {
        try shell.writeFile(summary_path, "run\tbackend\tstatus\telapsed_seconds\ttransfer_seconds\tpayload_bytes\tthroughput_mib_s\twork_dir\tlog\n");
    } else {
        try shell.writeFile(summary_path, "backend\tstatus\telapsed_seconds\ttransfer_seconds\tpayload_bytes\twork_dir\n");
    }

    var matrix_index: u16 = 0;
    var run: u32 = 1;
    while (run <= runs) : (run += 1) {
        for (backends) |backend| {
            const work_parent = if (std.mem.eql(u8, mode, "perf"))
                try shell.path(&.{ dir, try shell.fmt("run-{d}", .{run}), backend })
            else
                try shell.path(&.{ dir, backend });
            try shell.makePath(work_parent);
            const work_dir = try shell.path(&.{ work_parent, "work" });
            const run_log = try shell.path(&.{ work_parent, "run.log" });
            const run_port_base = if (port_base) |base| base + matrix_index * 10 else null;
            matrix_index += 1;

            const config = SwarmConfig{
                .backend = backend,
                .runtime_backend = backend,
                .payload_bytes = payload_bytes,
                .timeout_seconds = timeout_seconds,
                .work_dir = work_dir,
                .ports = .fromBase(run_port_base),
                .skip_build = false,
                .zig_exe = zig_exe,
                .build_extra_args = try splitWords(shell.allocator, shell.envString("ZIG_BUILD_EXTRA_ARGS", "")),
            };
            defer shell.allocator.free(config.build_extra_args);

            try shell.writeFile(run_log, try shell.fmt(
                "backend={s}\nwork_dir={s}\n",
                .{ backend, work_dir },
            ));
            const result = try runSwarm(shell, config);
            try shell.appendFile(run_log, try shell.fmt(
                "status={s}\nelapsed_seconds={d:.3}\ntransfer_seconds={d:.3}\npayload_bytes={d}\ntracker_log={s}\nseed_log={s}\ndownload_log={s}\n",
                .{
                    result.status,
                    result.elapsed_seconds,
                    result.transfer_seconds,
                    result.payload_bytes,
                    result.tracker_log,
                    result.seed_log,
                    result.download_log,
                },
            ));
            const throughput = if (result.transfer_seconds > 0)
                @as(f64, @floatFromInt(result.payload_bytes)) / 1048576.0 / result.transfer_seconds
            else
                0;

            const line = if (std.mem.eql(u8, mode, "perf"))
                try shell.fmt("{d}\t{s}\t{s}\t{d:.3}\t{d:.3}\t{d}\t{d:.3}\t{s}\t{s}\n", .{
                    run,
                    backend,
                    result.status,
                    result.elapsed_seconds,
                    result.transfer_seconds,
                    result.payload_bytes,
                    throughput,
                    result.work_dir,
                    run_log,
                })
            else
                try shell.fmt("{s}\t{s}\t{d:.3}\t{d:.3}\t{d}\t{s}\n", .{
                    backend,
                    result.status,
                    result.elapsed_seconds,
                    result.transfer_seconds,
                    result.payload_bytes,
                    result.work_dir,
                });
            try shell.appendFile(summary_path, line);
        }
    }

    const summary = try fs.cwd().readFileAlloc(shell.allocator, summary_path, 1024 * 1024);
    defer shell.allocator.free(summary);
    std.debug.print("{s}", .{summary});
}

fn runSwarm(shell: *Shell, config: SwarmConfig) !SwarmResult {
    const start_seconds = Shell.nowSeconds();
    if (!config.skip_build) try buildForBackend(shell, config.zig_exe, config.backend, config.build_extra_args);

    const work_dir = if (config.work_dir) |dir| try shell.absPath(dir) else try shell.createTempDir("varuna-swarm");
    try shell.makePath(work_dir);
    const seed_root = try shell.path(&.{ work_dir, "seed-root" });
    const download_root = try shell.path(&.{ work_dir, "download-root" });
    const tracker_dir = try shell.path(&.{ work_dir, "tracker" });
    const seed_daemon_dir = try shell.path(&.{ work_dir, "seed-daemon" });
    const download_daemon_dir = try shell.path(&.{ work_dir, "download-daemon" });
    try shell.makePath(seed_root);
    try shell.makePath(download_root);
    try shell.makePath(tracker_dir);
    try shell.makePath(seed_daemon_dir);
    try shell.makePath(download_daemon_dir);

    const payload_path = try shell.path(&.{ seed_root, "fixture.bin" });
    const torrent_path = try shell.path(&.{ work_dir, "fixture.torrent" });
    const payload_size = try createPayload(payload_path, config.payload_bytes);

    const ports = try config.ports.resolve(shell);
    const tracker_port = ports.tracker;
    const seed_ports = DaemonPorts{ .peer = ports.seed_peer, .api = ports.seed_api };
    const download_ports = DaemonPorts{ .peer = ports.download_peer, .api = ports.download_api };

    const tracker_url = try shell.fmt("http://127.0.0.1:{d}/announce", .{tracker_port});
    try createTorrent(shell, payload_path, torrent_path, tracker_url, null, config.piece_length);

    const inspect = try shell.execCapture(&.{
        try shell.path(&.{ shell.root, "zig-out/bin/varuna-tools" }),
        "inspect",
        torrent_path,
    }, .{});
    defer inspect.deinit(shell.allocator);
    const info_hash = try parseInfoHash(shell, inspect.stdout);

    var tracker = try startTracker(shell, tracker_dir, tracker_port, info_hash);
    defer tracker.stop();

    try writeDaemonConfig(shell, seed_daemon_dir, seed_root, config.runtime_backend, config.transport, seed_ports, false);
    try writeDaemonConfig(shell, download_daemon_dir, download_root, config.runtime_backend, config.transport, download_ports, false);

    var seed_daemons = std.ArrayList(Shell.ManagedProcess).empty;
    defer {
        for (seed_daemons.items) |*daemon| daemon.stop();
        seed_daemons.deinit(shell.allocator);
    }
    const encoded_seed_root = try urlEncode(shell, seed_root);
    for (0..@max(1, config.seeders)) |i| {
        var api_port = seed_ports.api;
        var dir = seed_daemon_dir;
        if (i > 0) {
            dir = try shell.path(&.{ work_dir, try shell.fmt("seed-daemon-{d}", .{i + 1}) });
            try shell.makePath(dir);
            const more = DaemonPorts{ .peer = try shell.portOrFree(null), .api = try shell.portOrFree(null) };
            try writeDaemonConfig(shell, dir, seed_root, config.runtime_backend, config.transport, more, false);
            api_port = more.api;
        }
        try seed_daemons.append(shell.allocator, try startDaemon(shell, dir, "seed", config.strace_dir));
        try shell.waitForService(&seed_daemons.items[i], api_port, 20_000);
        const sid = try apiLogin(shell, api_port);
        try apiPostTorrent(shell, api_port, sid, torrent_path, encoded_seed_root);
        try apiPostForm(shell, api_port, sid, "/api/v2/torrents/recheck", try shell.fmt("hashes={s}", .{info_hash}));
        try waitForFirstTorrentComplete(shell, api_port, sid, 30);
    }

    var download_daemon = try startDaemon(shell, download_daemon_dir, "download", config.strace_dir);
    defer download_daemon.stop();
    try shell.waitForService(&download_daemon, download_ports.api, 20_000);
    const download_sid = try apiLogin(shell, download_ports.api);
    const encoded_download_root = try urlEncode(shell, download_root);
    try apiPostTorrent(shell, download_ports.api, download_sid, torrent_path, encoded_download_root);

    const transfer_start = Shell.nowSeconds();
    var completed = false;
    var progress: f64 = 0;
    const deadline = wallTimestamp() + @as(i64, @intCast(config.timeout_seconds));
    while (wallTimestamp() < deadline) {
        const snapshots = try apiTorrentSnapshots(shell, download_ports.api, download_sid);
        defer freeSnapshots(shell.allocator, snapshots);
        if (snapshots.len > 0) {
            progress = snapshots[0].progress;
            if (progress >= 1.0) {
                completed = true;
                break;
            }
        }
        thread.sleep(100 * std.time.ns_per_ms);
    }

    if (!completed) {
        std.debug.print("download timed out after {d}s at progress {d:.4}; work_dir={s}\n", .{
            config.timeout_seconds,
            progress,
            work_dir,
        });
        Shell.printTail(try shell.path(&.{ seed_daemon_dir, "seed.stderr.log" }), 20);
        Shell.printTail(try shell.path(&.{ download_daemon_dir, "download.stderr.log" }), 20);
        return error.Timeout;
    }

    const transfer_seconds = Shell.nowSeconds() - transfer_start;
    std.debug.print("{d} seeder(s): {d:.1} MiB/s\n", .{ config.seeders, @as(f64, @floatFromInt(payload_size)) / (1024 * 1024) / transfer_seconds });
    try printReceived(shell, download_ports.api, download_sid, "swarm");
    try shell.exec(&.{ "cmp", payload_path, try shell.path(&.{ download_root, "fixture.bin" }) }, .{});

    return .{
        .status = "pass",
        .work_dir = work_dir,
        .elapsed_seconds = Shell.nowSeconds() - start_seconds,
        .transfer_seconds = transfer_seconds,
        .payload_bytes = payload_size,
        .tracker_log = try shell.path(&.{ tracker_dir, "stderr.log" }),
        .seed_log = try shell.path(&.{ seed_daemon_dir, "seed.stderr.log" }),
        .download_log = try shell.path(&.{ download_daemon_dir, "download.stderr.log" }),
    };
}

fn waitForFirstTorrentComplete(shell: *Shell, port: u16, sid: []const u8, timeout_seconds: u64) !void {
    const deadline = wallTimestamp() + @as(i64, @intCast(timeout_seconds));
    var progress: f64 = 0;
    while (wallTimestamp() < deadline) {
        const snapshots = try apiTorrentSnapshots(shell, port, sid);
        defer freeSnapshots(shell.allocator, snapshots);
        if (snapshots.len > 0) {
            progress = snapshots[0].progress;
            if (progress >= 1.0) return;
        }
        thread.sleep(std.time.ns_per_s);
    }
    std.debug.print("timed out waiting for seeder to become complete (progress={d:.4})\n", .{progress});
    return error.Timeout;
}

/// The torrent is complete. Show how much came more than once.
fn printReceived(shell: *Shell, port: u16, sid: []const u8, label: []const u8) !void {
    thread.sleep(std.time.ns_per_s); // for what is still on its way
    const snapshots = try apiTorrentSnapshots(shell, port, sid);
    defer freeSnapshots(shell.allocator, snapshots);
    if (snapshots.len != 1) return error.UnexpectedJson;
    const got = snapshots[0];
    std.debug.print("{s}: downloaded {d} + wasted {d} of {d} bytes\n", .{ label, got.downloaded, got.wasted, got.total_size });
}

fn parseRealConfig(shell: *Shell, args: []const []const u8) !ParsedRealConfig {
    var config = RealConfig{
        .transport = shell.envString("TRANSPORT_MODE", "tcp_and_utp"),
        .backend = shell.envString("IO_BACKEND", "io_uring"),
        .runtime_backend = shell.envString("RUNTIME_IO_BACKEND", shell.envString("IO_BACKEND", "io_uring")),
        .duration_seconds = try shell.envInt(u64, "DURATION", 600),
        .out_dir = shell.envOpt("OUT_DIR"),
        .data_dir = shell.envOpt("DATA_DIR"),
        .api_port = try shell.envPort("API_PORT"),
        .peer_port = try shell.envPort("PEER_PORT"),
        .zig_exe = shell.envString("ZIG_EXE", "zig"),
        .skip_build = std.mem.eql(u8, shell.envString("SKIP_BUILD", "0"), "1"),
        .build_extra_args = try splitWords(shell.allocator, shell.envString("ZIG_BUILD_EXTRA_ARGS", "")),
    };
    errdefer shell.allocator.free(config.build_extra_args);

    var torrents = std.ArrayList(TorrentSource).empty;
    errdefer torrents.deinit(shell.allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--duration")) {
            i += 1;
            config.duration_seconds = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--transport")) {
            i += 1;
            config.transport = args[i];
        } else if (std.mem.eql(u8, args[i], "--backend")) {
            i += 1;
            config.backend = args[i];
            config.runtime_backend = args[i];
        } else if (std.mem.eql(u8, args[i], "--runtime-backend")) {
            i += 1;
            config.runtime_backend = args[i];
        } else if (std.mem.eql(u8, args[i], "--out-dir")) {
            i += 1;
            config.out_dir = args[i];
        } else if (std.mem.eql(u8, args[i], "--data-dir")) {
            i += 1;
            config.data_dir = args[i];
        } else if (std.mem.eql(u8, args[i], "--api-port")) {
            i += 1;
            config.api_port = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--peer-port")) {
            i += 1;
            config.peer_port = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--torrent")) {
            i += 1;
            try torrents.append(shell.allocator, try parseTorrentSource(shell, args[i]));
        } else if (std.mem.eql(u8, args[i], "--skip-build")) {
            config.skip_build = true;
        } else if (std.mem.eql(u8, args[i], "--zig-exe")) {
            i += 1;
            config.zig_exe = args[i];
        } else {
            std.debug.print("unknown real-torrents option: {s}\n", .{args[i]});
            return error.InvalidArgument;
        }
    }
    try validateTransport(config.transport);
    if (torrents.items.len > 0) config.torrents = torrents.items;

    return .{
        .config = config,
        .torrents = torrents,
    };
}

fn runRealTorrents(shell: *Shell, args: []const []const u8) !void {
    var parsed = try parseRealConfig(shell, args);
    defer parsed.deinit(shell.allocator);
    _ = try runVarunaRealTorrents(shell, parsed.config);
}

fn runVarunaRealTorrents(shell: *Shell, config: RealConfig) !RealRunSummary {
    if (!config.skip_build) try buildForBackend(shell, config.zig_exe, config.backend, config.build_extra_args);

    const api_port = try shell.portOrFree(config.api_port);
    const peer_port = try shell.portOrFree(config.peer_port);
    const out_dir = config.out_dir orelse try shell.fmt("perf/output/real-torrents-{d}", .{wallTimestamp()});
    const data_dir = config.data_dir orelse try shell.path(&.{ out_dir, "data" });
    const daemon_dir = try shell.path(&.{ out_dir, "daemon" });
    const torrent_dir = try shell.path(&.{ out_dir, "torrents" });
    try shell.makePath(out_dir);
    try shell.makePath(data_dir);
    try shell.makePath(daemon_dir);
    try shell.makePath(torrent_dir);

    const samples_path = try shell.path(&.{ out_dir, "samples.tsv" });
    const summary_path = try shell.path(&.{ out_dir, "summary.tsv" });
    try shell.writeFile(samples_path, "elapsed_seconds\thash\tname\tprogress\tdownloaded\tsize\tdl_speed\n");
    try shell.writeFile(summary_path, "hash\tname\tprogress\tdownloaded\tsize\telapsed_seconds\tavg_mib_s\n");

    try writeDaemonConfig(
        shell,
        daemon_dir,
        data_dir,
        config.runtime_backend,
        config.transport,
        .{ .peer = peer_port, .api = api_port },
        true,
    );

    var daemon = try startDaemon(shell, daemon_dir, "real-torrents", null);
    defer daemon.stop();
    try shell.waitForService(&daemon, api_port, 20_000);
    const sid = try apiLogin(shell, api_port);
    const encoded_data_dir = try urlEncode(shell, data_dir);

    for (config.torrents) |torrent| {
        const torrent_path = try materializeTorrent(shell, torrent_dir, torrent);
        try apiPostTorrent(shell, api_port, sid, torrent_path, encoded_data_dir);
    }

    const start = Shell.nowSeconds();
    var final_snapshots: []TorrentSnapshot = &.{};
    defer freeSnapshots(shell.allocator, final_snapshots);
    var snapshot_failures: u32 = 0;
    while (Shell.nowSeconds() - start < @as(f64, @floatFromInt(config.duration_seconds))) {
        const next_snapshots = apiTorrentSnapshots(shell, api_port, sid) catch |err| {
            snapshot_failures += 1;
            std.debug.print(
                "warning: torrent snapshot poll failed ({d}/10): {s}\n",
                .{ snapshot_failures, @errorName(err) },
            );
            if (snapshot_failures >= 10) return err;
            thread.sleep(std.time.ns_per_s);
            continue;
        };
        snapshot_failures = 0;
        freeSnapshots(shell.allocator, final_snapshots);
        final_snapshots = next_snapshots;
        const elapsed = Shell.nowSeconds() - start;
        for (final_snapshots) |snapshot| {
            const line = try shell.fmt("{d:.3}\t{s}\t{s}\t{d:.6}\t{d}\t{d}\t{d}\n", .{
                elapsed,
                snapshot.hash,
                snapshot.name,
                snapshot.progress,
                snapshot.downloaded,
                snapshot.total_size,
                snapshot.dl_speed,
            });
            try shell.appendFile(samples_path, line);
        }
        if (allComplete(final_snapshots, config.torrents.len)) break;
        thread.sleep(std.time.ns_per_s);
    }

    const elapsed = Shell.nowSeconds() - start;
    var downloaded_total: u64 = 0;
    var size_total: u64 = 0;
    var complete_count: usize = 0;
    for (final_snapshots) |snapshot| {
        downloaded_total += snapshot.downloaded;
        size_total += snapshot.total_size;
        if (snapshot.progress >= 1.0) complete_count += 1;
        const avg = if (elapsed > 0) @as(f64, @floatFromInt(snapshot.downloaded)) / 1048576.0 / elapsed else 0;
        const line = try shell.fmt("{s}\t{s}\t{d:.6}\t{d}\t{d}\t{d:.3}\t{d:.3}\n", .{
            snapshot.hash,
            snapshot.name,
            snapshot.progress,
            snapshot.downloaded,
            snapshot.total_size,
            elapsed,
            avg,
        });
        try shell.appendFile(summary_path, line);
    }

    std.debug.print("real torrent run output: {s}\n", .{out_dir});
    const summary = try fs.cwd().readFileAlloc(shell.allocator, summary_path, 1024 * 1024);
    defer shell.allocator.free(summary);
    std.debug.print("{s}", .{summary});

    return .{
        .client = "varuna",
        .transport = config.transport,
        .out_dir = out_dir,
        .elapsed_seconds = elapsed,
        .downloaded = downloaded_total,
        .total_size = size_total,
        .complete_count = complete_count,
        .torrent_count = config.torrents.len,
    };
}

fn parseRealTorrentParityConfig(shell: *Shell, args: []const []const u8) !ParsedParityConfig {
    var base = RealConfig{
        .backend = shell.envString("IO_BACKEND", "io_uring"),
        .runtime_backend = shell.envString("RUNTIME_IO_BACKEND", shell.envString("IO_BACKEND", "io_uring")),
        .duration_seconds = try shell.envInt(u64, "DURATION", 600),
        .out_dir = shell.envOpt("OUT_DIR"),
        .data_dir = shell.envOpt("DATA_DIR"),
        .api_port = try shell.envPort("API_PORT"),
        .peer_port = try shell.envPort("PEER_PORT"),
        .zig_exe = shell.envString("ZIG_EXE", "zig"),
        .skip_build = std.mem.eql(u8, shell.envString("SKIP_BUILD", "0"), "1"),
        .build_extra_args = try splitWords(shell.allocator, shell.envString("ZIG_BUILD_EXTRA_ARGS", "")),
    };
    errdefer shell.allocator.free(base.build_extra_args);

    var transports = std.ArrayList([]const u8).empty;
    errdefer transports.deinit(shell.allocator);
    var clients = std.ArrayList(ClientKind).empty;
    errdefer clients.deinit(shell.allocator);
    var torrents = std.ArrayList(TorrentSource).empty;
    errdefer torrents.deinit(shell.allocator);

    if (shell.envOpt("TRANSPORTS")) |raw| {
        const parsed = try splitWords(shell.allocator, raw);
        defer shell.allocator.free(parsed);
        for (parsed) |transport| try transports.append(shell.allocator, transport);
    }
    if (shell.envOpt("CLIENTS")) |raw| {
        const parsed = try splitWords(shell.allocator, raw);
        defer shell.allocator.free(parsed);
        for (parsed) |client| try appendClientKind(shell, &clients, client);
    }

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--duration")) {
            i += 1;
            base.duration_seconds = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--transport")) {
            i += 1;
            try transports.append(shell.allocator, args[i]);
        } else if (std.mem.eql(u8, args[i], "--client")) {
            i += 1;
            try appendClientKind(shell, &clients, args[i]);
        } else if (std.mem.eql(u8, args[i], "--backend")) {
            i += 1;
            base.backend = args[i];
            base.runtime_backend = args[i];
        } else if (std.mem.eql(u8, args[i], "--runtime-backend")) {
            i += 1;
            base.runtime_backend = args[i];
        } else if (std.mem.eql(u8, args[i], "--out-dir")) {
            i += 1;
            base.out_dir = args[i];
        } else if (std.mem.eql(u8, args[i], "--data-dir")) {
            i += 1;
            base.data_dir = args[i];
        } else if (std.mem.eql(u8, args[i], "--api-port")) {
            i += 1;
            base.api_port = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--peer-port")) {
            i += 1;
            base.peer_port = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--torrent")) {
            i += 1;
            try torrents.append(shell.allocator, try parseTorrentSource(shell, args[i]));
        } else if (std.mem.eql(u8, args[i], "--skip-build")) {
            base.skip_build = true;
        } else if (std.mem.eql(u8, args[i], "--zig-exe")) {
            i += 1;
            base.zig_exe = args[i];
        } else {
            std.debug.print("unknown real-torrent-parity option: {s}\n", .{args[i]});
            return error.InvalidArgument;
        }
    }

    if (transports.items.len == 0) {
        try transports.appendSlice(shell.allocator, &.{ "tcp_and_utp", "utp_only" });
    }
    if (clients.items.len == 0) {
        try clients.appendSlice(shell.allocator, &.{ .varuna, .qbittorrent });
    }
    if (torrents.items.len > 0) base.torrents = torrents.items;

    for (transports.items) |transport| try validateTransport(transport);

    return .{
        .base = base,
        .transports = transports,
        .clients = clients,
        .torrents = torrents,
    };
}

fn appendClientKind(shell: *Shell, clients: *std.ArrayList(ClientKind), raw: []const u8) !void {
    if (std.mem.eql(u8, raw, "all")) {
        try clients.appendSlice(shell.allocator, &.{ .varuna, .qbittorrent });
    } else if (std.mem.eql(u8, raw, "varuna")) {
        try clients.append(shell.allocator, .varuna);
    } else if (std.mem.eql(u8, raw, "qbittorrent") or std.mem.eql(u8, raw, "qbt")) {
        try clients.append(shell.allocator, .qbittorrent);
    } else {
        std.debug.print("unknown parity client: {s}\n", .{raw});
        return error.InvalidArgument;
    }
}

fn hasClient(clients: []const ClientKind, needle: ClientKind) bool {
    for (clients) |client| {
        if (client == needle) return true;
    }
    return false;
}

fn runRealTorrentParity(shell: *Shell, args: []const []const u8) !void {
    var parsed = try parseRealTorrentParityConfig(shell, args);
    defer parsed.deinit(shell.allocator);

    if (!parsed.base.skip_build and hasClient(parsed.clients.items, .varuna)) {
        try buildForBackend(shell, parsed.base.zig_exe, parsed.base.backend, parsed.base.build_extra_args);
    }

    const base_out_dir = parsed.base.out_dir orelse try shell.fmt("perf/output/real-torrent-parity-{d}", .{wallTimestamp()});
    try shell.makePath(base_out_dir);
    const aggregate_path = try shell.path(&.{ base_out_dir, "summary.tsv" });
    try shell.writeFile(aggregate_path, "client\ttransport\tcomplete_count\ttorrent_count\tdownloaded\tsize\telapsed_seconds\tavg_mib_s\tout_dir\n");

    var run_index: u16 = 0;
    for (parsed.transports.items) |transport| {
        for (parsed.clients.items) |client| {
            const client_out_dir = try shell.path(&.{ base_out_dir, try shell.fmt("{s}-{s}", .{ client.label(), transport }) });
            const client_data_dir = try shell.path(&.{ client_out_dir, "data" });
            var config = parsed.base;
            config.transport = transport;
            config.out_dir = client_out_dir;
            config.data_dir = client_data_dir;
            config.api_port = if (parsed.base.api_port) |port| port + run_index * 20 else null;
            config.peer_port = if (parsed.base.peer_port) |port| port + run_index * 20 else null;
            config.skip_build = true;
            run_index += 1;

            const result = switch (client) {
                .varuna => try runVarunaRealTorrents(shell, config),
                .qbittorrent => try runQbittorrentRealTorrents(shell, config),
            };
            try shell.appendFile(aggregate_path, try shell.fmt("{s}\t{s}\t{d}\t{d}\t{d}\t{d}\t{d:.3}\t{d:.3}\t{s}\n", .{
                result.client,
                result.transport,
                result.complete_count,
                result.torrent_count,
                result.downloaded,
                result.total_size,
                result.elapsed_seconds,
                result.avgMiBps(),
                result.out_dir,
            }));
        }
    }

    std.debug.print("real torrent parity output: {s}\n", .{base_out_dir});
    const summary = try fs.cwd().readFileAlloc(shell.allocator, aggregate_path, 1024 * 1024);
    defer shell.allocator.free(summary);
    std.debug.print("{s}", .{summary});
}

fn runQbittorrentRealTorrents(shell: *Shell, config: RealConfig) !RealRunSummary {
    const qbt_bin = (try findExecutable(shell, "qbittorrent-nox")) orelse {
        std.debug.print("qbittorrent-nox not found; use nix develop .#performance-tools or install qBittorrent-nox\n", .{});
        return error.MissingQbittorrent;
    };

    const api_port = try shell.portOrFree(config.api_port);
    const peer_port = try shell.portOrFree(config.peer_port);
    const out_dir = config.out_dir orelse try shell.fmt("perf/output/qbittorrent-real-torrents-{d}", .{wallTimestamp()});
    const data_dir = config.data_dir orelse try shell.path(&.{ out_dir, "data" });
    const profile_dir = try shell.path(&.{ out_dir, "profile" });
    const torrent_dir = try shell.path(&.{ out_dir, "torrents" });
    try shell.makePath(out_dir);
    try shell.makePath(data_dir);
    try shell.makePath(profile_dir);
    try shell.makePath(torrent_dir);

    const samples_path = try shell.path(&.{ out_dir, "samples.tsv" });
    const summary_path = try shell.path(&.{ out_dir, "summary.tsv" });
    try shell.writeFile(samples_path, "elapsed_seconds\thash\tname\tprogress\tdownloaded\tsize\tdl_speed\n");
    try shell.writeFile(summary_path, "hash\tname\tprogress\tdownloaded\tsize\telapsed_seconds\tavg_mib_s\n");

    const stdout_log = try shell.path(&.{ out_dir, "qbittorrent.stdout.log" });
    const stderr_log = try shell.path(&.{ out_dir, "qbittorrent.stderr.log" });
    var qbt = try shell.spawnLogged(&.{
        qbt_bin,
        "--confirm-legal-notice",
        try shell.fmt("--profile={s}", .{profile_dir}),
        try shell.fmt("--webui-port={d}", .{api_port}),
        try shell.fmt("--torrenting-port={d}", .{peer_port}),
    }, .{ .cwd = out_dir, .stdout_log = stdout_log, .stderr_log = stderr_log });
    defer qbt.stop();

    try shell.waitForService(&qbt, api_port, 30_000);
    const sid = try qbtLoginFromLogs(shell, api_port, stdout_log, stderr_log);
    try apiPostForm(shell, api_port, sid, "/api/v2/app/setPreferences", try shell.fmt(
        "json={{\"bittorrent_protocol\":{d},\"dht\":true,\"pex\":true,\"lsd\":true,\"queueing_enabled\":false,\"max_active_downloads\":100,\"max_active_torrents\":100,\"max_connec\":1000,\"max_connec_per_torrent\":200,\"dl_limit\":0,\"up_limit\":0}}",
        .{qbtProtocolForTransport(config.transport)},
    ));

    for (config.torrents) |torrent| {
        const torrent_path = try materializeTorrent(shell, torrent_dir, torrent);
        try apiPostTorrentMultipart(shell, "127.0.0.1", api_port, sid, torrent_path, data_dir);
    }

    const start = Shell.nowSeconds();
    var final_snapshots: []TorrentSnapshot = &.{};
    defer freeSnapshots(shell.allocator, final_snapshots);
    var snapshot_failures: u32 = 0;
    while (Shell.nowSeconds() - start < @as(f64, @floatFromInt(config.duration_seconds))) {
        const next_snapshots = apiTorrentSnapshots(shell, api_port, sid) catch |err| {
            snapshot_failures += 1;
            std.debug.print(
                "warning: torrent snapshot poll failed ({d}/10): {s}\n",
                .{ snapshot_failures, @errorName(err) },
            );
            if (snapshot_failures >= 10) return err;
            thread.sleep(std.time.ns_per_s);
            continue;
        };
        snapshot_failures = 0;
        freeSnapshots(shell.allocator, final_snapshots);
        final_snapshots = next_snapshots;
        const elapsed = Shell.nowSeconds() - start;
        for (final_snapshots) |snapshot| {
            const line = try shell.fmt("{d:.3}\t{s}\t{s}\t{d:.6}\t{d}\t{d}\t{d}\n", .{
                elapsed,
                snapshot.hash,
                snapshot.name,
                snapshot.progress,
                snapshot.downloaded,
                snapshot.total_size,
                snapshot.dl_speed,
            });
            try shell.appendFile(samples_path, line);
        }
        if (allComplete(final_snapshots, config.torrents.len)) break;
        thread.sleep(std.time.ns_per_s);
    }

    const elapsed = Shell.nowSeconds() - start;
    var downloaded_total: u64 = 0;
    var size_total: u64 = 0;
    var complete_count: usize = 0;
    for (final_snapshots) |snapshot| {
        downloaded_total += snapshot.downloaded;
        size_total += snapshot.total_size;
        if (snapshot.progress >= 1.0) complete_count += 1;
        const avg = if (elapsed > 0) @as(f64, @floatFromInt(snapshot.downloaded)) / 1048576.0 / elapsed else 0;
        const line = try shell.fmt("{s}\t{s}\t{d:.6}\t{d}\t{d}\t{d:.3}\t{d:.3}\n", .{
            snapshot.hash,
            snapshot.name,
            snapshot.progress,
            snapshot.downloaded,
            snapshot.total_size,
            elapsed,
            avg,
        });
        try shell.appendFile(summary_path, line);
    }

    std.debug.print("qBittorrent real torrent run output: {s}\n", .{out_dir});
    const summary = try fs.cwd().readFileAlloc(shell.allocator, summary_path, 1024 * 1024);
    defer shell.allocator.free(summary);
    std.debug.print("{s}", .{summary});

    return .{
        .client = "qbittorrent",
        .transport = config.transport,
        .out_dir = out_dir,
        .elapsed_seconds = elapsed,
        .downloaded = downloaded_total,
        .total_size = size_total,
        .complete_count = complete_count,
        .torrent_count = config.torrents.len,
    };
}

fn qbtProtocolForTransport(transport: []const u8) u8 {
    if (std.mem.eql(u8, transport, "tcp_only")) return 1;
    if (std.mem.eql(u8, transport, "utp_only")) return 2;
    return 0;
}

fn qbtLoginFromLogs(shell: *Shell, port: u16, stdout_log: []const u8, stderr_log: []const u8) ![]const u8 {
    if (try apiLoginHost(shell, "127.0.0.1", port, "admin", "adminadmin")) |sid| return sid;

    const deadline = wallMilliTimestamp() + 10_000;
    while (wallMilliTimestamp() < deadline) {
        if (try qbtTemporaryPasswordFromLog(shell, stdout_log)) |password| {
            if (try apiLoginHost(shell, "127.0.0.1", port, "admin", password)) |sid| return sid;
        }
        if (try qbtTemporaryPasswordFromLog(shell, stderr_log)) |password| {
            if (try apiLoginHost(shell, "127.0.0.1", port, "admin", password)) |sid| return sid;
        }
        thread.sleep(200 * std.time.ns_per_ms);
    }
    return error.LoginFailed;
}

fn qbtTemporaryPasswordFromLog(shell: *Shell, path: []const u8) !?[]const u8 {
    const bytes = fs.cwd().readFileAlloc(shell.allocator, path, 1024 * 1024) catch return null;
    defer shell.allocator.free(bytes);
    return parseQbtTemporaryPassword(shell, bytes);
}

fn buildForBackend(shell: *Shell, zig_exe: []const u8, backend: []const u8, extra_args: []const []const u8) !void {
    if (std.mem.eql(u8, backend, "io_uring")) {
        var argv = std.ArrayList([]const u8).empty;
        defer argv.deinit(shell.allocator);
        try argv.appendSlice(shell.allocator, &.{ zig_exe, "build" });
        try argv.appendSlice(shell.allocator, extra_args);
        try shell.exec(argv.items, .{ .cwd = shell.root });
        return;
    }

    try buildForBackend(shell, zig_exe, "io_uring", extra_args);
    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(shell.allocator);
    try argv.appendSlice(shell.allocator, &.{ zig_exe, "build", try shell.fmt("-Dio={s}", .{backend}) });
    try argv.appendSlice(shell.allocator, extra_args);
    try shell.exec(argv.items, .{ .cwd = shell.root });
}

fn createTorrent(
    shell: *Shell,
    input_path: []const u8,
    output_path: []const u8,
    tracker_url: []const u8,
    web_seed_url: ?[]const u8,
    piece_length: ?u64,
) !void {
    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(shell.allocator);
    try argv.appendSlice(shell.allocator, &.{
        try shell.path(&.{ shell.root, "zig-out/bin/varuna-tools" }),
        "create",
        "-a",
        tracker_url,
    });
    if (web_seed_url) |url| {
        try argv.appendSlice(shell.allocator, &.{ "-w", url });
    }
    if (piece_length) |len| {
        try argv.appendSlice(shell.allocator, &.{ "-l", try shell.fmt("{d}", .{len}) });
    }
    try argv.appendSlice(shell.allocator, &.{ "-o", output_path, input_path });
    try shell.exec(argv.items, .{});
}

fn createPayload(path: []const u8, payload_bytes: u64) !u64 {
    var file = try fs.cwd().createFile(path, .{ .truncate = true, .read = true });
    defer file.close();

    if (payload_bytes == 0) {
        const data = "hello from varuna swarm automation\n";
        try file.writeAll(data);
        return data.len;
    }

    try file.setEndPos(payload_bytes);
    const piece_length = autoPieceLength(payload_bytes);
    var offset: u64 = 0;
    const marker = [_]u8{1};
    while (offset < payload_bytes) : (offset += piece_length) {
        try file.pwriteAll(&marker, offset);
    }
    return payload_bytes;
}

fn autoPieceLength(total_size: u64) u64 {
    if (total_size == 0) return 256 * 1024;
    const target_pieces = 1500;
    const ideal = total_size / target_pieces;
    var piece_length: u64 = 16 * 1024;
    while (piece_length < 16 * 1024 * 1024 and piece_length < ideal) {
        piece_length *= 2;
    }
    return piece_length;
}

fn writeTrackerConfig(
    shell: *Shell,
    tracker_dir: []const u8,
    host: []const u8,
    port: u16,
    info_hashes: []const []const u8,
) ![]const u8 {
    const whitelist_path = try shell.path(&.{ tracker_dir, "whitelist.txt" });
    const config_path = try shell.path(&.{ tracker_dir, "opentracker.conf" });
    var whitelist = std.ArrayList(u8).empty;
    defer whitelist.deinit(shell.allocator);
    for (info_hashes) |info_hash| {
        try whitelist.print(shell.allocator, "{s}\n", .{info_hash});
    }
    try shell.writeFile(whitelist_path, whitelist.items);
    const whitelist_line = if (info_hashes.len > 0)
        try shell.fmt("access.whitelist {s}\n", .{whitelist_path})
    else
        "";
    try shell.writeFile(config_path, try shell.fmt(
        \\listen.tcp {s}:{d}
        \\tracker.rootdir {s}
        \\{s}
        \\
    , .{ host, port, tracker_dir, whitelist_line }));
    return config_path;
}

fn opentrackerArgv(shell: *Shell, config_path: []const u8) ![]const []const u8 {
    const vendored_bin = try shell.path(&.{ shell.root, ".tools/opentracker/usr/bin/opentracker" });
    if (shell.fileExists(vendored_bin)) {
        const lib_path = try shell.path(&.{ shell.root, ".tools/opentracker/usr/lib" });
        const ld = if (shell.envOpt("LD_LIBRARY_PATH")) |existing|
            try shell.fmt("LD_LIBRARY_PATH={s}:{s}", .{ lib_path, existing })
        else
            try shell.fmt("LD_LIBRARY_PATH={s}", .{lib_path});
        return try shell.arena.allocator().dupe([]const u8, &.{ "env", ld, vendored_bin, "-f", config_path });
    }

    if (try findExecutable(shell, "opentracker")) |bin| {
        return try shell.arena.allocator().dupe([]const u8, &.{ bin, "-f", config_path });
    }

    try maybeStageDebianPackage(shell, "libowfat0t64");
    try maybeStageDebianPackage(shell, "opentracker");
    if (shell.fileExists(vendored_bin)) {
        const lib_path = try shell.path(&.{ shell.root, ".tools/opentracker/usr/lib" });
        const ld = if (shell.envOpt("LD_LIBRARY_PATH")) |existing|
            try shell.fmt("LD_LIBRARY_PATH={s}:{s}", .{ lib_path, existing })
        else
            try shell.fmt("LD_LIBRARY_PATH={s}", .{lib_path});
        return try shell.arena.allocator().dupe([]const u8, &.{ "env", ld, vendored_bin, "-f", config_path });
    }

    std.debug.print("opentracker not found; install via nix shell nixpkgs#opentracker or apt\n", .{});
    return error.MissingOpentracker;
}

fn maybeStageDebianPackage(shell: *Shell, package: []const u8) !void {
    if ((try findExecutable(shell, "apt-get")) == null or (try findExecutable(shell, "dpkg-deb")) == null) return;

    const tools_dir = try shell.path(&.{ shell.root, ".tools/opentracker" });
    const marker = try shell.path(&.{ tools_dir, try shell.fmt(".{s}.ready", .{package}) });
    if (shell.fileExists(marker)) return;

    try shell.makePath(tools_dir);
    const tmp = try shell.createTempDir("varuna-opentracker-deb");
    defer shell.removeTree(tmp);

    shell.exec(&.{ "apt-get", "download", package }, .{ .cwd = tmp }) catch return;

    var dir = try fs.cwd().openDir(tmp, .{ .iterate = true });
    defer dir.close();
    var it = dir.iterate();
    while (try it.next()) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".deb")) continue;
        try shell.exec(&.{ "dpkg-deb", "-x", try shell.path(&.{ tmp, entry.name }), tools_dir }, .{});
    }
    try shell.writeFile(marker, "ready\n");
}

fn findExecutable(shell: *Shell, name: []const u8) !?[]const u8 {
    const path_env = shell.envOpt("PATH") orelse return null;
    var it = std.mem.tokenizeScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        const candidate = try shell.path(&.{ dir, name });
        fs.cwd().access(candidate, .{}) catch continue;
        return candidate;
    }
    return null;
}

fn writeDaemonConfig(
    shell: *Shell,
    daemon_dir: []const u8,
    data_dir: []const u8,
    backend: []const u8,
    transport: []const u8,
    ports: DaemonPorts,
    public_mode: bool,
) !void {
    const config_path = try shell.path(&.{ daemon_dir, "varuna.toml" });
    try shell.writeFile(config_path, try shell.fmt(
        \\[daemon]
        \\io_backend = "{s}"
        \\api_port = {d}
        \\api_bind = "127.0.0.1"
        \\api_username = "admin"
        \\api_password = "adminadmin"
        \\
        \\[storage]
        \\data_dir = "{s}"
        \\resume_db = "{s}/resume.db"
        \\
        \\[network]
        \\port_min = {d}
        \\port_max = {d}
        \\dht = {s}
        \\pex = {s}
        \\disable_trackers = false
        \\encryption = "preferred"
        \\transport = "{s}"
        \\
    , .{
        backend,
        ports.api,
        data_dir,
        daemon_dir,
        ports.peer,
        ports.peer,
        if (public_mode) "true" else "false",
        if (public_mode) "true" else "false",
        transport,
    }));
}

fn startDaemon(shell: *Shell, daemon_dir: []const u8, label: []const u8, strace_dir: ?[]const u8) !Shell.ManagedProcess {
    const varuna_path = try shell.path(&.{ shell.root, "zig-out/bin/varuna" });
    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(shell.allocator);
    if (strace_dir) |dir| {
        try shell.makePath(dir);
        try argv.appendSlice(shell.allocator, &.{
            "strace",
            // Trace from a grandchild. As the parent, strace ignores SIGTERM and
            // stopping it would hang.
            "-D",
            "-f",
            "-qq",
            "-yy",
            "-e",
            "trace=io_uring_setup,io_uring_enter,io_uring_register,epoll_pwait,read,write,pread64,pwrite64,recvfrom,sendto,recvmsg,sendmsg,connect,accept4,futex",
            "-o",
            try shell.path(&.{ dir, try shell.fmt("{s}.trace", .{label}) }),
            varuna_path,
        });
    } else {
        try argv.append(shell.allocator, varuna_path);
    }

    return try shell.spawnLogged(argv.items, .{
        .cwd = daemon_dir,
        // The daemon keeps its DHT table under HOME. Do not touch the user's.
        .home = daemon_dir,
        .stdout_log = try shell.path(&.{ daemon_dir, try shell.fmt("{s}.stdout.log", .{label}) }),
        .stderr_log = try shell.path(&.{ daemon_dir, try shell.fmt("{s}.stderr.log", .{label}) }),
    });
}

/// Starts opentracker for one torrent and waits until it accepts connections.
fn startTracker(shell: *Shell, tracker_dir: []const u8, port: u16, info_hash: []const u8) !Shell.ManagedProcess {
    const config_path = try writeTrackerConfig(shell, tracker_dir, "127.0.0.1", port, &.{info_hash});
    var tracker = try shell.spawnLogged(try opentrackerArgv(shell, config_path), .{
        .cwd = tracker_dir,
        .stdout_log = try shell.path(&.{ tracker_dir, "stdout.log" }),
        .stderr_log = try shell.path(&.{ tracker_dir, "stderr.log" }),
    });
    errdefer tracker.stop();
    try shell.waitForService(&tracker, port, 10_000);
    return tracker;
}

fn parseInfoHash(shell: *Shell, inspect_output: []const u8) ![]const u8 {
    var it = std.mem.splitScalar(u8, inspect_output, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "info_hash=")) {
            return try shell.fmt("{s}", .{line["info_hash=".len..]});
        }
    }
    return error.MissingInfoHash;
}

fn apiLogin(shell: *Shell, port: u16) ![]const u8 {
    return try apiLoginHostRequired(shell, "127.0.0.1", port, "admin", "adminadmin");
}

fn apiLoginHostRequired(shell: *Shell, host: []const u8, port: u16, username: []const u8, password: []const u8) ![]const u8 {
    return (try apiLoginHost(shell, host, port, username, password)) orelse error.LoginFailed;
}

fn apiLoginHost(shell: *Shell, host: []const u8, port: u16, username: []const u8, password: []const u8) !?[]const u8 {
    const url = try shell.fmt("http://{s}:{d}/api/v2/auth/login", .{ host, port });
    const username_arg = try shell.fmt("username={s}", .{username});
    const password_arg = try shell.fmt("password={s}", .{password});
    const result = try shell.execCapture(&.{ "curl", "-s", "-c", "-", url, "--data-urlencode", username_arg, "--data-urlencode", password_arg }, .{});
    defer result.deinit(shell.allocator);
    var it = std.mem.splitScalar(u8, result.stdout, '\n');
    while (it.next()) |line| {
        if (std.mem.indexOf(u8, line, "SID")) |_| {
            var fields = std.mem.tokenizeAny(u8, line, " \t\r\n");
            var last: ?[]const u8 = null;
            while (fields.next()) |field| last = field;
            if (last) |sid| return try shell.fmt("{s}", .{sid});
        }
    }
    return null;
}

fn apiPostTorrent(shell: *Shell, port: u16, sid: []const u8, torrent_path: []const u8, encoded_save_path: []const u8) !void {
    const url = try shell.fmt("http://127.0.0.1:{d}/api/v2/torrents/add?savepath={s}", .{ port, encoded_save_path });
    const cookie = try shell.fmt("SID={s}", .{sid});
    const data_arg = try shell.fmt("@{s}", .{torrent_path});
    try shell.exec(&.{ "curl", "-s", "-b", cookie, url, "--data-binary", data_arg }, .{});
}

fn apiPostForm(shell: *Shell, port: u16, sid: []const u8, path: []const u8, body: []const u8) !void {
    const url = try shell.fmt("http://127.0.0.1:{d}{s}", .{ port, path });
    const cookie = try shell.fmt("SID={s}", .{sid});
    try shell.exec(&.{ "curl", "-s", "-b", cookie, url, "-d", body }, .{});
}

fn apiTorrentSnapshots(shell: *Shell, port: u16, sid: []const u8) ![]TorrentSnapshot {
    const url = try shell.fmt("http://127.0.0.1:{d}/api/v2/torrents/info", .{port});
    const cookie = try shell.fmt("SID={s}", .{sid});
    const result = try shell.execCapture(&.{ "curl", "-s", "-b", cookie, url }, .{});
    defer result.deinit(shell.allocator);

    var parsed = try std.json.parseFromSlice(std.json.Value, shell.allocator, result.stdout, .{});
    defer parsed.deinit();
    if (parsed.value != .array) return error.UnexpectedJson;

    const items = parsed.value.array.items;
    const snapshots = try shell.allocator.alloc(TorrentSnapshot, items.len);
    errdefer shell.allocator.free(snapshots);

    for (items, 0..) |item, idx| {
        var snapshot = TorrentSnapshot{};
        if (item == .object) {
            const object = item.object;
            snapshot.hash = try dupeJsonString(shell.allocator, object.get("hash"));
            snapshot.name = try dupeJsonString(shell.allocator, object.get("name"));
            snapshot.progress = jsonFloat(object.get("progress"));
            snapshot.downloaded = jsonU64(object.get("downloaded"));
            snapshot.total_size = jsonU64(object.get("size"));
            snapshot.wasted = jsonU64(object.get("total_wasted"));
            snapshot.dl_speed = jsonU64(object.get("dlspeed"));
        }
        snapshots[idx] = snapshot;
    }
    return snapshots;
}

fn dupeJsonString(allocator: std.mem.Allocator, value: ?std.json.Value) ![]const u8 {
    if (value) |v| {
        if (v == .string) return try allocator.dupe(u8, v.string);
    }
    return "";
}

fn jsonFloat(value: ?std.json.Value) f64 {
    const v = value orelse return 0;
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        .number_string => |s| std.fmt.parseFloat(f64, s) catch 0,
        else => 0,
    };
}

fn jsonU64(value: ?std.json.Value) u64 {
    const v = value orelse return 0;
    return switch (v) {
        .integer => |i| if (i > 0) @intCast(i) else 0,
        .float => |f| if (f > 0) @intFromFloat(f) else 0,
        .number_string => |s| std.fmt.parseInt(u64, s, 10) catch 0,
        else => 0,
    };
}

fn materializeTorrent(shell: *Shell, torrent_dir: []const u8, source: TorrentSource) ![]const u8 {
    if (std.mem.startsWith(u8, source.source, "http://") or std.mem.startsWith(u8, source.source, "https://")) {
        const path = try shell.path(&.{ torrent_dir, try shell.fmt("{s}.torrent", .{source.name}) });
        try shell.exec(&.{ "curl", "-fsSL", "-o", path, source.source }, .{ .max_output_bytes = 1024 * 1024 });
        return path;
    }
    return source.source;
}

fn parseTorrentSource(shell: *Shell, raw: []const u8) !TorrentSource {
    if (std.mem.indexOfScalar(u8, raw, '=')) |eq| {
        return .{
            .name = try shell.fmt("{s}", .{raw[0..eq]}),
            .source = try shell.fmt("{s}", .{raw[eq + 1 ..]}),
        };
    }
    return .{
        .name = try shell.fmt("{s}", .{fs.path.stem(fs.path.basename(raw))}),
        .source = raw,
    };
}

fn allComplete(snapshots: []const TorrentSnapshot, expected_count: usize) bool {
    if (snapshots.len < expected_count) return false;
    for (snapshots) |snapshot| {
        if (snapshot.progress < 1.0) return false;
    }
    return true;
}

fn freeSnapshots(allocator: std.mem.Allocator, snapshots: []TorrentSnapshot) void {
    if (snapshots.len == 0) return;
    for (snapshots) |snapshot| {
        if (snapshot.hash.len > 0) allocator.free(snapshot.hash);
        if (snapshot.name.len > 0) allocator.free(snapshot.name);
    }
    allocator.free(snapshots);
}

fn splitWords(allocator: std.mem.Allocator, raw: []const u8) ![]const []const u8 {
    var list = std.ArrayList([]const u8).empty;
    errdefer list.deinit(allocator);
    var it = std.mem.tokenizeAny(u8, raw, " \t\r\n");
    while (it.next()) |word| try list.append(allocator, word);
    return try list.toOwnedSlice(allocator);
}

fn normalizeTransport(transport: []const u8) []const u8 {
    if (transport.len == 0 or std.mem.eql(u8, transport, "all")) return "tcp_and_utp";
    return transport;
}

fn validateTransport(transport: []const u8) !void {
    if (std.mem.eql(u8, transport, "tcp_and_utp") or
        std.mem.eql(u8, transport, "tcp_only") or
        std.mem.eql(u8, transport, "utp_only"))
    {
        return;
    }
    return error.InvalidTransport;
}

fn runTrackerCommand(shell: *Shell, args: []const []const u8) !void {
    var host: []const u8 = "127.0.0.1";
    var port: u16 = 6969;
    var hashes = std.ArrayList([]const u8).empty;
    defer hashes.deinit(shell.allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--host")) {
            i += 1;
            host = args[i];
        } else if (std.mem.eql(u8, args[i], "--port")) {
            i += 1;
            port = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--whitelist-hash")) {
            i += 1;
            try hashes.append(shell.allocator, args[i]);
        } else {
            std.debug.print("unexpected tracker argument: {s}\n", .{args[i]});
            return error.InvalidArgument;
        }
    }

    const runtime_dir = try shell.path(&.{ shell.root, ".tools/opentracker/runtime" });
    try shell.makePath(runtime_dir);
    const config_path = try writeTrackerConfig(shell, runtime_dir, host, port, hashes.items);
    const argv = try opentrackerArgv(shell, config_path);
    std.debug.print("HTTP tracker: http://{s}:{d}/announce\n", .{ host, port });
    if (hashes.items.len > 0) {
        std.debug.print("whitelist hashes: {d}\n", .{hashes.items.len});
    } else {
        std.debug.print("warning: no whitelist hashes configured; this opentracker build may reject announces\n", .{});
    }
    try shell.exec(argv, .{ .cwd = runtime_dir });
}

fn runSetupWorktree(shell: *Shell, args: []const []const u8) !void {
    if (args.len != 1) {
        std.debug.print("usage: varuna-automation setup-worktree <worktree-path>\n", .{});
        return error.InvalidArgument;
    }

    const worktree_abs = try fs.cwd().realpathAlloc(shell.arena.allocator(), args[0]);
    if (std.mem.eql(u8, worktree_abs, shell.root)) return error.RefusingMainCheckout;

    try shell.exec(&.{ "git", "submodule", "update", "--init", "--depth", "1", "vendor/boringssl", "vendor/c-ares" }, .{ .cwd = worktree_abs });

    const ref_path = try shell.path(&.{ worktree_abs, "reference-codebases" });
    if (pathExists(ref_path) and !isSymlink(ref_path)) shell.removeTree(ref_path);
    if (!isSymlink(ref_path)) try fs.cwd().symLink(try shell.path(&.{ shell.root, "reference-codebases" }), ref_path, .{});

    try shell.makePath(try shell.path(&.{ shell.root, ".zig-cache" }));
    const cache_path = try shell.path(&.{ worktree_abs, ".zig-cache" });
    if (isSymlink(cache_path)) {
        var buf: [fs.max_path_bytes]u8 = undefined;
        const target = fs.cwd().readLink(cache_path, &buf) catch "";
        if (!std.mem.eql(u8, target, try shell.path(&.{ shell.root, ".zig-cache" }))) {
            try fs.cwd().deleteFile(cache_path);
        }
    } else if (pathExists(cache_path)) {
        shell.removeTree(cache_path);
    }
    if (!isSymlink(cache_path)) try fs.cwd().symLink(try shell.path(&.{ shell.root, ".zig-cache" }), cache_path, .{});

    const ls = try shell.execCapture(&.{ "git", "ls-files", "-s", "reference-codebases" }, .{ .cwd = worktree_abs });
    defer ls.deinit(shell.allocator);
    var gitlinks = std.ArrayList([]const u8).empty;
    defer gitlinks.deinit(shell.allocator);
    var lines = std.mem.splitScalar(u8, ls.stdout, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (!std.mem.startsWith(u8, line, "160000 ")) continue;
        if (std.mem.indexOfScalar(u8, line, '\t')) |tab| {
            try gitlinks.append(shell.allocator, line[tab + 1 ..]);
        }
    }
    if (gitlinks.items.len > 0) {
        var argv = std.ArrayList([]const u8).empty;
        defer argv.deinit(shell.allocator);
        try argv.appendSlice(shell.allocator, &.{ "git", "update-index", "--skip-worktree", "--" });
        try argv.appendSlice(shell.allocator, gitlinks.items);
        try shell.exec(argv.items, .{ .cwd = worktree_abs });
    }

    const exclude = try shell.execCapture(&.{ "git", "rev-parse", "--git-path", "info/exclude" }, .{ .cwd = worktree_abs });
    defer exclude.deinit(shell.allocator);
    const exclude_path = std.mem.trim(u8, exclude.stdout, " \t\r\n");
    try ensureParentDir(shell, exclude_path);
    try ensureFileContainsLine(shell, exclude_path, "/reference-codebases");
    try ensureFileContainsLine(shell, exclude_path, "/.zig-cache");

    std.debug.print("worktree ready: {s}\n", .{worktree_abs});
}

fn runValidateStrace(_: *Shell, args: []const []const u8) !void {
    if (args.len != 1) {
        std.debug.print("Usage: varuna-automation validate-strace <strace-summary-file>\n", .{});
        return error.InvalidArgument;
    }
    const bytes = try fs.cwd().readFileAlloc(std.heap.page_allocator, args[0], 16 * 1024 * 1024);
    defer std.heap.page_allocator.free(bytes);

    // A raw trace has the syscall in another column, so it would always pass.
    if (std.mem.indexOf(u8, bytes, "% time") == null) {
        std.debug.print("{s} is not an `strace -c` summary\n", .{args[0]});
        return error.InvalidArgument;
    }

    const forbidden = [_][]const u8{ "connect", "send", "sendto", "sendmsg", "recv", "recvfrom", "recvmsg", "accept", "accept4" };
    var violations: usize = 0;
    var syscall_count: usize = 0;

    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r\n");
        if (line.len == 0 or std.mem.startsWith(u8, line, "%") or std.mem.startsWith(u8, line, "-") or std.mem.endsWith(u8, line, " total")) continue;
        var toks = std.mem.tokenizeAny(u8, line, " \t");
        var fields: [8][]const u8 = undefined;
        var count: usize = 0;
        while (toks.next()) |tok| {
            if (count < fields.len) fields[count] = tok;
            count += 1;
        }
        if (count == 0) continue;
        const syscall = fields[@min(count, fields.len) - 1];
        syscall_count += 1;
        for (forbidden) |bad| {
            if (std.mem.eql(u8, syscall, bad)) {
                violations += 1;
                const calls = if (count >= 4) fields[3] else "?";
                std.debug.print("  - {s} ({s} calls)\n", .{ syscall, calls });
            }
        }
    }

    std.debug.print("=== io_uring Policy Validation ===\n\nStrace file: {s}\nSyscalls found: {d}\n\n", .{ args[0], syscall_count });
    if (violations == 0) {
        std.debug.print("PASS: No forbidden direct I/O syscalls detected.\n", .{});
    } else {
        std.debug.print("FAIL: Found {d} forbidden syscall(s) that should use io_uring.\n", .{violations});
        return error.IoPolicyViolation;
    }
}

fn runLargeTransfer(shell: *Shell, args: []const []const u8) !void {
    const skip_build = argsContain(args, "--skip-build") or std.mem.eql(u8, shell.envString("SKIP_BUILD", "0"), "1");
    if (!skip_build) {
        const extra = try splitWords(shell.allocator, shell.envString("ZIG_BUILD_EXTRA_ARGS", ""));
        defer shell.allocator.free(extra);
        try buildForBackend(shell, shell.envString("ZIG_EXE", "zig"), "io_uring", extra);
    }
    const work_dir = shell.envOpt("WORK_DIR") orelse try shell.createTempDir("varuna-stress");
    try shell.makePath(work_dir);
    const port_base = try shell.envPort("PORT_BASE");
    const timeout = try shell.envInt(u64, "TIMEOUT", 45);
    const tests = [_]struct { bytes: u64, piece: u64, label: []const u8 }{
        .{ .bytes = 1 * 1024 * 1024, .piece = 16 * 1024, .label = "1MB/16KB" },
        .{ .bytes = 1 * 1024 * 1024, .piece = 64 * 1024, .label = "1MB/64KB" },
        .{ .bytes = 5 * 1024 * 1024, .piece = 64 * 1024, .label = "5MB/64KB" },
        .{ .bytes = 5 * 1024 * 1024, .piece = 256 * 1024, .label = "5MB/256KB" },
    };

    var pass: usize = 0;
    for (tests, 0..) |case, idx| {
        std.debug.print("--- large-transfer {s} ---\n", .{case.label});
        const config = SwarmConfig{
            .payload_bytes = case.bytes,
            .piece_length = case.piece,
            .timeout_seconds = timeout,
            .work_dir = try shell.path(&.{ work_dir, try shell.fmt("case-{d}", .{idx + 1}) }),
            .ports = .fromBase(if (port_base) |base| base + @as(u16, @intCast(idx * 100)) else null),
            .skip_build = true,
            .zig_exe = shell.envString("ZIG_EXE", "zig"),
            .build_extra_args = &.{},
        };
        _ = try runSwarm(shell, config);
        pass += 1;
    }
    std.debug.print("large-transfer passed: {d}/{d}; work dir: {s}\n", .{ pass, tests.len, work_dir });
}

fn runDaemonSwarm(shell: *Shell, args: []const []const u8) !void {
    var config = try parseSwarmConfig(shell, args);
    defer shell.allocator.free(config.build_extra_args);
    config.payload_bytes = if (config.payload_bytes == 0) 100 * 1024 else config.payload_bytes;
    config.timeout_seconds = if (config.timeout_seconds == 60) 30 else config.timeout_seconds;
    const result = try runSwarm(shell, config);
    std.debug.print("daemon swarm demo succeeded\nwork dir: {s}\ntracker log: {s}\nseed log: {s}\ndownload log: {s}\n", .{ result.work_dir, result.tracker_log, result.seed_log, result.download_log });
}

fn runDaemonSeed(shell: *Shell, args: []const []const u8) !void {
    const skip_build = argsContain(args, "--skip-build") or std.mem.eql(u8, shell.envString("SKIP_BUILD", "0"), "1");
    if (!skip_build) {
        const extra = try splitWords(shell.allocator, shell.envString("ZIG_BUILD_EXTRA_ARGS", ""));
        defer shell.allocator.free(extra);
        try buildForBackend(shell, shell.envString("ZIG_EXE", "zig"), "io_uring", extra);
    }
    const work_dir = shell.envOpt("WORK_DIR") orelse try shell.createTempDir("varuna-daemon-seed");
    try shell.makePath(work_dir);
    const tracker_port = try shell.envPortOrFree("TRACKER_PORT");
    const seed_port = try shell.envPortOrFree("SEED_PORT");
    const seed_api_port = try shell.envPortOrFree("SEED_API_PORT");
    const api_port = try shell.envPortOrFree("API_PORT");
    const daemon_peer_port = try shell.envPortOrFree("DAEMON_PEER_PORT");
    const dl2_port = try shell.envPortOrFree("DL2_PORT");
    const dl2_api_port = try shell.envPortOrFree("DL2_API_PORT");

    const seed_root = try shell.path(&.{ work_dir, "seed-root" });
    const daemon_download = try shell.path(&.{ work_dir, "daemon-download" });
    const dl2_root = try shell.path(&.{ work_dir, "dl2-root" });
    const seed_daemon_dir = try shell.path(&.{ work_dir, "seed-daemon" });
    const daemon_dir = try shell.path(&.{ work_dir, "daemon" });
    const dl2_daemon_dir = try shell.path(&.{ work_dir, "dl2-daemon" });
    try shell.makePath(seed_root);
    try shell.makePath(daemon_download);
    try shell.makePath(dl2_root);
    try shell.makePath(seed_daemon_dir);
    try shell.makePath(daemon_dir);
    try shell.makePath(dl2_daemon_dir);
    const payload = try shell.path(&.{ seed_root, "payload.bin" });
    try createPatternFile(payload, 50 * 1024);
    const torrent = try shell.path(&.{ work_dir, "test.torrent" });
    const tracker_url = try shell.fmt("http://127.0.0.1:{d}/announce", .{tracker_port});
    try createTorrent(shell, payload, torrent, tracker_url, null, null);
    const info_hash = try torrentInfoHash(shell, torrent);

    const tracker_dir = try shell.path(&.{ work_dir, "tracker" });
    try shell.makePath(tracker_dir);
    var tracker = try startTracker(shell, tracker_dir, tracker_port, info_hash);
    defer tracker.stop();

    try writeDaemonConfig(shell, seed_daemon_dir, seed_root, "io_uring", "tcp_and_utp", .{ .peer = seed_port, .api = seed_api_port }, false);
    var seed_daemon = try startDaemon(shell, seed_daemon_dir, "seed", null);
    defer seed_daemon.stop();
    try shell.waitForService(&seed_daemon, seed_api_port, 20_000);
    const seed_sid = try apiLogin(shell, seed_api_port);
    try apiPostTorrent(shell, seed_api_port, seed_sid, torrent, try urlEncode(shell, seed_root));
    try apiPostForm(shell, seed_api_port, seed_sid, "/api/v2/torrents/recheck", try shell.fmt("hashes={s}", .{info_hash}));
    try waitForFirstTorrentComplete(shell, seed_api_port, seed_sid, 30);

    try writeDaemonConfig(shell, daemon_dir, daemon_download, "io_uring", "tcp_and_utp", .{ .peer = daemon_peer_port, .api = api_port }, false);
    var daemon = try startDaemon(shell, daemon_dir, "daemon", null);
    defer daemon.stop();
    try shell.waitForService(&daemon, api_port, 20_000);
    const sid = try apiLogin(shell, api_port);
    try apiPostTorrent(shell, api_port, sid, torrent, try urlEncode(shell, daemon_download));
    try waitForFirstTorrentComplete(shell, api_port, sid, 30);
    try shell.exec(&.{ "cmp", payload, try shell.path(&.{ daemon_download, "payload.bin" }) }, .{});

    seed_daemon.stop();
    try writeDaemonConfig(shell, dl2_daemon_dir, dl2_root, "io_uring", "tcp_and_utp", .{ .peer = dl2_port, .api = dl2_api_port }, false);
    var dl2 = try startDaemon(shell, dl2_daemon_dir, "dl2", null);
    defer dl2.stop();
    try shell.waitForService(&dl2, dl2_api_port, 20_000);
    const dl2_sid = try apiLogin(shell, dl2_api_port);
    try apiPostTorrent(shell, dl2_api_port, dl2_sid, torrent, try urlEncode(shell, dl2_root));
    try waitForFirstTorrentComplete(shell, dl2_api_port, dl2_sid, 30);
    try shell.exec(&.{ "cmp", payload, try shell.path(&.{ dl2_root, "payload.bin" }) }, .{});
    std.debug.print("daemon seeding test PASSED\nwork dir: {s}\n", .{work_dir});
}

/// Adds a magnet link to a client that knows nothing else, brings up a seeder
/// afterwards, and compares the files. qBittorrent takes each part once, if it
/// is installed.
fn runMagnets(shell: *Shell) !void {
    const cases = [_]struct { seeder: MagnetProgram, client: MagnetProgram }{
        .{ .seeder = .varuna, .client = .varuna },
        .{ .seeder = .qbittorrent, .client = .varuna },
        .{ .seeder = .varuna, .client = .qbittorrent },
    };
    const has_qbittorrent = api_compat.probe(shell, &.{ "qbittorrent-nox", "--version" }) != null;
    var ran: u32 = 0;
    for (cases) |case| {
        const name = try shell.fmt("{t} seeder, {t} client", .{ case.seeder, case.client });
        if (!has_qbittorrent and (case.seeder == .qbittorrent or case.client == .qbittorrent)) {
            std.debug.print("SKIPPED magnet link, {s}: qbittorrent-nox was not found. Run it in `nix develop .#performance-tools`.\n", .{name});
            continue;
        }
        const work_dir = try shell.createTempDir("varuna-magnet");
        errdefer std.debug.print("magnet link, {s}: FAILED, see {s}\n", .{ name, work_dir });
        const seed_dir = try shell.path(&.{ work_dir, "seed" });
        const client_dir = try shell.path(&.{ work_dir, "client" });
        // Two files, and metadata of more than one 16 KiB piece.
        const content = try shell.path(&.{ seed_dir, "content" });
        try shell.makePath(try shell.path(&.{ content, "sub" }));
        try shell.makePath(client_dir);
        try createPatternFile(try shell.path(&.{ content, "big.bin" }), 20 * 1024 * 1024 + 123);
        try createPatternFile(try shell.path(&.{ content, "sub/small.bin" }), 4567);
        const torrent = try shell.path(&.{ work_dir, "content.torrent" });
        const tracker_port = try shell.ports.take();
        const tracker_url = try shell.fmt("http://127.0.0.1:{d}/announce", .{tracker_port});
        try createTorrent(shell, content, torrent, tracker_url, null, 16 * 1024);
        const info_hash = try torrentInfoHash(shell, torrent);

        const tracker_dir = try shell.path(&.{ work_dir, "tracker" });
        try shell.makePath(tracker_dir);
        var tracker = try startTracker(shell, tracker_dir, tracker_port, info_hash);
        defer tracker.stop();

        // The client starts first. So a varuna client has to ask again for a
        // seeder, and a varuna seeder has to tell what its recheck finds.
        var seeder: ?api_compat.Server = null;
        defer if (seeder) |*server| server.process.stop();
        errdefer if (seeder) |*server| server.process.printLogs();
        const client_work = try shell.path(&.{ work_dir, "client-program" });
        var client = try switch (case.client) {
            .varuna => api_compat.startVaruna(shell, client_work),
            .qbittorrent => api_compat.startQbittorrent(shell, client_work, qbittorrent_config),
        };
        defer client.process.stop();
        errdefer client.process.printLogs();
        const sid = try apiLogin(shell, client.api_port);
        const link = try shell.fmt("magnet:?xt=urn:btih:{s}&dn=from+the+link&tr={s}", .{ info_hash, try urlEncode(shell, tracker_url) });
        try apiPostForm(shell, client.api_port, sid, "/api/v2/torrents/add", try shell.fmt("savepath={s}&urls={s}", .{
            try urlEncode(shell, client_dir), try urlEncode(shell, link),
        }));
        const info_path = try shell.fmt("/api/v2/torrents/info?hashes={s}", .{info_hash});
        const before = try waitForState(shell, client.api_port, sid, info_path, "metaDL", 20);
        if (!std.mem.eql(u8, before.object.get("name").?.string, "from the link")) return error.WrongName;

        seeder = try startMagnetSeeder(shell, case.seeder, work_dir, torrent, seed_dir, info_hash);

        const start = wallTimestamp();
        const deadline = start + 90;
        while (true) {
            try apiPostForm(shell, client.api_port, sid, "/api/v2/torrents/reannounce", try shell.fmt("hashes={s}", .{info_hash}));
            thread.sleep(2 * std.time.ns_per_s);
            const now = (try apiGet(shell, client.api_port, sid, info_path)).array.items[0];
            if (jsonFloat(now.object.get("progress")) >= 1) {
                // qBittorrent keeps the name of the link.
                if (!std.mem.eql(u8, now.object.get("name").?.string, "from the link")) return error.WrongName;
                if (jsonU64(now.object.get("size")) != 20 * 1024 * 1024 + 123 + 4567) return error.WrongSize;
                break;
            }
            if (wallTimestamp() > deadline) {
                std.debug.print("last state of the client: {s}\n", .{now.object.get("state").?.string});
                return error.Timeout;
            }
        }
        const files = try apiGet(shell, client.api_port, sid, try shell.fmt("/api/v2/torrents/files?hash={s}", .{info_hash}));
        if (files.array.items.len != 2) return error.WrongFiles;
        try shell.exec(&.{ "diff", "-r", content, try shell.path(&.{ client_dir, "content" }) }, .{});
        std.debug.print("magnet link, {s}: succeeded after {d} s, the files are equal\n", .{ name, wallTimestamp() - start });
        client.process.stop();
        seeder.?.process.stop();
        tracker.stop();
        shell.removeTree(work_dir);
        ran += 1;
    }
    std.debug.print("magnet links: {d} of {d} cases ran and succeeded\n", .{ ran, cases.len });
}

const MagnetProgram = enum { varuna, qbittorrent };

/// libtorrent bans an IP address for good after it connected to itself there,
/// as it does when the tracker returns its own address. So give it an address of
/// its own.
const qbittorrent_config =
    \\Session\InterfaceAddress=127.0.0.2
;

fn startMagnetSeeder(shell: *Shell, program: MagnetProgram, work_dir: []const u8, torrent: []const u8, seed_dir: []const u8, info_hash: []const u8) !api_compat.Server {
    const program_dir = try shell.path(&.{ work_dir, "seed-program" });
    var seeder = try switch (program) {
        .varuna => api_compat.startVaruna(shell, program_dir),
        .qbittorrent => api_compat.startQbittorrent(shell, program_dir, qbittorrent_config),
    };
    errdefer {
        seeder.process.printLogs();
        seeder.process.stop();
    }
    const sid = try apiLogin(shell, seeder.api_port);
    try apiPostTorrentMultipart(shell, "127.0.0.1", seeder.api_port, sid, torrent, seed_dir);
    // qBittorrent checks the files of a new torrent by itself, and does not
    // finish if it is told to do so meanwhile.
    if (program == .varuna) {
        try apiPostForm(shell, seeder.api_port, sid, "/api/v2/torrents/recheck", try shell.fmt("hashes={s}", .{info_hash}));
    }
    try waitForFirstTorrentComplete(shell, seeder.api_port, sid, 60);
    return seeder;
}

fn waitForState(shell: *Shell, port: u16, sid: []const u8, info_path: []const u8, state: []const u8, timeout_seconds: i64) !std.json.Value {
    const deadline = wallTimestamp() + timeout_seconds;
    while (true) {
        const torrents = (try apiGet(shell, port, sid, info_path)).array.items;
        const got = if (torrents.len > 0) torrents[0].object.get("state").?.string else "no torrent";
        if (std.mem.eql(u8, got, state)) return torrents[0];
        if (wallTimestamp() > deadline) {
            std.debug.print("expected state {s}, got {s}\n", .{ state, got });
            return error.Timeout;
        }
        thread.sleep(200 * std.time.ns_per_ms);
    }
}

/// The reply lives until the program ends.
fn apiGet(shell: *Shell, port: u16, sid: []const u8, path: []const u8) !std.json.Value {
    const url = try shell.fmt("http://127.0.0.1:{d}{s}", .{ port, path });
    const result = try shell.execCapture(&.{ "curl", "-s", "-b", try shell.fmt("SID={s}", .{sid}), url }, .{});
    defer result.deinit(shell.allocator);
    return std.json.parseFromSliceLeaky(std.json.Value, shell.arena.allocator(), result.stdout, .{ .allocate = .alloc_always });
}

fn runWebSeed(shell: *Shell, args: []const []const u8) !void {
    const skip_build = argsContain(args, "--skip-build") or std.mem.eql(u8, shell.envString("SKIP_BUILD", "0"), "1");
    if (!skip_build) {
        const extra = try splitWords(shell.allocator, shell.envString("ZIG_BUILD_EXTRA_ARGS", ""));
        defer shell.allocator.free(extra);
        try buildForBackend(shell, shell.envString("ZIG_EXE", "zig"), "io_uring", extra);
    }

    const work_dir = shell.envOpt("WORK_DIR") orelse try shell.createTempDir("varuna-webseed");
    try shell.makePath(work_dir);
    const tracker_port = try shell.envPortOrFree("TRACKER_PORT");
    const web_seed_port = try shell.envPortOrFree("WEB_SEED_PORT");
    const api_port = try shell.envPortOrFree("API_PORT");
    const peer_port = try shell.envPortOrFree("PEER_PORT");

    const seed_files = try shell.path(&.{ work_dir, "seed-files" });
    const download_root = try shell.path(&.{ work_dir, "download-root" });
    const daemon_dir = try shell.path(&.{ work_dir, "daemon" });
    try shell.makePath(seed_files);
    try shell.makePath(download_root);
    try shell.makePath(daemon_dir);

    var web_seed = try shell.spawnLogged(
        &.{ "python3", try shell.path(&.{ shell.root, "scripts/web_seed_server.py" }), "--port", try shell.fmt("{d}", .{web_seed_port}), "--dir", seed_files, "--bind", "127.0.0.1" },
        .{
            .cwd = shell.root,
            .stdout_log = try shell.path(&.{ work_dir, "web-seed.log" }),
            .stderr_log = try shell.path(&.{ work_dir, "web-seed.err" }),
        },
    );
    defer web_seed.stop();
    try shell.waitForService(&web_seed, web_seed_port, 10_000);

    try shell.writeFile(try shell.path(&.{ daemon_dir, "varuna.toml" }), try shell.fmt(
        \\[daemon]
        \\api_port = {d}
        \\api_bind = "127.0.0.1"
        \\api_username = "admin"
        \\api_password = "adminadmin"
        \\
        \\[storage]
        \\data_dir = "{s}"
        \\resume_db = ":memory:"
        \\
        \\[network]
        \\port_min = {d}
        \\port_max = {d}
        \\dht = false
        \\pex = false
        \\encryption = "disabled"
        \\transport = "tcp_only"
        \\web_seed_max_request_bytes = 4194304
        \\
    , .{ api_port, download_root, peer_port, peer_port }));
    var daemon = try startDaemon(shell, daemon_dir, "web-seed", null);
    defer daemon.stop();
    try shell.waitForService(&daemon, api_port, 20_000);
    const sid = try apiLogin(shell, api_port);

    // `at_root`: the URL is only the directory that holds the payload.
    const scenarios = [_]struct { name: []const u8, bytes: u64, max_request: u64, at_root: bool = false, multi_file: bool = false }{
        .{ .name = "one file.bin", .bytes = 300_000, .max_request = 1024 * 1024, .at_root = true },
        .{ .name = "many files", .bytes = 300_000, .max_request = 1024 * 1024, .at_root = true, .multi_file = true },
        .{ .name = "scenario1.bin", .bytes = 1 * 1024 * 1024, .max_request = 8 * 1024 * 1024 },
        .{ .name = "scenario2.bin", .bytes = 4 * 1024 * 1024, .max_request = 1 * 1024 * 1024 },
        .{ .name = "scenario3.bin", .bytes = 8 * 1024 * 1024, .max_request = 512 * 1024 },
    };
    const tracker_url = try shell.fmt("http://127.0.0.1:{d}/announce", .{tracker_port});

    for (scenarios) |scenario| {
        try clearDir(download_root);
        const payload = try shell.path(&.{ seed_files, scenario.name });
        if (scenario.multi_file) {
            try shell.makePath(try shell.path(&.{ payload, "sub dir" }));
            try createPatternFile(try shell.path(&.{ payload, "a b.bin" }), scenario.bytes);
            try createPatternFile(try shell.path(&.{ payload, "sub dir", "c&d.bin" }), scenario.bytes + 7);
        } else try createPatternFile(payload, scenario.bytes);
        const torrent = try shell.path(&.{ work_dir, try shell.fmt("{s}.torrent", .{fs.path.stem(scenario.name)}) });
        const web_seed_url = try shell.fmt("http://127.0.0.1:{d}/{s}", .{ web_seed_port, if (scenario.at_root) "" else scenario.name });
        try createTorrent(shell, payload, torrent, tracker_url, web_seed_url, 262144);
        const info_hash = try torrentInfoHash(shell, torrent);
        const tracker_dir = try shell.path(&.{ work_dir, try shell.fmt("tracker-{s}", .{fs.path.stem(scenario.name)}) });
        try shell.makePath(tracker_dir);
        var tracker = try startTracker(shell, tracker_dir, tracker_port, info_hash);
        defer tracker.stop();

        try apiPostForm(shell, api_port, sid, "/api/v2/app/setPreferences", try shell.fmt("json={{\"web_seed_max_request_bytes\":{d}}}", .{scenario.max_request}));
        shell.exec(&.{ "curl", "-s", try shell.fmt("http://127.0.0.1:{d}/_reset", .{web_seed_port}) }, .{}) catch {};
        try apiPostTorrent(shell, api_port, sid, torrent, try urlEncode(shell, download_root));
        try waitForFirstTorrentComplete(shell, api_port, sid, 120);
        try printReceived(shell, api_port, sid, scenario.name);
        try shell.exec(&.{ "diff", "-r", payload, try shell.path(&.{ download_root, scenario.name }) }, .{});
        tracker.stop();
        try deleteAllTorrents(shell, api_port, sid);
    }
    std.debug.print("web seed scenarios PASSED\nwork dir: {s}\n", .{work_dir});
}

/// Values with `&`, `+` and `%` must reach the daemon whole, and a refused
/// request must give a non-zero exit code.
fn runCtl(shell: *Shell) !void {
    const work_dir = try shell.createTempDir("varuna-ctl");
    const api_port = try shell.envPortOrFree("API_PORT");
    const peer_port = try shell.envPortOrFree("PEER_PORT");
    try shell.writeFile(try shell.path(&.{ work_dir, "varuna.toml" }), try shell.fmt(
        \\[daemon]
        \\api_port = {d}
        \\api_bind = "127.0.0.1"
        \\api_username = "admin"
        \\api_password = "a+b&c=%41"
        \\
        \\[storage]
        \\data_dir = "{s}"
        \\resume_db = ":memory:"
        \\
        \\[network]
        \\port_min = {d}
        \\port_max = {d}
        \\dht = false
        \\pex = false
        \\
    , .{ api_port, work_dir, peer_port, peer_port }));
    var daemon = try startDaemon(shell, work_dir, "ctl", null);
    defer daemon.stop();
    try shell.waitForService(&daemon, api_port, 20_000);

    const hash = "0102030405060708091011121314151617181920";
    const save_path = try shell.path(&.{ work_dir, "a&b+c" });
    const magnet = "magnet:?xt=urn:btih:" ++ hash ++ "&dn=AT%26T&tr=http%3A%2F%2F127.0.0.1%3A1%2Fa";
    try ctlExpect(shell, work_dir, &.{ "add", "--magnet", magnet, "--save-path", save_path }, "Ok.");
    try ctlExpect(shell, work_dir, &.{ "status", hash }, "\"name\":\"AT&T\"");
    try ctlExpect(shell, work_dir, &.{ "status", hash }, save_path);

    const list = try shell.path(&.{ work_dir, "list.p2p" });
    try shell.writeFile(list, "AT&T:1.0.0.0-1.0.0.255\nB+C:2.0.0.0-2.0.0.255\n");
    try ctlExpect(shell, work_dir, &.{ "import-banlist", list }, "\"imported\":2");

    for ([_][]const []const u8{
        &.{ "properties", "0000000000000000000000000000000000000000" },
        &.{ "add", "--magnet", magnet },
        &.{ "--password", "a b&c=%41", "version" },
        &.{ "version", "extra" },
        &.{ "shutdown", "--timeout", "soon" },
    }) |args| {
        if (ctlExpect(shell, work_dir, args, "")) |_| return error.CtlHidAnError else |err| switch (err) {
            error.CommandFailed => {},
            else => return err,
        }
    }
    try ctlExpect(shell, work_dir, &.{ "shutdown", "--timeout", "0" }, "Shutdown initiated");
    std.debug.print("varuna-ctl scenarios PASSED\nwork dir: {s}\n", .{work_dir});
}

fn ctlExpect(shell: *Shell, config_dir: []const u8, args: []const []const u8, needle: []const u8) !void {
    const exe = try shell.path(&.{ shell.root, "zig-out/bin/varuna-ctl" });
    const argv = try std.mem.concat(shell.allocator, []const u8, &.{ &.{exe}, args });
    defer shell.allocator.free(argv);
    const result = try shell.execCapture(argv, .{ .cwd = config_dir });
    defer result.deinit(shell.allocator);
    if (std.mem.indexOf(u8, result.stdout, needle) != null) return;
    std.debug.print("expected {s} in: {s}\n", .{ needle, result.stdout });
    return error.UnexpectedCtlOutput;
}

fn runSelectiveDownload(shell: *Shell, args: []const []const u8) !void {
    const skip_build = argsContain(args, "--skip-build") or std.mem.eql(u8, shell.envString("SKIP_BUILD", "0"), "1");
    if (!skip_build) {
        const extra = try splitWords(shell.allocator, shell.envString("ZIG_BUILD_EXTRA_ARGS", ""));
        defer shell.allocator.free(extra);
        try buildForBackend(shell, shell.envString("ZIG_EXE", "zig"), "io_uring", extra);
    }

    const work_dir = shell.envOpt("WORK_DIR") orelse try shell.createTempDir("varuna-selective");
    const tracker_port = try shell.envPortOrFree("TRACKER_PORT");
    const seed_port = try shell.envPortOrFree("SEED_PORT");
    const seed_api_port = try shell.envPortOrFree("SEED_API_PORT");
    const api_port = try shell.envPortOrFree("DAEMON_API_PORT");
    const peer_port = try shell.envPortOrFree("DAEMON_PEER_PORT");
    const payload_dir = try shell.path(&.{ work_dir, "seed-root/multitest" });
    const seed_daemon_dir = try shell.path(&.{ work_dir, "seed-daemon" });
    const daemon_dir = try shell.path(&.{ work_dir, "daemon" });
    const download_root = try shell.path(&.{ work_dir, "download-root" });
    try shell.makePath(payload_dir);
    try shell.makePath(seed_daemon_dir);
    try shell.makePath(daemon_dir);
    try shell.makePath(download_root);
    try createPatternFile(try shell.path(&.{ payload_dir, "file_small.bin" }), 50 * 1024);
    try createPatternFile(try shell.path(&.{ payload_dir, "file_medium.bin" }), 100 * 1024);
    try createPatternFile(try shell.path(&.{ payload_dir, "file_large.bin" }), 200 * 1024);

    const torrent = try shell.path(&.{ work_dir, "multitest.torrent" });
    const tracker_url = try shell.fmt("http://127.0.0.1:{d}/announce", .{tracker_port});
    try createTorrent(shell, payload_dir, torrent, tracker_url, null, 16384);
    const info_hash = try torrentInfoHash(shell, torrent);

    const tracker_dir = try shell.path(&.{ work_dir, "tracker" });
    try shell.makePath(tracker_dir);
    var tracker = try startTracker(shell, tracker_dir, tracker_port, info_hash);
    defer tracker.stop();

    try writeDaemonConfig(shell, seed_daemon_dir, try shell.path(&.{ work_dir, "seed-root" }), "io_uring", "tcp_and_utp", .{ .peer = seed_port, .api = seed_api_port }, false);
    var seed_daemon = try startDaemon(shell, seed_daemon_dir, "seed", null);
    defer seed_daemon.stop();
    try shell.waitForService(&seed_daemon, seed_api_port, 20_000);
    const seed_sid = try apiLogin(shell, seed_api_port);
    try apiPostTorrent(shell, seed_api_port, seed_sid, torrent, try urlEncode(shell, try shell.path(&.{ work_dir, "seed-root" })));
    try apiPostForm(shell, seed_api_port, seed_sid, "/api/v2/torrents/recheck", try shell.fmt("hashes={s}", .{info_hash}));
    try waitForFirstTorrentComplete(shell, seed_api_port, seed_sid, 30);

    try writeDaemonConfig(shell, daemon_dir, download_root, "io_uring", "tcp_and_utp", .{ .peer = peer_port, .api = api_port }, false);
    var daemon = try startDaemon(shell, daemon_dir, "selective", null);
    defer daemon.stop();
    try shell.waitForService(&daemon, api_port, 20_000);
    const sid = try apiLogin(shell, api_port);
    try apiPostTorrent(shell, api_port, sid, torrent, try urlEncode(shell, download_root));
    try apiPostForm(shell, api_port, sid, "/api/v2/torrents/filePrio", try shell.fmt("hash={s}&id=0|2&priority=0", .{info_hash}));
    const torrent_name = try torrentName(shell, torrent);
    try waitForFileEqual(
        try shell.path(&.{ payload_dir, "file_medium.bin" }),
        try shell.path(&.{ download_root, torrent_name, "file_medium.bin" }),
        120,
    );
    std.debug.print("selective file download test PASSED\nwork dir: {s}\n", .{work_dir});
}

fn runE2eDownloads(shell: *Shell, args: []const []const u8) !void {
    var filtered = std.ArrayList([]const u8).empty;
    defer filtered.deinit(shell.allocator);
    var skip_build = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--skip-build")) {
            skip_build = true;
        } else {
            try filtered.append(shell.allocator, arg);
        }
    }

    var real_args = std.ArrayList([]const u8).empty;
    defer real_args.deinit(shell.allocator);
    try real_args.appendSlice(shell.allocator, &.{ "--duration", shell.envString("DURATION", "600") });
    if (skip_build) try real_args.append(shell.allocator, "--skip-build");
    if (filtered.items.len >= 1 and std.mem.eql(u8, filtered.items[0], "single")) {
        if (filtered.items.len < 2) return error.InvalidArgument;
        try real_args.appendSlice(shell.allocator, &.{ "--torrent", filtered.items[1] });
    } else if (filtered.items.len >= 1 and std.mem.eql(u8, filtered.items[0], "multi")) {
        for (filtered.items[1..]) |path| try real_args.appendSlice(shell.allocator, &.{ "--torrent", path });
    } else if (filtered.items.len >= 1 and std.mem.eql(u8, filtered.items[0], "quick")) {
        try real_args.appendSlice(shell.allocator, &.{ "--torrent", try shell.path(&.{ shell.root, "testdata/torrents/LibreELEC-Generic.x86_64-12.2.1.img.gz.torrent" }) });
    } else {
        try real_args.appendSlice(shell.allocator, &.{
            "--torrent", try shell.path(&.{ shell.root, "testdata/torrents/LibreELEC-Generic.x86_64-12.2.1.img.gz.torrent" }),
            "--torrent", try shell.path(&.{ shell.root, "testdata/torrents/kali-linux-installer.torrent" }),
            "--torrent", try shell.path(&.{ shell.root, "testdata/torrents/debian-13.4.0-amd64-netinst.iso.torrent" }),
        });
    }
    try runRealTorrents(shell, real_args.items);
}

fn parseDockerConformanceConfig(shell: *Shell, args: []const []const u8) !DockerConformanceConfig {
    var config = DockerConformanceConfig{
        .timeout_seconds = try shell.envInt(u64, "TIMEOUT", 180),
        .compose_file = shell.envOpt("COMPOSE_FILE"),
        .skip_build = std.mem.eql(u8, shell.envString("SKIP_BUILD", "0"), "1"),
        .zig_exe = shell.envString("ZIG_EXE", "zig"),
    };

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--timeout")) {
            i += 1;
            config.timeout_seconds = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--compose-file")) {
            i += 1;
            config.compose_file = args[i];
        } else if (std.mem.eql(u8, args[i], "--skip-build")) {
            config.skip_build = true;
        } else if (std.mem.eql(u8, args[i], "--zig-exe")) {
            i += 1;
            config.zig_exe = args[i];
        } else {
            std.debug.print("unknown docker-conformance option: {s}\n", .{args[i]});
            return error.InvalidArgument;
        }
    }

    return config;
}

fn runDockerConformance(shell: *Shell, args: []const []const u8) !void {
    const config = try parseDockerConformanceConfig(shell, args);
    const compose_file = config.compose_file orelse try shell.path(&.{ shell.root, "test/docker/docker-compose.yml" });
    var report = ConformanceReport{ .shell = shell };
    defer report.deinit();

    if (!config.skip_build) {
        std.debug.print("[conformance] building varuna\n", .{});
        try shell.exec(&.{ config.zig_exe, "build" }, .{});
    }

    std.debug.print("[conformance] starting Docker Compose services\n", .{});
    try shell.exec(&.{ "docker", "compose", "-f", compose_file, "build" }, .{});
    try shell.exec(&.{ "docker", "compose", "-f", compose_file, "up", "-d" }, .{});
    defer dockerComposeDown(shell, compose_file);

    try waitForComposeHealth(shell, compose_file, config.poll_interval_seconds);

    const torrent_file = try shell.fmt("/tmp/conformance-{d}.torrent", .{wallNanoTimestamp()});
    defer fs.cwd().deleteFile(torrent_file) catch {};
    try shell.exec(&.{ "docker", "compose", "-f", compose_file, "cp", "setup:/shared/torrents/testfile.torrent", torrent_file }, .{});
    std.debug.print("[conformance] extracted torrent file to {s}\n", .{torrent_file});

    std.debug.print("[conformance] === Test A: qBittorrent -> varuna ===\n", .{});
    const qbt_seed_sid = qbtLogin(shell, compose_file, "127.0.0.1", 8080, "qbittorrent-seed") catch null;
    if (qbt_seed_sid) |sid| {
        try apiPostTorrentMultipart(shell, "127.0.0.1", 8080, sid, torrent_file, "/downloads");
        std.debug.print("[conformance] torrent added to qBittorrent seeder\n", .{});
        thread.sleep(5 * std.time.ns_per_s);

        const varuna_dl_sid = apiLoginHostRequired(shell, "127.0.0.1", 8081, "admin", "adminadmin") catch null;
        if (varuna_dl_sid) |varuna_sid| {
            try apiPostTorrentMultipart(shell, "127.0.0.1", 8081, varuna_sid, torrent_file, "/data");
            std.debug.print("[conformance] torrent added to varuna downloader\n", .{});
            if (try waitForApiCompletion(shell, "varuna-download", 8081, varuna_sid, config.timeout_seconds, config.poll_interval_seconds)) {
                const orig_hash = try composeSha256(shell, compose_file, "qbittorrent-seed", "/downloads/testfile.bin");
                const dl_hash = try composeSha256(shell, compose_file, "varuna-download", "/data/testfile.bin");
                if (std.mem.eql(u8, orig_hash, dl_hash)) {
                    try report.pass("qBittorrent->varuna transfer + integrity");
                } else {
                    try report.fail(try shell.fmt("qBittorrent->varuna integrity (orig={s}, dl={s})", .{ orig_hash, dl_hash }));
                }
            } else {
                try report.fail("qBittorrent->varuna transfer timed out");
            }
        } else {
            try report.fail("varuna downloader login");
        }
    } else {
        try report.fail("qBittorrent seeder login");
    }

    std.debug.print("[conformance] === Test B: varuna -> qBittorrent ===\n", .{});
    const varuna_seed_sid = apiLoginHostRequired(shell, "127.0.0.1", 8082, "admin", "adminadmin") catch null;
    if (varuna_seed_sid) |sid| {
        try apiPostTorrentMultipart(shell, "127.0.0.1", 8082, sid, torrent_file, "/data");
        std.debug.print("[conformance] torrent added to varuna seeder\n", .{});
        thread.sleep(5 * std.time.ns_per_s);

        const qbt_dl_sid = qbtLogin(shell, compose_file, "127.0.0.1", 8083, "qbittorrent-download") catch null;
        if (qbt_dl_sid) |qbt_sid| {
            try apiPostTorrentMultipart(shell, "127.0.0.1", 8083, qbt_sid, torrent_file, "/downloads");
            std.debug.print("[conformance] torrent added to qBittorrent downloader\n", .{});
            if (try waitForApiCompletion(shell, "qbittorrent-download", 8083, qbt_sid, config.timeout_seconds, config.poll_interval_seconds)) {
                const orig_hash = try composeSha256(shell, compose_file, "varuna-seed", "/data/testfile.bin");
                const dl_hash = try composeSha256(shell, compose_file, "qbittorrent-download", "/downloads/testfile.bin");
                if (std.mem.eql(u8, orig_hash, dl_hash)) {
                    try report.pass("varuna->qBittorrent transfer + integrity");
                } else {
                    try report.fail(try shell.fmt("varuna->qBittorrent integrity (orig={s}, dl={s})", .{ orig_hash, dl_hash }));
                }
            } else {
                try report.fail("varuna->qBittorrent transfer timed out");
            }
        } else {
            try report.fail("qBittorrent downloader login");
        }
    } else {
        try report.fail("varuna seeder login");
    }

    std.debug.print(
        \\[conformance]
        \\[conformance] ========================================
        \\[conformance]   Conformance Test Results
        \\[conformance] ========================================
        \\
    , .{});
    for (report.tests.items) |test_result| std.debug.print("[conformance]   {s}\n", .{test_result});
    std.debug.print(
        \\[conformance] ----------------------------------------
        \\[conformance]   Total: {d}  Pass: {d}  Fail: {d}
        \\[conformance] ========================================
        \\
    , .{ report.pass_count + report.fail_count, report.pass_count, report.fail_count });

    if (report.fail_count > 0) {
        dumpComposeLogs(shell, compose_file, "50");
        return error.CommandFailed;
    }

    std.debug.print("[conformance] all conformance tests passed\n", .{});
}

fn dockerComposeDown(shell: *Shell, compose_file: []const u8) void {
    std.debug.print("[conformance] cleaning up containers\n", .{});
    shell.exec(&.{ "docker", "compose", "-f", compose_file, "down", "-v", "--remove-orphans" }, .{}) catch {};
}

fn waitForComposeHealth(shell: *Shell, compose_file: []const u8, poll_interval_seconds: u64) !void {
    const services = [_][]const u8{ "qbittorrent-seed", "varuna-download", "varuna-seed", "qbittorrent-download" };
    const timeout_seconds: i64 = 120;
    const deadline = wallTimestamp() + timeout_seconds;
    std.debug.print("[conformance] waiting for services to become healthy\n", .{});
    while (wallTimestamp() < deadline) {
        var all_healthy = true;
        for (services) |service| {
            if (!try composeServiceHealthy(shell, compose_file, service)) {
                all_healthy = false;
                break;
            }
        }
        if (all_healthy) {
            std.debug.print("[conformance] all services healthy\n", .{});
            return;
        }
        thread.sleep(poll_interval_seconds * std.time.ns_per_s);
    }

    std.debug.print("[conformance] services did not become healthy within {d}s\n", .{timeout_seconds});
    shell.exec(&.{ "docker", "compose", "-f", compose_file, "ps" }, .{}) catch {};
    dumpComposeLogs(shell, compose_file, "30");
    return error.Timeout;
}

fn composeServiceHealthy(shell: *Shell, compose_file: []const u8, service: []const u8) !bool {
    const result = shell.execCapture(&.{ "docker", "compose", "-f", compose_file, "ps", "--format", "json", service }, .{ .max_output_bytes = 1024 * 1024 }) catch return false;
    defer result.deinit(shell.allocator);
    return std.mem.indexOf(u8, result.stdout, "\"Health\":\"healthy\"") != null or
        std.mem.indexOf(u8, result.stdout, "\"Health\": \"healthy\"") != null;
}

fn qbtLogin(shell: *Shell, compose_file: []const u8, host: []const u8, port: u16, container_name: []const u8) ![]const u8 {
    if (try apiLoginHost(shell, host, port, "admin", "adminadmin")) |sid| return sid;

    const logs = try shell.execCapture(&.{ "docker", "compose", "-f", compose_file, "logs", container_name }, .{ .max_output_bytes = 8 * 1024 * 1024 });
    defer logs.deinit(shell.allocator);
    const temporary_password = parseQbtTemporaryPassword(shell, logs.stdout) orelse return error.LoginFailed;
    if (try apiLoginHost(shell, host, port, "admin", temporary_password)) |sid| return sid;
    return error.LoginFailed;
}

fn parseQbtTemporaryPassword(shell: *Shell, logs: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, logs, '\n');
    while (lines.next()) |line| {
        const password_pos = std.mem.indexOf(u8, line, "temporary password") orelse continue;
        const after_phrase = line[password_pos..];
        const colon_pos = std.mem.indexOfScalar(u8, after_phrase, ':') orelse continue;
        const tail = std.mem.trim(u8, after_phrase[colon_pos + 1 ..], " \t\r\n");
        var fields = std.mem.tokenizeAny(u8, tail, " \t\r\n");
        if (fields.next()) |password| found = password;
    }
    if (found) |password| return shell.fmt("{s}", .{password}) catch null;
    return null;
}

fn apiPostTorrentMultipart(shell: *Shell, host: []const u8, port: u16, sid: []const u8, torrent_path: []const u8, save_path: []const u8) !void {
    const url = try shell.fmt("http://{s}:{d}/api/v2/torrents/add", .{ host, port });
    const cookie = try shell.fmt("SID={s}", .{sid});
    const torrent_form = try shell.fmt("torrents=@{s}", .{torrent_path});
    const save_form = try shell.fmt("savepath={s}", .{save_path});
    try shell.exec(&.{ "curl", "-s", "-b", cookie, url, "-F", torrent_form, "-F", save_form }, .{});
}

fn waitForApiCompletion(shell: *Shell, label: []const u8, port: u16, sid: []const u8, timeout_seconds: u64, poll_interval_seconds: u64) !bool {
    const deadline = wallTimestamp() + @as(i64, @intCast(timeout_seconds));
    std.debug.print("[conformance] waiting for {s} to complete (timeout: {d}s)\n", .{ label, timeout_seconds });
    var last_progress: f64 = -1;
    while (wallTimestamp() < deadline) {
        const snapshots = apiTorrentSnapshots(shell, port, sid) catch {
            thread.sleep(poll_interval_seconds * std.time.ns_per_s);
            continue;
        };
        defer freeSnapshots(shell.allocator, snapshots);
        if (snapshots.len > 0) {
            last_progress = snapshots[0].progress;
            if (snapshots[0].progress >= 1.0) {
                std.debug.print("[conformance] {s} complete (progress={d:.3})\n", .{ label, snapshots[0].progress });
                return true;
            }
        }
        thread.sleep(poll_interval_seconds * std.time.ns_per_s);
    }
    if (last_progress >= 0) {
        std.debug.print("[conformance] {s} timed out after {d}s (progress={d:.3})\n", .{ label, timeout_seconds, last_progress });
    } else {
        std.debug.print("[conformance] {s} timed out after {d}s (progress=unknown)\n", .{ label, timeout_seconds });
    }
    return false;
}

fn composeSha256(shell: *Shell, compose_file: []const u8, service: []const u8, path: []const u8) ![]const u8 {
    const result = try shell.execCapture(&.{ "docker", "compose", "-f", compose_file, "exec", "-T", service, "sha256sum", path }, .{ .max_output_bytes = 1024 * 1024 });
    defer result.deinit(shell.allocator);
    var fields = std.mem.tokenizeAny(u8, result.stdout, " \t\r\n");
    return try shell.fmt("{s}", .{fields.next() orelse return error.UnexpectedOutput});
}

fn dumpComposeLogs(shell: *Shell, compose_file: []const u8, tail: []const u8) void {
    const result = shell.execCapture(&.{ "docker", "compose", "-f", compose_file, "logs", "--tail", tail }, .{ .max_output_bytes = 16 * 1024 * 1024 }) catch return;
    defer result.deinit(shell.allocator);
    if (result.stdout.len > 0) std.debug.print("{s}\n", .{result.stdout});
    if (result.stderr.len > 0) std.debug.print("{s}\n", .{result.stderr});
}

fn createPatternFile(path: []const u8, bytes: u64) !void {
    var file = try fs.cwd().createFile(path, .{ .truncate = true });
    defer file.close();
    var buf: [8192]u8 = undefined;
    var seed: u8 = 17;
    var remaining = bytes;
    while (remaining > 0) {
        for (&buf) |*b| {
            seed = seed *% 131 +% 29;
            b.* = seed;
        }
        const n: usize = @intCast(@min(remaining, buf.len));
        try file.writeAll(buf[0..n]);
        remaining -= n;
    }
}

fn torrentInfoHash(shell: *Shell, torrent_path: []const u8) ![]const u8 {
    const inspect = try shell.execCapture(&.{ try shell.path(&.{ shell.root, "zig-out/bin/varuna-tools" }), "inspect", torrent_path }, .{});
    defer inspect.deinit(shell.allocator);
    return try parseInfoHash(shell, inspect.stdout);
}

fn torrentName(shell: *Shell, torrent_path: []const u8) ![]const u8 {
    const inspect = try shell.execCapture(&.{ try shell.path(&.{ shell.root, "zig-out/bin/varuna-tools" }), "inspect", torrent_path }, .{});
    defer inspect.deinit(shell.allocator);
    var it = std.mem.splitScalar(u8, inspect.stdout, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "name=")) return try shell.fmt("{s}", .{line["name=".len..]});
    }
    return error.MissingTorrentName;
}

fn waitForFileText(path: []const u8, needle: []const u8, timeout_ms: u64) !void {
    const deadline = wallMilliTimestamp() + @as(i64, @intCast(timeout_ms));
    while (wallMilliTimestamp() < deadline) {
        const bytes = fs.cwd().readFileAlloc(std.heap.page_allocator, path, 1024 * 1024) catch {
            thread.sleep(50 * std.time.ns_per_ms);
            continue;
        };
        defer std.heap.page_allocator.free(bytes);
        if (std.mem.indexOf(u8, bytes, needle) != null) return;
        thread.sleep(50 * std.time.ns_per_ms);
    }
    return error.Timeout;
}

fn waitForFileEqual(expected_path: []const u8, actual_path: []const u8, timeout_seconds: u64) !void {
    const expected = try fs.cwd().readFileAlloc(std.heap.page_allocator, expected_path, 64 * 1024 * 1024);
    defer std.heap.page_allocator.free(expected);
    const deadline = wallTimestamp() + @as(i64, @intCast(timeout_seconds));
    while (wallTimestamp() < deadline) {
        const actual = fs.cwd().readFileAlloc(std.heap.page_allocator, actual_path, 64 * 1024 * 1024) catch {
            thread.sleep(std.time.ns_per_s);
            continue;
        };
        defer std.heap.page_allocator.free(actual);
        if (std.mem.eql(u8, expected, actual)) return;
        thread.sleep(std.time.ns_per_s);
    }
    return error.Timeout;
}

fn deleteAllTorrents(shell: *Shell, port: u16, sid: []const u8) !void {
    const snapshots = try apiTorrentSnapshots(shell, port, sid);
    defer freeSnapshots(shell.allocator, snapshots);
    for (snapshots) |snapshot| {
        try apiPostForm(shell, port, sid, "/api/v2/torrents/delete", try shell.fmt("hashes={s}&deleteFiles=true", .{snapshot.hash}));
    }
}

fn clearDir(path: []const u8) !void {
    var dir = fs.cwd().openDir(path, .{ .iterate = true }) catch return;
    defer dir.close();
    var it = dir.iterate();
    while (try it.next()) |entry| {
        try dir.deleteTree(entry.name);
    }
}

fn pathExists(path: []const u8) bool {
    fs.cwd().access(path, .{}) catch return false;
    return true;
}

fn isSymlink(path: []const u8) bool {
    var buf: [fs.max_path_bytes]u8 = undefined;
    _ = fs.cwd().readLink(path, &buf) catch return false;
    return true;
}

fn ensureParentDir(shell: *Shell, path: []const u8) !void {
    if (fs.path.dirname(path)) |parent| try shell.makePath(parent);
}

fn ensureFileContainsLine(shell: *Shell, path: []const u8, line: []const u8) !void {
    const existing_or_empty = fs.cwd().readFileAlloc(shell.allocator, path, 1024 * 1024) catch null;
    defer if (existing_or_empty) |existing| shell.allocator.free(existing);
    if (existing_or_empty) |existing| {
        var it = std.mem.splitScalar(u8, existing, '\n');
        while (it.next()) |existing_line| {
            if (std.mem.eql(u8, std.mem.trim(u8, existing_line, "\r"), line)) return;
        }
    }
    var file = try fs.cwd().createFile(path, .{ .truncate = false });
    defer file.close();
    try file.seekFromEnd(0);
    try file.writeAll(try shell.fmt("\n# varuna-automation setup-worktree\n{s}\n", .{line}));
}

fn argsContain(args: []const []const u8, needle: []const u8) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, needle)) return true;
    }
    return false;
}

fn urlEncode(shell: *Shell, input: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    defer out.deinit(shell.arena.allocator());
    for (input) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~' or c == '/') {
            try out.append(shell.arena.allocator(), c);
        } else {
            try out.print(shell.arena.allocator(), "%{X:0>2}", .{c});
        }
    }
    return try out.toOwnedSlice(shell.arena.allocator());
}

test {
    _ = @import("PortAllocator.zig");
    _ = Shell;
    _ = api_compat;
}

test "swarm ports follow the port base only when one is set" {
    const from_base = SwarmPortChoices.fromBase(20_000);
    try std.testing.expectEqual(20_000, from_base.tracker.?);
    try std.testing.expectEqual(20_004, from_base.download_api.?);
    try std.testing.expectEqual(null, SwarmPortChoices.fromBase(null).tracker);
}
