//! Checks varuna's WebAPI against qBittorrent.
//!
//! Starts both programs, drives each with the same client script, and compares
//! what the client saw. Every difference must be on `accepted` below.
//! The script uses the `qbittorrent-api` library, plus plain requests for what
//! other clients send. Nothing leaves the loopback interface: the torrents name
//! only a tracker inside the script, and DHT, PEX and LSD are off.

const std = @import("std");
const printReport = @import("logging").report;
const Shell = @import("shell.zig");

const Difference = enum {
    /// Both sides have a value of the same type, but the values differ.
    value,
    /// qBittorrent has a field that varuna leaves out.
    missing,
    any,
};

const Accepted = struct {
    /// Where the difference is: step, then field names, joined by `/`.
    /// A `*` matches any text.
    paths: []const []const u8,
    allow: Difference,
    why: []const u8,
};

const accepted = [_]Accepted{
    .{
        .paths = &.{"preferences/result/*"},
        .allow = .missing,
        .why = "varuna leaves out preferences for features that it does not have",
    },
    .{
        .paths = &.{
            "preferences/result/alt_*_limit",
            "preferences/result/current_network_interface",
            "preferences/result/listen_port",
            "preferences/result/max_active_*",
            "preferences/result/max_uploads*",
            "preferences/result/peer_tos",
            "preferences/result/socket_backlog_size",
            "preferences/result/stop_tracker_timeout",
            "preferences/result/temp_path",
        },
        .allow = .value,
        .why = "these settings have another default, or this check sets them differently",
    },
    .{
        .paths = &.{"build info/result/*"},
        .allow = .value,
        .why = "varuna does not use these libraries",
    },
    .{
        .paths = &.{ "toggle speed limits mode/*", "sync server state/result/*_rate_limit" },
        .allow = .any,
        .why = "varuna has no alternative speed limits and says so with 501",
    },
    .{
        .paths = &.{"*/connection_status"},
        .allow = .value,
        .why = "qBittorrent reports firewalled once its listener is up; varuna reports firewalled with peers or DHT nodes, and connected after a non-local inbound handshake",
    },
    .{
        .paths = &.{ "stop with the older name/result", "start with the older name/result", "old name for stopped/result/*/state" },
        .allow = .value,
        .why = "varuna also takes the names of requests from before qBittorrent 5",
    },
    .{
        .paths = &.{"*/priority"},
        .allow = .value,
        .why = "varuna gives 0 while queueing is off, and gives seeds a place in the queue",
    },
    .{
        .paths = &.{
            "*/added_on",
            "*/addition_date",
            "*/completion_on",
            "*/completion_date",
            "*/last_activity",
            "*/reannounce",
            "*/reannounce_in",
            "*/seeding_time",
            "*/time_active",
            "*/time_elapsed",
            "*/dl_speed_avg",
            "*/up_speed_avg",
            "*/free_space_on_disk",
            "*/average_time_queue",
        },
        .allow = .value,
        .why = "these depend on when the two programs ran",
    },
    .{
        .paths = &.{"*/availability"},
        .allow = .value,
        .why = "varuna gives 0, not -1, when no peer is known",
    },
    .{
        .paths = &.{"*/has_other_announce_error"},
        .allow = .value,
        .why = "qBittorrent reports failed resolved-address endpoints separately; Varuna retains announce state per tracker URL",
    },
    .{
        .paths = &.{"trackers of a seed/result/*/endpoints"},
        .allow = .missing,
        .why = "varuna records outcomes per tracker URL; it does not retain qBittorrent's DNS-endpoint rows",
    },
    .{
        .paths = &.{
            "trackers of a seed/result/*/min_announce",
            "trackers of a seed/result/*/endpoints/*/min_announce",
        },
        .allow = .any,
        .why = "the tracker executor does not keep qBittorrent's per-endpoint minimum-announce deadline",
    },
    .{
        .paths = &.{
            "trackers of a seed/result/*/next_announce",
            "trackers of a seed/result/*/endpoints/*/next_announce",
        },
        .allow = .value,
        .why = "announce timers are sampled at different moments in the two daemons",
    },
    .{
        .paths = &.{
            "trackers of a seed/result/*/endpoints/*/bt_version",
            "trackers of a seed/result/*/endpoints/*/updating",
        },
        .allow = .missing,
        .why = "per-address endpoint status is not retained; Varuna reports one outcome per tracker URL",
    },
    .{
        .paths = &.{ "idle seed/result/eta", "properties of a seed/result/eta", "sync torrent/result/eta" },
        .allow = .value,
        .why = "varuna does not predict when a seed reaches its share limit",
    },
    .{
        .paths = &.{"sync torrent/result/magnet_uri"},
        .allow = .value,
        .why = "an edited tracker keeps its place in varuna, but not in qBittorrent",
    },
    .{
        .paths = &.{"move to a bad place/*"},
        .allow = .any,
        .why = "varuna creates the new directory after the reply, so it logs the error",
    },
};

