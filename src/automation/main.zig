const std = @import("std");
const builtin = @import("builtin");
const printReport = @import("logging").report;
const Shell = @import("shell.zig");
const harness = @import("harness.zig");
const swarm_scenarios = @import("swarm_scenarios.zig");
const qbittorrent = @import("qbittorrent.zig");
const syscall_policy = @import("syscall_policy.zig");
const perf_history = @import("perf_history.zig");
const large_install = @import("large_install.zig");
const verify = @import("verify.zig");

const apiLogin = harness.apiLogin;
const apiLoginHost = harness.apiLoginHost;
const apiLoginHostRequired = harness.apiLoginHostRequired;
const apiPostForm = harness.apiPostForm;
const apiPostTorrent = harness.apiPostTorrent;
const apiPostTorrentMultipart = harness.apiPostTorrentMultipart;
const apiTorrentSnapshots = harness.apiTorrentSnapshots;
const argsContain = harness.argsContain;
const clearDir = harness.clearDir;
const createPatternFile = harness.createPatternFile;
const createTorrent = harness.createTorrent;
const DaemonPorts = harness.DaemonPorts;
const deleteAllTorrents = harness.deleteAllTorrents;
const findExecutable = harness.findExecutable;
const freeSnapshots = harness.freeSnapshots;
const tiny_tracker = @import("tiny_tracker.zig");
const opentrackerArgv = harness.opentrackerArgv;
const parseInfoHash = harness.parseInfoHash;
const parseQbtTemporaryPassword = harness.parseQbtTemporaryPassword;
const qbtLoginFromLogs = harness.qbtLoginFromLogs;
const splitWords = harness.splitWords;
const startDaemon = harness.startDaemon;
const startTracker = harness.startTracker;
const torrentInfoHash = harness.torrentInfoHash;
const torrentName = harness.torrentName;
const TorrentSnapshot = harness.TorrentSnapshot;
const urlEncode = harness.urlEncode;
const waitForFirstTorrentComplete = harness.waitForFirstTorrentComplete;
const wallNow = harness.wallNow;
const wallTimestamp = harness.wallTimestamp;
const writeDaemonConfig = harness.writeDaemonConfig;
const writeTrackerConfig = harness.writeTrackerConfig;
const api_compat = @import("api_compat.zig");
const formal = @import("formal.zig");
const mutants = @import("mutants.zig");
const restart = @import("restart.zig");
const run_tests = @import("run_tests.zig");

const fs = @import("fs_compat");
const thread = @import("thread_compat");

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
    backend: []const u8 = harness.default_backend,
    runtime_backend: []const u8 = harness.default_backend,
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
    backend: []const u8 = harness.default_backend,
    runtime_backend: []const u8 = harness.default_backend,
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
        printReport("[conformance] PASS: {s}\n", .{label});
        self.pass_count += 1;
        try self.tests.append(self.shell.allocator, try self.shell.fmt("PASS: {s}", .{label}));
    }

    fn fail(self: *ConformanceReport, label: []const u8) !void {
        printReport("[conformance] FAIL: {s}\n", .{label});
        self.fail_count += 1;
        try self.tests.append(self.shell.allocator, try self.shell.fmt("FAIL: {s}", .{label}));
    }
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    var shell = try Shell.init(allocator, init.minimal, init.io);
    defer shell.deinit();
    errdefer shell.printKeptDirs();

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
        printReport(
            \\swarm demo succeeded
            \\backend: {s}
            \\transport_mode: {s}
            \\payload_bytes: {d}
            \\transfer_seconds: {d:.3}
            \\
        , .{
            config.runtime_backend,
            config.transport,
            result.payload_bytes,
            result.transfer_seconds,
        });
    } else if (std.mem.eql(u8, args[1], "verify")) {
        try verify.run(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "scenarios")) {
        try swarm_scenarios.run(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "qbittorrent")) {
        try qbittorrent.run(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "syscalls")) {
        try syscall_policy.run(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "perf-history")) {
        try perf_history.run(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "large-install")) {
        try large_install.run(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "backend-swarm")) {
        try runBackendSwarmMatrix(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "real-torrents")) {
        try runRealTorrents(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "real-torrent-parity")) {
        try runRealTorrentParity(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "tracker")) {
        try runTrackerCommand(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "tiny-tracker")) {
        if (args.len != 3) return error.InvalidArgument;
        try tiny_tracker.run(allocator, try std.fmt.parseInt(u16, args[2], 10));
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
    } else if (std.mem.eql(u8, args[1], "restart")) {
        try restart.run(&shell);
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
    } else if (std.mem.eql(u8, args[1], "run-tests")) {
        try run_tests.run(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "verify-tla")) {
        try formal.runTla(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "verify-z3")) {
        try formal.runZ3(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "verify-lean")) {
        try formal.runLean(&shell, args[2..]);
    } else if (std.mem.eql(u8, args[1], "test-valgrind")) {
        try formal.runValgrind(&shell, args[2..]);
    } else {
        printReport("unknown automation command: {s}\n", .{args[1]});
        printUsage();
        return error.InvalidArgument;
    }
    try shell.finish();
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
    printReport(
        \\usage: varuna-automation <command> [options]
        \\
        \\commands:
        \\  swarm          run one local tracker/seeder/downloader transfer
        \\  verify         run the checks for a change (--full for all of them)
        \\  scenarios      run harder transfers: churn, halves, chain, poison (default all)
        \\  qbittorrent    run transfers with a real qBittorrent (default every cell)
        \\  backend-swarm  run the local swarm transfer across IO backends
        \\  real-torrents  run a real-public-torrent Varuna performance sample
        \\  real-torrent-parity compare Varuna and qBittorrent public-torrent samples
        \\  tracker        run opentracker with an optional whitelist
        \\  setup-worktree prepare a git worktree for Varuna development
        \\  syscalls       trace daemons in a transfer and check them against the io_uring policy
        \\  perf-history   measure a fixed transfer, and compare with earlier measurements
        \\  large-install  add many torrents, and measure how long the event loop pauses
        \\  validate-strace validate strace -c output against daemon IO policy
        \\  large-transfer run daemon transfer stress cases
        \\  daemon-swarm   run tools-seeder to daemon-downloader smoke test
        \\  daemon-seed    verify daemon can serve after completing a download
        \\  web-seed       run the BEP 19 web seed integration scenarios
        \\  ctl            run varuna-ctl against a real daemon
        \\  restart        end daemons in the middle of a download and start them again
        \\  selective-download run selective file priority integration scenario
        \\  e2e-downloads  run public-torrent daemon e2e checks
        \\  docker-conformance run Docker qBittorrent cross-client tests
        \\  api-compat     compare the WebAPI with qBittorrent's
        \\  magnets        download from a magnet link, also from and to qBittorrent
        \\  mutants        seed known bugs and report the ones the tests miss
        \\  run-tests      run compiled Zig test binaries in parallel with optional runtime filters
        \\  verify-tla     model-check TLA+ lifetime specs under formal/tla/ with TLC
        \\  verify-z3      run Z3 SMT allocator and protocol proofs under formal/z3/
        \\  verify-lean    verify Lean 4 inductive lifetime and protocol proofs under formal/lean/
        \\  test-valgrind  run Valgrind memcheck over C FFI unit and SQLite integration tests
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
        .backend = shell.envString("IO_BACKEND", harness.default_backend),
        .runtime_backend = shell.envString("RUNTIME_IO_BACKEND", shell.envString("IO_BACKEND", harness.default_backend)),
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
            printReport("unknown swarm option: {s}\n", .{args[i]});
            return error.InvalidArgument;
        }
    }

    try validateTransport(config.transport);
    return config;
}

fn runBackendSwarmMatrix(shell: *Shell, args: []const []const u8) !void {
    var mode = shell.envString("SWARM_MATRIX_MODE", "test");
    var backends_raw = shell.envString("BACKENDS", harness.matrix_backends);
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
            printReport("unknown backend-swarm option: {s}\n", .{args[i]});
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
    printReport("{s}", .{summary});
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

    try writeDaemonConfig(shell, seed_daemon_dir, .{
        .ports = seed_ports,
        .data_dir = seed_root,
        .backend = config.runtime_backend,
        .transport = config.transport,
    });
    try writeDaemonConfig(shell, download_daemon_dir, .{
        .ports = download_ports,
        .data_dir = download_root,
        .backend = config.runtime_backend,
        .transport = config.transport,
    });

    var seed_daemons = std.ArrayList(Shell.ManagedProcess).empty;
    defer {
        for (seed_daemons.items) |*daemon| daemon.stop();
        seed_daemons.deinit(shell.allocator);
    }
    const encoded_seed_root = try urlEncode(shell, seed_root);
    for (0..@max(1, config.seeders)) |i| {
        var api_port = seed_ports.api;
        var dir = seed_daemon_dir;
        var label: []const u8 = "seed";
        if (i > 0) {
            label = try shell.fmt("seed-{d}", .{i + 1});
            dir = try shell.path(&.{ work_dir, try shell.fmt("{s}-daemon", .{label}) });
            try shell.makePath(dir);
            const more = DaemonPorts{ .peer = try shell.portOrFree(null), .api = try shell.portOrFree(null) };
            try writeDaemonConfig(shell, dir, .{
                .ports = more,
                .data_dir = seed_root,
                .backend = config.runtime_backend,
                .transport = config.transport,
            });
            api_port = more.api;
        }
        try seed_daemons.append(shell.allocator, try startDaemon(shell, dir, label, try syscallTrace(shell, config.strace_dir, label)));
        try shell.waitForService(&seed_daemons.items[i], api_port, 20_000);
        const sid = try apiLogin(shell, api_port);
        try apiPostTorrent(shell, api_port, sid, torrent_path, encoded_seed_root);
        try apiPostForm(shell, api_port, sid, "/api/v2/torrents/recheck", try shell.fmt("hashes={s}", .{info_hash}));
        try waitForFirstTorrentComplete(shell, api_port, sid, 30);
    }

    var download_daemon = try startDaemon(shell, download_daemon_dir, "download", try syscallTrace(shell, config.strace_dir, "download"));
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
        printReport("download timed out after {d}s at progress {d:.4}; work_dir={s}\n", .{
            config.timeout_seconds,
            progress,
            work_dir,
        });
        Shell.printTail(try shell.path(&.{ seed_daemon_dir, "seed.stderr.log" }), 20);
        Shell.printTail(try shell.path(&.{ download_daemon_dir, "download.stderr.log" }), 20);
        return error.Timeout;
    }

    const transfer_seconds = Shell.nowSeconds() - transfer_start;
    printReport("{d} seeder(s): {d:.1} MiB/s\n", .{ config.seeders, @as(f64, @floatFromInt(payload_size)) / (1024 * 1024) / transfer_seconds });
    try expectReceivedOnce(shell, download_ports.api, download_sid, "swarm", config.seeders);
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

/// The torrent is complete. Nothing was downloaded twice; only with several
/// sources, the endgame may waste a little.
fn expectReceivedOnce(shell: *Shell, port: u16, sid: []const u8, label: []const u8, sources: usize) !void {
    const deadline_ms = harness.wallMilliTimestamp() + 5 * std.time.ms_per_s;
    var poll_ms: u64 = 25;
    var downloaded: u64 = 0;
    var wasted: u64 = 0;
    var total_size: u64 = 0;
    while (true) {
        const snapshots = try apiTorrentSnapshots(shell, port, sid);
        defer freeSnapshots(shell.allocator, snapshots);
        if (snapshots.len != 1) return error.UnexpectedJson;
        const got = snapshots[0];
        downloaded = got.downloaded;
        wasted = got.wasted;
        total_size = got.total_size;
        const settled = std.mem.eql(u8, got.state, "stalledUP") or
            std.mem.eql(u8, got.state, "uploading") or
            std.mem.eql(u8, got.state, "forcedUP") or
            std.mem.eql(u8, got.state, "stoppedUP");
        if (settled and downloaded >= total_size) break;
        const now_ms = harness.wallMilliTimestamp();
        if (now_ms >= deadline_ms) break;
        const left_ms: u64 = @intCast(deadline_ms - now_ms);
        thread.sleep(@min(poll_ms, left_ms) * std.time.ns_per_ms);
        poll_ms = @min(poll_ms * 2, 100);
    }
    printReport("{s}: downloaded {d} + wasted {d} of {d} bytes\n", .{ label, downloaded, wasted, total_size });
    const allowed = if (sources > 1) total_size / 10 else 0;
    if (downloaded != total_size or wasted > allowed) return error.WrongByteCount;
}