const username = "admin";
const password = "adminadmin";
/// Precomputed PBKDF2-HMAC-SHA512 (100,000 rounds) of `password` with salt
/// `"a fixed test salt"[0..16]`, formatted as qBittorrent stores it:
/// base64 salt, `:`, base64 key. Avoids ~1.6 s of debug-mode hashing per run
/// while still exercising real login authentication.
const password_hash = "YSBmaXhlZCB0ZXN0IHNhbA==:zp2SJelHN56ZYMI5DhCDV4pZTRCr+LuP8UzZhsxF5a2IKmc0IVsn5TcxQS09cGPpSBlzVlSJO/SPzYW+j5ZkOA==";

pub const Server = struct {
    name: []const u8,
    dir: []const u8,
    record_path: []const u8,
    api_port: u16,
    process: Shell.ManagedProcess,
};

/// Runs the check. `keep` leaves the work directory for a closer look.
pub fn run(shell: *Shell, args: []const []const u8) !void {
    var keep = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--keep")) {
            keep = true;
        } else {
            printReport("unknown api-compat option: {s}\n", .{arg});
            return error.InvalidArgument;
        }
    }

    const version = probe(shell, &.{ "qbittorrent-nox", "--version" }) orelse
        return skip("qbittorrent-nox was not found");
    const library = probe(shell, &.{ "python3", "-c", "import importlib.metadata as m, qbittorrentapi, requests; print(m.version(\"qbittorrent-api\"))" }) orelse
        return skip("the Python library qbittorrent-api was not found");

    const work_dir = try shell.createTempDir("varuna-api-compat");
    printReport("comparing with {s}, using qbittorrent-api {s}, in {s}\n", .{ version, library, work_dir });

    var varuna = try startVaruna(shell, work_dir);
    defer varuna.process.stop();
    var qbittorrent = try startQbittorrent(shell, work_dir, "");
    defer qbittorrent.process.stop();

    {
        var varuna_client = try startClient(shell, &varuna);
        defer varuna_client.stop();
        var qbittorrent_client = try startClient(shell, &qbittorrent);
        defer qbittorrent_client.stop();
        try finishClient(&varuna_client);
        try finishClient(&qbittorrent_client);
    }

    const arena = shell.arena.allocator();
    var comparison: Comparison = .{ .arena = arena };
    const ours = try readRecord(arena, varuna.record_path);
    const reference = try readRecord(arena, qbittorrent.record_path);
    // A skipped or truncated placement probe must not look like parity.
    for ([_][]const u8{ "AutoTMM defaults", "AutoTMM disabled", "AutoTMM empty", "AutoTMM path", "AutoTMM inherit", "AutoTMM added", "AutoTMM moved" }) |step| {
        for ([_]std.json.Value{ ours, reference }) |record| {
            const reply = record.object.get(step) orelse return error.IncompletePlacementProbe;
            if (!reply.object.contains("result")) return error.IncompletePlacementProbe;
        }
    }
    try comparison.compare("", ours, reference);
    comparison.printAccepted();
    if (comparison.failures > 0) {
        printReport("{d} differences from qBittorrent; records are in {s}\n", .{ comparison.failures, work_dir });
        varuna.process.printLogs();
        return error.ApiDiffers;
    }
    if (keep) shell.temp_dirs.clearRetainingCapacity();
    printReport("api compatibility check passed: {d} values are equal\n", .{comparison.equal});
}

fn skip(reason: []const u8) void {
    printReport(
        "SKIPPED the api compatibility check: {s}. Run it in `nix develop .#performance-tools`.\n",
        .{reason},
    );
}

/// Returns the first line the command prints, or null if it fails.
pub fn probe(shell: *Shell, argv: []const []const u8) ?[]const u8 {
    const result = shell.execCapture(argv, .{}) catch return null;
    defer result.deinit(shell.allocator);
    const line = std.mem.sliceTo(result.stdout, '\n');
    return shell.fmt("{s}", .{line}) catch null;
}

pub fn startVaruna(shell: *Shell, work_dir: []const u8) !Server {
    const dir = try shell.path(&.{ work_dir, "varuna" });
    try shell.makePath(dir);
    const api_port = try shell.ports.take();
    const peer_port = try shell.ports.take();
    try shell.writeFile(try shell.path(&.{ dir, "varuna.toml" }), try shell.fmt(
        \\[daemon]
        \\api_port = {d}
        \\api_bind = "127.0.0.1"
        \\api_username = "{s}"
        \\api_password = "{s}"
        \\
        \\[storage]
        \\data_dir = "{s}/data"
        \\resume_db = "{s}/resume.db"
        \\
        \\[network]
        \\port_min = {d}
        \\port_max = {d}
        \\dht = false
        \\pex = false
        \\
    , .{ api_port, username, password, dir, dir, peer_port, peer_port }));
    const program = try shell.path(&.{ shell.root, "zig-out/bin/varuna" });
    return startServer(shell, "varuna", dir, api_port, &.{program});
}

/// `more` has further lines for the section `BitTorrent` of the configuration.
pub fn startQbittorrent(shell: *Shell, work_dir: []const u8, more: []const u8) !Server {
    const dir = try shell.path(&.{ work_dir, "qbittorrent" });
    const config_dir = try shell.path(&.{ dir, "qBittorrent/config" });
    try shell.makePath(config_dir);
    const api_port = try shell.ports.take();
    const peer_port = try shell.ports.take();
    try shell.writeFile(try shell.path(&.{ config_dir, "qBittorrent.conf" }), try shell.fmt(
        \\[LegalNotice]
        \\Accepted=true
        \\
        \\[BitTorrent]
        \\Session\DHTEnabled=false
        \\Session\LSDEnabled=false
        \\Session\PeXEnabled=false
        \\Session\Interface=lo
        \\Session\InterfaceName=lo
        \\{s}
        \\Session\QueueingSystemEnabled=false
        \\Session\Port={d}
        \\Session\DefaultSavePath={s}/data
        \\
        \\[Network]
        \\PortForwardingEnabled=false
        \\
        \\[Preferences]
        \\Connection\ResolvePeerCountries=false
        \\WebUI\Address=127.0.0.1
        \\WebUI\Port={d}
        \\WebUI\Username={s}
        \\WebUI\Password_PBKDF2="@ByteArray({s})"
        \\
    , .{ more, peer_port, dir, api_port, username, password_hash }));
    return startServer(shell, "qbittorrent", dir, api_port, &.{
        "qbittorrent-nox",
        try shell.fmt("--profile={s}", .{dir}),
    });
}

fn startServer(
    shell: *Shell,
    name: []const u8,
    dir: []const u8,
    api_port: u16,
    argv: []const []const u8,
) !Server {
    var process = try shell.spawnLogged(argv, .{
        .cwd = dir,
        .home = dir,
        .stdout_log = try shell.path(&.{ dir, "stdout.log" }),
        .stderr_log = try shell.path(&.{ dir, "stderr.log" }),
    });
    errdefer process.stop();
    try shell.waitForService(&process, api_port, 20_000);
    return .{
        .name = name,
        .dir = dir,
        .record_path = try shell.fmt("{s}.json", .{dir}),
        .api_port = api_port,
        .process = process,
    };
}

fn startClient(shell: *Shell, server: *const Server) !Shell.ManagedProcess {
    return shell.spawnLogged(&.{
        "python3",
        try shell.path(&.{ shell.root, "scripts/api_compat_client.py" }),
        try shell.fmt("http://127.0.0.1:{d}", .{server.api_port}),
        server.dir,
        server.record_path,
    }, .{
        .stdout_log = try shell.path(&.{ server.dir, "client.stdout.log" }),
        .stderr_log = try shell.path(&.{ server.dir, "client.stderr.log" }),
    });
}

fn finishClient(client: *Shell.ManagedProcess) !void {
    const term = try client.wait();
    if (term == .exited and term.exited == 0) return;
    client.printLogs();
    return error.ClientFailed;
}

fn readRecord(arena: std.mem.Allocator, path: []const u8) !std.json.Value {
    const fs = @import("fs_compat");
    const bytes = try fs.cwd().readFileAlloc(arena, path, 16 * 1024 * 1024);
    return std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
}