fn parseRealConfig(shell: *Shell, args: []const []const u8) !ParsedRealConfig {
    var config = RealConfig{
        .transport = shell.envString("TRANSPORT_MODE", "tcp_and_utp"),
        .backend = shell.envString("IO_BACKEND", harness.default_backend),
        .runtime_backend = shell.envString("RUNTIME_IO_BACKEND", shell.envString("IO_BACKEND", harness.default_backend)),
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
            printReport("unknown real-torrents option: {s}\n", .{args[i]});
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

    try writeDaemonConfig(shell, daemon_dir, .{
        .ports = .{ .peer = peer_port, .api = api_port },
        .data_dir = data_dir,
        .backend = config.runtime_backend,
        .transport = config.transport,
        .public = true,
    });

    var daemon = try startDaemon(shell, daemon_dir, "real-torrents", &.{});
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
            printReport(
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

    printReport("real torrent run output: {s}\n", .{out_dir});
    const summary = try fs.cwd().readFileAlloc(shell.allocator, summary_path, 1024 * 1024);
    defer shell.allocator.free(summary);
    printReport("{s}", .{summary});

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
        .backend = shell.envString("IO_BACKEND", harness.default_backend),
        .runtime_backend = shell.envString("RUNTIME_IO_BACKEND", shell.envString("IO_BACKEND", harness.default_backend)),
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
            printReport("unknown real-torrent-parity option: {s}\n", .{args[i]});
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
        printReport("unknown parity client: {s}\n", .{raw});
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

    printReport("real torrent parity output: {s}\n", .{base_out_dir});
    const summary = try fs.cwd().readFileAlloc(shell.allocator, aggregate_path, 1024 * 1024);
    defer shell.allocator.free(summary);
    printReport("{s}", .{summary});
}

fn runQbittorrentRealTorrents(shell: *Shell, config: RealConfig) !RealRunSummary {
    const qbt_bin = (try findExecutable(shell, "qbittorrent-nox")) orelse {
        printReport("qbittorrent-nox not found; use nix develop .#performance-tools or install qBittorrent-nox\n", .{});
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
            printReport(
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

    printReport("qBittorrent real torrent run output: {s}\n", .{out_dir});
    const summary = try fs.cwd().readFileAlloc(shell.allocator, summary_path, 1024 * 1024);
    defer shell.allocator.free(summary);
    printReport("{s}", .{summary});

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

fn buildForBackend(shell: *Shell, zig_exe: []const u8, backend: []const u8, extra_args: []const []const u8) !void {
    if (std.mem.eql(u8, backend, harness.default_backend)) {
        var argv = std.ArrayList([]const u8).empty;
        defer argv.deinit(shell.allocator);
        try argv.appendSlice(shell.allocator, &.{ zig_exe, "build" });
        try argv.appendSlice(shell.allocator, extra_args);
        try shell.exec(argv.items, .{ .cwd = shell.root });
        return;
    }

    try buildForBackend(shell, zig_exe, harness.default_backend, extra_args);
    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(shell.allocator);
    try argv.appendSlice(shell.allocator, &.{ zig_exe, "build", try shell.fmt("-Dio={s}", .{backend}) });
    try argv.appendSlice(shell.allocator, extra_args);
    try shell.exec(argv.items, .{ .cwd = shell.root });
}

fn createPayload(path: []const u8, payload_bytes: u64) !u64 {
    if (payload_bytes > 0) {
        try createPatternFile(path, payload_bytes);
        return payload_bytes;
    }
    const data = "hello from varuna swarm automation\n";
    var file = try fs.cwd().createFile(path, .{ .truncate = true });
    defer file.close();
    try file.writeAll(data);
    return data.len;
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
            printReport("unexpected tracker argument: {s}\n", .{args[i]});
            return error.InvalidArgument;
        }
    }

    const runtime_dir = try shell.path(&.{ shell.root, ".tools/opentracker/runtime" });
    try shell.makePath(runtime_dir);
    const config_path = try writeTrackerConfig(shell, runtime_dir, host, port, hashes.items);
    const argv = try opentrackerArgv(shell, config_path);
    printReport("HTTP tracker: http://{s}:{d}/announce\n", .{ host, port });
    if (hashes.items.len > 0) {
        printReport("whitelist hashes: {d}\n", .{hashes.items.len});
    } else {
        printReport("warning: no whitelist hashes configured; this opentracker build may reject announces\n", .{});
    }
    try shell.exec(argv, .{ .cwd = runtime_dir });
}

fn runSetupWorktree(shell: *Shell, args: []const []const u8) !void {
    if (args.len != 1) {
        printReport("usage: varuna-automation setup-worktree <worktree-path>\n", .{});
        return error.InvalidArgument;
    }

    const worktree_abs = try fs.cwd().realpathAlloc(shell.arena.allocator(), args[0]);
    if (std.mem.eql(u8, worktree_abs, shell.root)) return error.RefusingMainCheckout;

    for ([_][]const u8{ "vendor/boringssl", "vendor/c-ares" }) |submod| {
        const main_submod = try shell.path(&.{ shell.root, submod });
        const main_modules_dir = try shell.path(&.{ shell.root, ".git", "modules", submod });
        const main_shallow = try shell.path(&.{ main_modules_dir, "shallow" });
        // Borrow objects locally from the primary checkout when it has a
        // non-shallow submodule clone (git refuses --reference on shallow repos).
        if (pathExists(main_submod) and pathExists(main_modules_dir) and !pathExists(main_shallow)) {
            try shell.exec(&.{ "git", "submodule", "update", "--init", "--depth", "1", "--reference", main_submod, submod }, .{ .cwd = worktree_abs });
        } else {
            try shell.exec(&.{ "git", "submodule", "update", "--init", "--depth", "1", submod }, .{ .cwd = worktree_abs });
        }
    }

    const ref_path = try shell.path(&.{ worktree_abs, "reference-codebases" });
    if (pathExists(ref_path) and !isSymlink(ref_path)) shell.removeTree(ref_path);
    if (!isSymlink(ref_path)) try fs.cwd().symLink(try shell.path(&.{ shell.root, "reference-codebases" }), ref_path, .{});

    // Keep `.zig-cache` per-worktree (never symlinked to main): parallel
    // worktrees otherwise contend on Zig cache locks and collide on `.zig-cache/tmp`.
    const cache_path = try shell.path(&.{ worktree_abs, ".zig-cache" });
    if (isSymlink(cache_path)) {
        try fs.cwd().deleteFile(cache_path);
    }
    try shell.makePath(cache_path);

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

    printReport("worktree ready: {s}\n", .{worktree_abs});
}

/// Traces a daemon of the swarm when `VARUNA_STRACE_DIR` is set.
fn syscallTrace(shell: *Shell, dir: ?[]const u8, label: []const u8) ![]const []const u8 {
    const path = dir orelse return &.{};
    try shell.makePath(path);
    return try syscall_policy.straceArgv(shell, path, label);
}

fn runValidateStrace(shell: *Shell, args: []const []const u8) !void {
    if (args.len != 1) {
        printReport("Usage: varuna-automation validate-strace <strace-summary-file | directory of VARUNA_STRACE_DIR>\n", .{});
        return error.InvalidArgument;
    }
    if (fs.cwd().openDir(args[0], .{})) |opened| {
        var dir = opened;
        dir.close();
        return try syscall_policy.check(shell, args[0]);
    } else |_| {}
    const bytes = try fs.cwd().readFileAlloc(std.heap.page_allocator, args[0], 16 * 1024 * 1024);
    defer std.heap.page_allocator.free(bytes);

    // A raw trace has the syscall in another column, so it would always pass.
    if (std.mem.indexOf(u8, bytes, "% time") == null) {
        printReport("{s} is not an `strace -c` summary\n", .{args[0]});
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
                printReport("  - {s} ({s} calls)\n", .{ syscall, calls });
            }
        }
    }

    printReport("=== io_uring Policy Validation ===\n\nStrace file: {s}\nSyscalls found: {d}\n\n", .{ args[0], syscall_count });
    if (violations == 0) {
        printReport("PASS: No forbidden direct I/O syscalls detected.\n", .{});
    } else {
        printReport("FAIL: Found {d} forbidden syscall(s) that should use io_uring.\n", .{violations});
        return error.IoPolicyViolation;
    }
}

fn runLargeTransfer(shell: *Shell, args: []const []const u8) !void {
    const skip_build = argsContain(args, "--skip-build") or std.mem.eql(u8, shell.envString("SKIP_BUILD", "0"), "1");
    if (!skip_build) {
        const extra = try splitWords(shell.allocator, shell.envString("ZIG_BUILD_EXTRA_ARGS", ""));
        defer shell.allocator.free(extra);
        try buildForBackend(shell, shell.envString("ZIG_EXE", "zig"), harness.default_backend, extra);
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
        printReport("--- large-transfer {s} ---\n", .{case.label});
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
    printReport("large-transfer passed: {d}/{d}\n", .{ pass, tests.len });
}

fn runDaemonSwarm(shell: *Shell, args: []const []const u8) !void {
    var config = try parseSwarmConfig(shell, args);
    defer shell.allocator.free(config.build_extra_args);
    config.payload_bytes = if (config.payload_bytes == 0) 100 * 1024 else config.payload_bytes;
    config.timeout_seconds = if (config.timeout_seconds == 60) 30 else config.timeout_seconds;
    _ = try runSwarm(shell, config);
    printReport("daemon swarm demo succeeded\n", .{});
}

fn runDaemonSeed(shell: *Shell, args: []const []const u8) !void {
    const skip_build = argsContain(args, "--skip-build") or std.mem.eql(u8, shell.envString("SKIP_BUILD", "0"), "1");
    if (!skip_build) {
        const extra = try splitWords(shell.allocator, shell.envString("ZIG_BUILD_EXTRA_ARGS", ""));
        defer shell.allocator.free(extra);
        try buildForBackend(shell, shell.envString("ZIG_EXE", "zig"), harness.default_backend, extra);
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
    const tracker_host = if (builtin.os.tag == .macos) "localhost" else "127.0.0.1";
    const tracker_url = try shell.fmt("http://{s}:{d}/announce", .{ tracker_host, tracker_port });
    try createTorrent(shell, payload, torrent, tracker_url, null, null);
    const info_hash = try torrentInfoHash(shell, torrent);

    const tracker_dir = try shell.path(&.{ work_dir, "tracker" });
    try shell.makePath(tracker_dir);
    var tracker = try startTracker(shell, tracker_dir, tracker_port, info_hash);
    defer tracker.stop();

    try writeDaemonConfig(shell, seed_daemon_dir, .{
        .ports = .{ .peer = seed_port, .api = seed_api_port },
        .data_dir = seed_root,
    });
    var seed_daemon = try startDaemon(shell, seed_daemon_dir, "seed", &.{});
    defer seed_daemon.stop();
    try shell.waitForService(&seed_daemon, seed_api_port, 20_000);
    const seed_sid = try apiLogin(shell, seed_api_port);
    try apiPostTorrent(shell, seed_api_port, seed_sid, torrent, try urlEncode(shell, seed_root));
    try apiPostForm(shell, seed_api_port, seed_sid, "/api/v2/torrents/recheck", try shell.fmt("hashes={s}", .{info_hash}));
    try waitForFirstTorrentComplete(shell, seed_api_port, seed_sid, 30);

    try writeDaemonConfig(shell, daemon_dir, .{
        .ports = .{ .peer = daemon_peer_port, .api = api_port },
        .data_dir = daemon_download,
    });
    var daemon = try startDaemon(shell, daemon_dir, "daemon", &.{});
    defer daemon.stop();
    try shell.waitForService(&daemon, api_port, 20_000);
    const sid = try apiLogin(shell, api_port);
    try apiPostTorrent(shell, api_port, sid, torrent, try urlEncode(shell, daemon_download));
    try waitForFirstTorrentComplete(shell, api_port, sid, 30);
    try shell.exec(&.{ "cmp", payload, try shell.path(&.{ daemon_download, "payload.bin" }) }, .{});

    seed_daemon.stop();
    try writeDaemonConfig(shell, dl2_daemon_dir, .{
        .ports = .{ .peer = dl2_port, .api = dl2_api_port },
        .data_dir = dl2_root,
    });
    var dl2 = try startDaemon(shell, dl2_daemon_dir, "dl2", &.{});
    defer dl2.stop();
    try shell.waitForService(&dl2, dl2_api_port, 20_000);
    const dl2_sid = try apiLogin(shell, dl2_api_port);
    try apiPostTorrent(shell, dl2_api_port, dl2_sid, torrent, try urlEncode(shell, dl2_root));
    try waitForFirstTorrentComplete(shell, dl2_api_port, dl2_sid, 30);
    try shell.exec(&.{ "cmp", payload, try shell.path(&.{ dl2_root, "payload.bin" }) }, .{});
    printReport("daemon seeding test PASSED\n", .{});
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
            printReport("SKIPPED magnet link, {s}: qbittorrent-nox was not found. Run it in `nix develop .#performance-tools`.\n", .{name});
            continue;
        }
        const work_dir = try shell.createTempDir("varuna-magnet");
        errdefer printReport("magnet link, {s}: FAILED, see {s}\n", .{ name, work_dir });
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
            if (harness.jsonFloat(now.object.get("progress")) >= 1) {
                // qBittorrent keeps the name of the link.
                if (!std.mem.eql(u8, now.object.get("name").?.string, "from the link")) return error.WrongName;
                if (harness.jsonU64(now.object.get("size")) != 20 * 1024 * 1024 + 123 + 4567) return error.WrongSize;
                break;
            }
            if (wallTimestamp() > deadline) {
                printReport("last state of the client: {s}\n", .{now.object.get("state").?.string});
                return error.Timeout;
            }
        }
        const files = try apiGet(shell, client.api_port, sid, try shell.fmt("/api/v2/torrents/files?hash={s}", .{info_hash}));
        if (files.array.items.len != 2) return error.WrongFiles;
        try shell.exec(&.{ "diff", "-r", content, try shell.path(&.{ client_dir, "content" }) }, .{});
        printReport("magnet link, {s}: succeeded after {d} s, the files are equal\n", .{ name, wallTimestamp() - start });
        client.process.stop();
        seeder.?.process.stop();
        tracker.stop();
        shell.removeTree(work_dir);
        ran += 1;
    }
    printReport("magnet links: {d} of {d} cases ran and succeeded\n", .{ ran, cases.len });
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
            printReport("expected state {s}, got {s}\n", .{ state, got });
            return error.Timeout;
        }
        thread.sleep(200 * std.time.ns_per_ms);
    }
}