const Comparison = struct {
    arena: std.mem.Allocator,
    equal: usize = 0,
    failures: usize = 0,
    accepted_counts: [accepted.len]usize = @splat(0),

    /// Fields that only varuna has, such as `error_msg`, are ignored, because
    /// clients ignore them.
    fn compare(
        self: *Comparison,
        path: []const u8,
        varuna: ?std.json.Value,
        qbittorrent: std.json.Value,
    ) !void {
        const ours = varuna orelse return self.report(path, .missing, null, qbittorrent);
        if (kind(ours) != kind(qbittorrent)) return self.report(path, .any, ours, qbittorrent);
        switch (qbittorrent) {
            .object => |object| for (object.keys(), object.values()) |key, value| {
                try self.compare(try self.join(path, key), ours.object.get(key), value);
            },
            .array => |array| {
                if (array.items.len != ours.array.items.len) {
                    return self.report(path, .value, ours, qbittorrent);
                }
                for (ours.array.items, array.items, 0..) |our_item, item, i| {
                    const index = try std.fmt.allocPrint(self.arena, "{d}", .{i});
                    try self.compare(try self.join(path, index), our_item, item);
                }
            },
            else => {
                if (!scalarsEqual(ours, qbittorrent)) return self.report(path, .value, ours, qbittorrent);
                self.equal += 1;
            },
        }
    }

    fn join(self: *Comparison, path: []const u8, name: []const u8) ![]const u8 {
        if (path.len == 0) return name;
        return std.fmt.allocPrint(self.arena, "{s}/{s}", .{ path, name });
    }

    fn report(
        self: *Comparison,
        path: []const u8,
        difference: Difference,
        varuna: ?std.json.Value,
        qbittorrent: std.json.Value,
    ) !void {
        for (&accepted, &self.accepted_counts) |entry, *count| {
            if (entry.allow != .any and entry.allow != difference) continue;
            for (entry.paths) |pattern| {
                if (matches(pattern, path)) {
                    count.* += 1;
                    return;
                }
            }
        }
        self.failures += 1;
        printReport("DIFFERS {s}\n  varuna:      {s}\n  qBittorrent: {s}\n", .{
            path,
            if (varuna) |value| try self.excerpt(value) else "(missing)",
            try self.excerpt(qbittorrent),
        });
    }

    fn excerpt(self: *Comparison, value: std.json.Value) ![]const u8 {
        const text = try std.json.Stringify.valueAlloc(self.arena, value, .{});
        return text[0..@min(text.len, 300)];
    }

    fn printAccepted(self: *const Comparison) void {
        for (&accepted, &self.accepted_counts) |entry, count| {
            if (count > 0) printReport("accepted {d} times: {s}\n", .{ count, entry.why });
        }
    }
};

const Kind = enum { null, bool, number, string, array, object };

/// Whole and fractional numbers are one kind, as in JSON.
fn kind(value: std.json.Value) Kind {
    return switch (value) {
        .null => .null,
        .bool => .bool,
        .integer, .float, .number_string => .number,
        .string => .string,
        .array => .array,
        .object => .object,
    };
}

/// Compares two values of one kind. Numbers may differ by rounding.
fn scalarsEqual(a: std.json.Value, b: std.json.Value) bool {
    return switch (kind(a)) {
        .null => true,
        .bool => a.bool == b.bool,
        .number => @abs(number(a) - number(b)) < 0.001,
        .string => std.mem.eql(u8, a.string, b.string),
        .array, .object => unreachable,
    };
}

fn number(value: std.json.Value) f64 {
    return switch (value) {
        .integer => |integer| @floatFromInt(integer),
        .float => |float| float,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch std.math.nan(f64),
        else => unreachable,
    };
}

fn matches(pattern: []const u8, text: []const u8) bool {
    const star = std.mem.indexOfScalar(u8, pattern, '*') orelse return std.mem.eql(u8, pattern, text);
    if (!std.mem.startsWith(u8, text, pattern[0..star])) return false;
    const rest = pattern[star + 1 ..];
    for (star..text.len + 1) |start| {
        if (matches(rest, text[start..])) return true;
    }
    return false;
}

test "a pattern matches with stars" {
    try std.testing.expect(matches("a/*/c", "a/b/b/c"));
    try std.testing.expect(matches("*", ""));
    try std.testing.expect(!matches("a/*/c", "a/b"));
    try std.testing.expect(!matches("a", "ab"));
}