/// The reply lives until the program ends.
fn apiGet(shell: *Shell, port: u16, sid: []const u8, path: []const u8) !std.json.Value {
    const url = try shell.fmt("http://127.0.0.1:{d}{s}", .{ port, path });
    const result = try shell.execCapture(&.{ "curl", "-s", "-b", try harness.cookieHeader(shell, sid), url }, .{});
    defer result.deinit(shell.allocator);
    return std.json.parseFromSliceLeaky(std.json.Value, shell.arena.allocator(), result.stdout, .{ .allocate = .alloc_always });
}

fn runWebSeed(shell: *Shell, args: []const []const u8) !void {
    const skip_build = argsContain(args, "--skip-build") or std.mem.eql(u8, shell.envString("SKIP_BUILD", "0"), "1");
    if (!skip_build) {
        const extra = try splitWords(shell.allocator, shell.envString("ZIG_BUILD_EXTRA_ARGS", ""));
        defer shell.allocator.free(extra);
        try buildForBackend(shell, shell.envString("ZIG_EXE", "zig"), harness.default_backend, extra);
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
    var daemon = try startDaemon(shell, daemon_dir, "web-seed", &.{});
    defer daemon.stop();
    try shell.waitForService(&daemon, api_port, 20_000);
    const sid = try apiLogin(shell, api_port);

    // `at_root`: the URL is only the directory that holds the payload.
    const scenarios = [_]struct { name: []const u8, bytes: u64, max_request: u64, at_root: bool = false, multi_file: bool = false, small_files: u32 = 0, prefix: []const u8 = "" }{
        .{ .name = "one file.bin", .bytes = 300_000, .max_request = 1024 * 1024, .at_root = true },
        .{ .name = "many files", .bytes = 300_000, .max_request = 1024 * 1024, .at_root = true, .multi_file = true },
        // Over 100 files in each piece.
        .{ .name = "small files", .bytes = 2048, .max_request = 16 * 1024 * 1024, .at_root = true, .multi_file = true, .small_files = 300 },
        .{ .name = "scenario1.bin", .bytes = 1 * 1024 * 1024, .max_request = 8 * 1024 * 1024 },
        .{ .name = "scenario2.bin", .bytes = 4 * 1024 * 1024, .max_request = 1 * 1024 * 1024 },
        .{ .name = "scenario3.bin", .bytes = 8 * 1024 * 1024, .max_request = 512 * 1024 },
        .{ .name = "moved.bin", .bytes = 4 * 1024 * 1024, .max_request = 1024 * 1024, .prefix = "moved/" },
        .{ .name = "moved files", .bytes = 2048, .max_request = 1024 * 1024, .at_root = true, .multi_file = true, .small_files = 100, .prefix = "moved/" },
        .{ .name = "whole files", .bytes = 2048, .max_request = 16 * 1024 * 1024, .at_root = true, .multi_file = true, .small_files = 100, .prefix = "whole/" },
    };
    const tracker_url = try shell.fmt("http://127.0.0.1:{d}/announce", .{tracker_port});

    for (scenarios) |scenario| {
        try clearDir(download_root);
        const payload = try shell.path(&.{ seed_files, scenario.name });
        if (scenario.multi_file) {
            try shell.makePath(try shell.path(&.{ payload, "sub dir" }));
            try createPatternFile(try shell.path(&.{ payload, "a b.bin" }), scenario.bytes);
            try createPatternFile(try shell.path(&.{ payload, "sub dir", "c&d.bin" }), scenario.bytes + 7);
            for (0..scenario.small_files) |i| try createPatternFile(try shell.path(&.{ payload, "sub dir", try shell.fmt("{d}", .{i}) }), 1 + i * 7);
        } else try createPatternFile(payload, scenario.bytes);
        const torrent = try shell.path(&.{ work_dir, try shell.fmt("{s}.torrent", .{fs.path.stem(scenario.name)}) });
        const web_seed_url = try shell.fmt("http://127.0.0.1:{d}/{s}{s}", .{ web_seed_port, scenario.prefix, if (scenario.at_root) "" else scenario.name });
        try createTorrent(shell, payload, torrent, tracker_url, web_seed_url, 262144);
        const info_hash = try torrentInfoHash(shell, torrent);
        const tracker_dir = try shell.path(&.{ work_dir, try shell.fmt("tracker-{s}", .{fs.path.stem(scenario.name)}) });
        try shell.makePath(tracker_dir);
        var tracker = try startTracker(shell, tracker_dir, tracker_port, info_hash);
        defer tracker.stop();

        try apiPostForm(shell, api_port, sid, "/api/v2/app/setPreferences", try shell.fmt("json={{\"web_seed_max_request_bytes\":{d}}}", .{scenario.max_request}));
        const reset_reply = try shell.execCapture(&.{ "curl", "-fsS", try shell.fmt("http://127.0.0.1:{d}/_reset", .{web_seed_port}) }, .{});
        defer reset_reply.deinit(shell.allocator);
        if (std.mem.indexOf(u8, reset_reply.stdout, "\"reset\"") == null) {
            printReport("unexpected web-seed /_reset response: {s}\n", .{reset_reply.stdout});
            return error.UnexpectedJson;
        }
        try apiPostTorrent(shell, api_port, sid, torrent, try urlEncode(shell, download_root));
        try waitForFirstTorrentComplete(shell, api_port, sid, 120);
        try expectReceivedOnce(shell, api_port, sid, scenario.name, 1);
        try shell.exec(&.{ "diff", "-r", payload, try shell.path(&.{ download_root, scenario.name }) }, .{});
        tracker.stop();
        try deleteAllTorrents(shell, api_port, sid);
    }
    printReport("web seed scenarios PASSED\n", .{});
}

/// Values with `&`, `+` and `%` must reach the daemon whole, and a refused
/// request must give a non-zero exit code.
fn runCtl(shell: *Shell) !void {
    const work_dir = try shell.createTempDir("varuna-ctl");
    for ([_][2][]const u8{
        .{ "varuna", "varuna 0.1.0\n" },
        .{ "varuna-ctl", "varuna-ctl 0.1.0\n" },
        .{ "varuna-tools", "varuna-tools 0.1.0\n" },
    }) |entry| {
        try expectCliVersion(shell, try shell.path(&.{ shell.root, "zig-out/bin", entry[0] }), work_dir, entry[1]);
    }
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
    var daemon = try startDaemon(shell, work_dir, "ctl", &.{});
    defer daemon.stop();
    try shell.waitForService(&daemon, api_port, 20_000);

    const hash = "0102030405060708091011121314151617181920";
    const save_path = try shell.path(&.{ work_dir, "a&b+c" });
    const magnet = "magnet:?xt=urn:btih:" ++ hash ++ "&dn=AT%26T&tr=http%3A%2F%2F127.0.0.1%3A1%2Fa";
    try ctlExpect(shell, work_dir, &.{ "add", "--magnet", magnet, "--save-path", save_path }, "\"success_count\":1");
    try ctlExpect(shell, work_dir, &.{ "status", hash }, "\"name\":\"AT&T\"");
    try ctlExpect(shell, work_dir, &.{ "status", hash }, save_path);
    try ctlExpect(shell, work_dir, &.{"metrics"}, "varuna_torrents 1\n");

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

    // HTTPS through a path-prefixed reverse proxy, and fail-closed rejection
    // of untrusted, mismatched or unloadable certificates.
    const proxy_port = try shell.portOrFree(null);
    const https_dir = try shell.path(&.{ work_dir, "https" });
    try shell.makePath(https_dir);
    const request_log = try shell.path(&.{ https_dir, "requests.log" });
    try shell.writeFile(request_log, "");
    var proxy = try shell.spawnLogged(&.{
        "python3",
        try shell.absPath("scripts/tui_https_proxy.py"),
        "--port",
        try shell.fmt("{d}", .{proxy_port}),
        "--bind",
        "127.0.0.1",
        "--bind",
        "127.0.0.2",
        "--backend",
        try shell.fmt("127.0.0.1:{d}", .{api_port}),
        "--prefix",
        "/varuna",
        "--cert",
        try shell.absPath("testdata/tls/test-leaf.pem"),
        "--key",
        try shell.absPath("testdata/tls/test-leaf-key.pem"),
        "--request-log",
        request_log,
    }, .{
        .stdout_log = try shell.path(&.{ https_dir, "proxy.out" }),
        .stderr_log = try shell.path(&.{ https_dir, "proxy.err" }),
    });
    defer proxy.stop();
    try shell.waitForService(&proxy, proxy_port, 10_000);
    const ca = try shell.absPath("testdata/tls/test-ca.pem");
    const target_url = try shell.fmt("https://127.0.0.1:{d}/varuna", .{proxy_port});

    try ctlExpect(shell, work_dir, &.{ "--url", target_url, "--ca-file", ca, "list" }, "\"name\":\"AT&T\"");
    try ctlExpect(shell, work_dir, &.{ "--url", target_url, "--ca-file", ca, "stats" }, "\"connection_status\"");
    try ctlExpect(shell, work_dir, &.{ "--url", target_url, "--ca-file", ca, "version" }, "2.16.2");
    try ctlExpect(shell, work_dir, &.{ "--url", target_url, "--ca-file", ca, "metrics" }, "varuna_torrents 1\n");

    // Nothing below may reach the proxy with an HTTP request.
    try shell.writeFile(request_log, "");
    try ctlExpectFailure(shell, work_dir, &.{ "--url", target_url, "list" }, "TLS certificate could not be verified");
    try ctlExpectFailure(shell, work_dir, &.{
        "--url", try shell.fmt("https://127.0.0.2:{d}/varuna", .{proxy_port}), "--ca-file", ca, "list",
    }, "TLS certificate could not be verified");
    try ctlExpectFailure(shell, work_dir, &.{
        "--url", target_url, "--ca-file", try shell.absPath("testdata/tls/missing-ca.pem"), "list",
    }, "CA certificate file could not be loaded");
    proxy.stop();
    const request_bytes = try fs.cwd().readFileAlloc(shell.allocator, request_log, 1 << 20);
    defer shell.allocator.free(request_bytes);
    if (request_bytes.len != 0) {
        printReport("refused HTTPS clients reached the proxy:\n{s}\n", .{request_bytes});
        return error.RequestAfterRefusedTls;
    }

    try ctlExpect(shell, work_dir, &.{ "shutdown", "--timeout", "0" }, "Shutdown initiated");
    daemon.asked_to_end = true;
    printReport("varuna-ctl scenarios PASSED\n", .{});
}

const CtlRun = struct {
    stdout: []u8,
    stderr: []u8,
    code: u8,

    fn deinit(self: CtlRun, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

fn ctlRun(shell: *Shell, config_dir: []const u8, args: []const []const u8) !CtlRun {
    const exe = try shell.path(&.{ shell.root, "zig-out/bin/varuna-ctl" });
    const argv = try std.mem.concat(shell.allocator, []const u8, &.{ &.{exe}, args });
    defer shell.allocator.free(argv);
    const result = try std.process.run(shell.allocator, shell.io, .{
        .argv = argv,
        .cwd = .{ .path = config_dir },
        .environ_map = &shell.env,
        .stdout_limit = .limited(16 * 1024 * 1024),
        .stderr_limit = .limited(16 * 1024 * 1024),
    });
    const code: u8 = switch (result.term) {
        .exited => |code| code,
        .signal, .stopped, .unknown => 255,
    };
    return .{ .stdout = result.stdout, .stderr = result.stderr, .code = code };
}

fn ctlExpectFailure(shell: *Shell, config_dir: []const u8, args: []const []const u8, needle: []const u8) !void {
    const result = try ctlRun(shell, config_dir, args);
    defer result.deinit(shell.allocator);
    if (result.code == 0) {
        printReport("expected varuna-ctl to fail, but it succeeded:\n{s}\n", .{result.stdout});
        return error.CtlHidAnError;
    }
    if (std.mem.indexOf(u8, result.stderr, needle) != null) return;
    printReport("expected {s} in varuna-ctl stderr, got:\n{s}\n", .{ needle, result.stderr });
    return error.UnexpectedCtlDiagnostic;
}

fn expectCliVersion(shell: *Shell, exe: []const u8, cwd: []const u8, expected: []const u8) !void {
    for ([_][]const u8{ "--version", "-V" }) |flag| {
        const result = try shell.execCapture(&.{ exe, flag }, .{ .cwd = cwd });
        defer result.deinit(shell.allocator);
        if (!std.mem.eql(u8, result.stdout, expected)) {
            printReport("expected {s}, got: {s}\n", .{ expected, result.stdout });
            return error.UnexpectedVersionOutput;
        }
    }
}

fn ctlExpect(shell: *Shell, config_dir: []const u8, args: []const []const u8, needle: []const u8) !void {
    const exe = try shell.path(&.{ shell.root, "zig-out/bin/varuna-ctl" });
    const argv = try std.mem.concat(shell.allocator, []const u8, &.{ &.{exe}, args });
    defer shell.allocator.free(argv);
    const result = try shell.execCapture(argv, .{ .cwd = config_dir });
    defer result.deinit(shell.allocator);
    if (std.mem.indexOf(u8, result.stdout, needle) != null) return;
    printReport("expected {s} in: {s}\n", .{ needle, result.stdout });
    return error.UnexpectedCtlOutput;
}

fn runSelectiveDownload(shell: *Shell, args: []const []const u8) !void {
    const skip_build = argsContain(args, "--skip-build") or std.mem.eql(u8, shell.envString("SKIP_BUILD", "0"), "1");
    if (!skip_build) {
        const extra = try splitWords(shell.allocator, shell.envString("ZIG_BUILD_EXTRA_ARGS", ""));
        defer shell.allocator.free(extra);
        try buildForBackend(shell, shell.envString("ZIG_EXE", "zig"), harness.default_backend, extra);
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

    try writeDaemonConfig(shell, seed_daemon_dir, .{
        .ports = .{ .peer = seed_port, .api = seed_api_port },
        .data_dir = try shell.path(&.{ work_dir, "seed-root" }),
    });
    var seed_daemon = try startDaemon(shell, seed_daemon_dir, "seed", &.{});
    defer seed_daemon.stop();
    try shell.waitForService(&seed_daemon, seed_api_port, 20_000);
    const seed_sid = try apiLogin(shell, seed_api_port);
    try apiPostTorrent(shell, seed_api_port, seed_sid, torrent, try urlEncode(shell, try shell.path(&.{ work_dir, "seed-root" })));
    try apiPostForm(shell, seed_api_port, seed_sid, "/api/v2/torrents/recheck", try shell.fmt("hashes={s}", .{info_hash}));
    try waitForFirstTorrentComplete(shell, seed_api_port, seed_sid, 30);

    try writeDaemonConfig(shell, daemon_dir, .{
        .ports = .{ .peer = peer_port, .api = api_port },
        .data_dir = download_root,
    });
    var daemon = try startDaemon(shell, daemon_dir, "selective", &.{});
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
    printReport("selective file download test PASSED\n", .{});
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
            printReport("unknown docker-conformance option: {s}\n", .{args[i]});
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
        printReport("[conformance] building varuna\n", .{});
        try shell.exec(&.{ config.zig_exe, "build" }, .{});
    }

    printReport("[conformance] starting Docker Compose services\n", .{});
    try shell.exec(&.{ "docker", "compose", "-f", compose_file, "build" }, .{});
    try shell.exec(&.{ "docker", "compose", "-f", compose_file, "up", "-d" }, .{});
    defer dockerComposeDown(shell, compose_file);

    try waitForComposeHealth(shell, compose_file, config.poll_interval_seconds);

    const torrent_file = try shell.fmt("/tmp/conformance-{d}.torrent", .{wallNanoTimestamp()});
    defer fs.cwd().deleteFile(torrent_file) catch {};
    try shell.exec(&.{ "docker", "compose", "-f", compose_file, "cp", "setup:/shared/torrents/testfile.torrent", torrent_file }, .{});
    printReport("[conformance] extracted torrent file to {s}\n", .{torrent_file});

    printReport("[conformance] === Test A: qBittorrent -> varuna ===\n", .{});
    const qbt_seed_sid = qbtLogin(shell, compose_file, "127.0.0.1", 8080, "qbittorrent-seed") catch null;
    if (qbt_seed_sid) |sid| {
        try apiPostTorrentMultipart(shell, "127.0.0.1", 8080, sid, torrent_file, "/downloads");
        printReport("[conformance] torrent added to qBittorrent seeder\n", .{});
        thread.sleep(5 * std.time.ns_per_s);

        const varuna_dl_sid = apiLoginHostRequired(shell, "127.0.0.1", 8081, "admin", "adminadmin") catch null;
        if (varuna_dl_sid) |varuna_sid| {
            try apiPostTorrentMultipart(shell, "127.0.0.1", 8081, varuna_sid, torrent_file, "/data");
            printReport("[conformance] torrent added to varuna downloader\n", .{});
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

    printReport("[conformance] === Test B: varuna -> qBittorrent ===\n", .{});
    const varuna_seed_sid = apiLoginHostRequired(shell, "127.0.0.1", 8082, "admin", "adminadmin") catch null;
    if (varuna_seed_sid) |sid| {
        try apiPostTorrentMultipart(shell, "127.0.0.1", 8082, sid, torrent_file, "/data");
        printReport("[conformance] torrent added to varuna seeder\n", .{});
        thread.sleep(5 * std.time.ns_per_s);

        const qbt_dl_sid = qbtLogin(shell, compose_file, "127.0.0.1", 8083, "qbittorrent-download") catch null;
        if (qbt_dl_sid) |qbt_sid| {
            try apiPostTorrentMultipart(shell, "127.0.0.1", 8083, qbt_sid, torrent_file, "/downloads");
            printReport("[conformance] torrent added to qBittorrent downloader\n", .{});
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

    printReport(
        \\[conformance]
        \\[conformance] ========================================
        \\[conformance]   Conformance Test Results
        \\[conformance] ========================================
        \\
    , .{});
    for (report.tests.items) |test_result| printReport("[conformance]   {s}\n", .{test_result});
    printReport(
        \\[conformance] ----------------------------------------
        \\[conformance]   Total: {d}  Pass: {d}  Fail: {d}
        \\[conformance] ========================================
        \\
    , .{ report.pass_count + report.fail_count, report.pass_count, report.fail_count });

    if (report.fail_count > 0) {
        dumpComposeLogs(shell, compose_file, "50");
        return error.CommandFailed;
    }

    printReport("[conformance] all conformance tests passed\n", .{});
}

fn dockerComposeDown(shell: *Shell, compose_file: []const u8) void {
    printReport("[conformance] cleaning up containers\n", .{});
    shell.exec(&.{ "docker", "compose", "-f", compose_file, "down", "-v", "--remove-orphans" }, .{}) catch {};
}

fn waitForComposeHealth(shell: *Shell, compose_file: []const u8, poll_interval_seconds: u64) !void {
    const services = [_][]const u8{ "qbittorrent-seed", "varuna-download", "varuna-seed", "qbittorrent-download" };
    const timeout_seconds: i64 = 120;
    const deadline = wallTimestamp() + timeout_seconds;
    printReport("[conformance] waiting for services to become healthy\n", .{});
    while (wallTimestamp() < deadline) {
        var all_healthy = true;
        for (services) |service| {
            if (!try composeServiceHealthy(shell, compose_file, service)) {
                all_healthy = false;
                break;
            }
        }
        if (all_healthy) {
            printReport("[conformance] all services healthy\n", .{});
            return;
        }
        thread.sleep(poll_interval_seconds * std.time.ns_per_s);
    }

    printReport("[conformance] services did not become healthy within {d}s\n", .{timeout_seconds});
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

fn waitForApiCompletion(shell: *Shell, label: []const u8, port: u16, sid: []const u8, timeout_seconds: u64, poll_interval_seconds: u64) !bool {
    const deadline = wallTimestamp() + @as(i64, @intCast(timeout_seconds));
    printReport("[conformance] waiting for {s} to complete (timeout: {d}s)\n", .{ label, timeout_seconds });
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
                printReport("[conformance] {s} complete (progress={d:.3})\n", .{ label, snapshots[0].progress });
                return true;
            }
        }
        thread.sleep(poll_interval_seconds * std.time.ns_per_s);
    }
    if (last_progress >= 0) {
        printReport("[conformance] {s} timed out after {d}s (progress={d:.3})\n", .{ label, timeout_seconds, last_progress });
    } else {
        printReport("[conformance] {s} timed out after {d}s (progress=unknown)\n", .{ label, timeout_seconds });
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
    if (result.stdout.len > 0) printReport("{s}\n", .{result.stdout});
    if (result.stderr.len > 0) printReport("{s}\n", .{result.stderr});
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

test {
    _ = @import("PortAllocator.zig");
    _ = Shell;
    _ = harness;
    _ = swarm_scenarios;
    _ = @import("bind_settings.zig");
    _ = @import("checks.zig");
    _ = tiny_tracker;
    _ = @import("syscall_policy.zig");
    _ = @import("perf_history.zig");
    _ = @import("large_install.zig");
    _ = @import("verify.zig");
    _ = @import("harness.zig");
    _ = api_compat;
    _ = formal;
    _ = mutants;
    _ = run_tests;
    _ = @import("test_binary.zig");
}

test "swarm ports follow the port base only when one is set" {
    const from_base = SwarmPortChoices.fromBase(20_000);
    try std.testing.expectEqual(20_000, from_base.tracker.?);
    try std.testing.expectEqual(20_004, from_base.download_api.?);
    try std.testing.expectEqual(null, SwarmPortChoices.fromBase(null).tracker);
}
