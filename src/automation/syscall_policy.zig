//! Checks the io_uring policy of AGENTS.md on daemons that do real work: file and
//! network calls must go through the ring, apart from the named exceptions.
//!
//! strace writes one file per thread, with the stack of each call. An exception is
//! a function that may make a call, not a call that any code may make. This needs
//! a debug build, where the functions are not inlined.

const std = @import("std");
const printReport = @import("logging").report;
const Shell = @import("shell.zig");
const harness = @import("harness.zig");
const checks = @import("checks.zig");
const Fixture = @import("fixture.zig");
const Node = @import("Node.zig");
const fs = @import("fs_compat");

/// Every call that reads, writes, opens, changes or waits for a file or a socket.
/// A question mark allows for calls that an architecture does not have.
const traced = "execve,?open,openat,openat2,?creat,read,write,readv,writev,pread64,pwrite64,preadv,pwritev,preadv2,pwritev2," ++
    "socket,connect,bind,listen,accept,accept4,shutdown,sendto,sendmsg,sendmmsg,recvfrom,recvmsg,recvmmsg,sendfile,splice,copy_file_range," ++
    "fsync,fdatasync,sync,syncfs,sync_file_range,msync,fallocate,ftruncate,truncate,?rename,renameat,renameat2,?unlink,unlinkat," ++
    "?mkdir,mkdirat,?rmdir,?link,linkat,?symlink,symlinkat,getdents64,?stat,?lstat,fstat,newfstatat,statx,statfs,fstatfs,fgetxattr,?access,faccessat,faccessat2," ++
    "?poll,ppoll,?select,pselect6,?epoll_wait,epoll_pwait,epoll_pwait2,nanosleep,clock_nanosleep";

pub fn straceArgv(shell: *Shell, dir: []const u8, label: []const u8) ![]const []const u8 {
    return try shell.arena.allocator().dupe([]const u8, &.{
        "strace",
        // Trace from a grandchild. As the parent, strace ignores SIGTERM and
        // stopping it would hang.
        "-D",
        "-ff",
        "-qq",
        "-yy",
        "-k",
        // Calls that are not traced then cost nothing.
        "--seccomp-bpf",
        "-s",
        "64",
        "-e",
        "trace=" ++ traced,
        "-e",
        "signal=none",
        "-o",
        try shell.path(&.{ dir, try shell.fmt("{s}.trace", .{label}) }),
    });
}

const Thread = enum { event_loop, other };

/// A reason why a call is fine.
const Rule = struct {
    reason: []const u8,
    /// Any call, any target, any function and any thread, unless given.
    calls: []const []const u8 = &.{},
    targets: []const []const u8 = &.{},
    /// One of these must be in the stack.
    in: []const []const u8 = &.{},
    thread: ?Thread = null,

    fn matches(self: Rule, call: Call) bool {
        if (self.thread) |thread| if (thread != call.thread) return false;
        if (self.calls.len > 0 and !harness.argsContain(self.calls, call.name)) return false;
        if (self.targets.len > 0) for (self.targets) |target| {
            if (std.mem.indexOf(u8, call.target, target) != null) break;
        } else return false;
        if (self.in.len > 0) for (self.in) |function| {
            if (call.isIn(function)) break;
        } else return false;
        return true;
    }
};

/// The first rule that matches a call decides. A call without a rule fails the
/// check. Keep this in step with the exceptions in AGENTS.md.
const rules = [_]Rule{
    .{ .reason = "the loader of the program", .in = &.{loader} },
    .{ .reason = "stdout and stderr", .targets = &.{"<output>"} },
    .{ .reason = "wakes a thread or takes a signal: no file and no network", .calls = &.{ "read", "write" }, .targets = &.{ "eventfd", "signalfd" } },
    .{ .reason = "sets up or ends a socket, and never waits", .calls = &.{ "bind", "listen", "shutdown" } },
    .{ .reason = "before the event loop starts", .thread = .event_loop, .in = &.{ "config.load", "main.resolveDbPath", "main.loadSavedPreferences", "main.initSessionManager", "main.initDht", "main.restoreState" } },
    .{ .reason = "c-ares reads system configuration at startup", .thread = .event_loop, .in = &.{"main.initLinuxDns"}, .calls = &.{ "openat", "fstat", "newfstatat", "statx", "read", "close" } },
    .{ .reason = "after the event loop ends", .thread = .event_loop, .in = &.{ "SessionManagerOf(io.real_io.RealIO).deinit", "main.DhtState.deinit" } },
    .{ .reason = "SQLite on a background thread", .thread = .other, .in = &.{ "storage.sqlite_backend.", "storage.torrent_store.", "storage.schema." } },
    .{ .reason = "creates the files of a torrent once", .thread = .other, .in = &.{"storage.writer.PieceStoreOf(io.real_io.RealIO).init"}, .calls = &.{ "openat", "mkdirat", "statx", "newfstatat", "statfs", "fstatfs", "fgetxattr", "ftruncate" } },
    .{ .reason = "looks for the files of a torrent once, before they are created", .thread = .other, .in = &.{"TorrentSessionOf(io.real_io.RealIO).checkFiles"}, .calls = &.{ "statx", "newfstatat" } },
    .{ .reason = "io_uring cannot list a directory", .thread = .other, .in = &.{"io.posix_file_pool."}, .calls = &.{"getdents64"} },
};

/// Stands in the stack of calls before the first one of the daemon.
const loader = "(loader)";

const Call = struct {
    name: []const u8,
    /// The path, or what the file descriptor stands for.
    target: []const u8,
    line: []const u8,
    /// Functions of the daemon, the innermost first.
    stack: []const []const u8,
    thread: Thread,

    fn isIn(self: Call, function: []const u8) bool {
        for (self.stack) |frame| if (std.mem.indexOf(u8, frame, function) != null) return true;
        return false;
    }
};

/// Reads the file of one thread. The first thread is the one with the `execve`.
fn parseThread(arena: std.mem.Allocator, text: []const u8, calls: *std.ArrayList(Call)) !void {
    const thread: Thread = if (std.mem.startsWith(u8, text, "execve(")) .event_loop else .other;
    var is_loading = thread == .event_loop;
    var stack: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var current: ?[]const u8 = null;
    while (true) {
        const line = lines.next();
        if (line) |l| if (std.mem.startsWith(u8, l, " > ")) {
            if (functionOf(l)) |function| try stack.append(arena, function);
            continue;
        };
        if (current) |call| if (std.mem.indexOfScalar(u8, call, '(')) |paren| {
            const is_name = for (call[0..paren]) |c| {
                if (!std.ascii.isAlphanumeric(c) and c != '_') break false;
            } else paren > 0;
            if (stack.items.len > 0) is_loading = false;
            if (is_loading) try stack.append(arena, loader);
            if (is_name and !std.mem.eql(u8, call[0..paren], "execve")) try calls.append(arena, .{
                .name = call[0..paren],
                .target = targetOf(call[paren + 1 ..]),
                .line = call,
                .stack = try stack.toOwnedSlice(arena),
                .thread = thread,
            });
        };
        stack.clearRetainingCapacity();
        current = line orelse return;
    }
}

/// ` > /path/varuna(io.ring.open+0x3e) [0x167]` gives `io.ring.open`. Frames of
/// libraries give null.
fn functionOf(line: []const u8) ?[]const u8 {
    const begin = std.mem.indexOf(u8, line, "/varuna(") orelse return null;
    const rest = line[begin + "/varuna(".len ..];
    const end = std.mem.lastIndexOf(u8, rest, "+0x") orelse return null;
    return rest[0..end];
}

fn targetOf(args: []const u8) []const u8 {
    if (std.mem.startsWith(u8, args, "1<") or std.mem.startsWith(u8, args, "2<")) return "<output>";
    if (args.len > 0 and args[0] == '"') return args[1 .. std.mem.indexOfScalarPos(u8, args, 1, '"') orelse args.len];
    // `AT_FDCWD</dir>, "path"` names a path.
    if (std.mem.startsWith(u8, args, "AT_FDCWD")) {
        const begin = (std.mem.indexOfScalar(u8, args, '"') orelse return args) + 1;
        return args[begin .. std.mem.indexOfScalarPos(u8, args, begin, '"') orelse args.len];
    }
    const open = std.mem.indexOfScalar(u8, args, '<') orelse return args[0 .. std.mem.indexOfAny(u8, args, ",)") orelse args.len];
    if (std.mem.indexOfScalar(u8, args[0..open], ',') != null) return args[0..std.mem.indexOfScalar(u8, args, ',').?];
    var depth: usize = 0;
    for (args[open..], open..) |c, i| switch (c) {
        '<' => depth += 1,
        '>' => {
            // `->` stands between the two ends of a connection.
            if (args[i - 1] == '-') continue;
            depth -= 1;
            if (depth == 0) return args[open + 1 .. i];
        },
        else => {},
    };
    return args[open + 1 ..];
}

test "reads calls with their targets and stacks" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var calls: std.ArrayList(Call) = .empty;
    try parseThread(arena.allocator(),
        \\execve("./varuna", ["varuna"], 0x7f /* 1 var */) = 0
        \\ > /lib/ld-linux-x86-64.so.2(_start+0x0) [0x22c20]
        \\openat(AT_FDCWD</work>, "/data/a.db", O_RDWR, 0644) = 7</data/a.db>
        \\ > /lib/libc.so.6(__open+0x93) [0x11b703]
        \\ > /work/zig-out/bin/varuna(storage.Db.open+0x3e) [0x167b20e]
        \\ > /work/zig-out/bin/varuna(main.main+0x1abf) [0x13d4ecf]
        \\recvfrom(9<TCP:[127.0.0.1:1->127.0.0.1:2]>, "x", 1, 0, NULL, NULL) = 1
        \\nanosleep({tv_sec=1, tv_nsec=0}, NULL) = 0
        \\
    , &calls);
    try std.testing.expectEqual(3, calls.items.len);
    const open = calls.items[0];
    try std.testing.expectEqualStrings("openat", open.name);
    try std.testing.expectEqualStrings("/data/a.db", open.target);
    try std.testing.expectEqual(2, open.stack.len);
    try std.testing.expect(open.isIn("storage.Db.open") and !open.isIn("__open") and open.thread == .event_loop);
    try std.testing.expectEqualStrings("TCP:[127.0.0.1:1->127.0.0.1:2]", calls.items[1].target);
    try std.testing.expectEqualStrings("nanosleep", calls.items[2].name);
    try std.testing.expectEqual(0, calls.items[2].stack.len);
}

/// Traces a seeder and two leechers, one over TCP and one over uTP, from start to
/// stop: check of the data, announces, transfer, pause, move and delete. Then a
/// v2 transfer whose seeder must read its file to answer a hash request.
pub fn run(shell: *Shell, args: []const []const u8) !void {
    if (args.len != 0) return error.InvalidArgument;
    if (try harness.findExecutable(shell, "strace") == null) {
        printReport("{s}: needs strace\n", .{checks.skipped_mark});
        return;
    }
    const dir = try shell.createTempDir("varuna-syscalls");
    const trace_dir = try shell.path(&.{ dir, "trace" });
    try shell.makePath(trace_dir);
    try work(shell, dir, trace_dir);
    try expectNodeTraces(trace_dir, trace_prefixes[0..]);
    try check(shell, trace_dir);
}

/// Every daemon that `work` starts, by the start of its trace file names.
const trace_prefixes = [_][]const u8{
    "seeder.trace.",
    "tcp.trace.",
    "utp.trace.",
    "v2-seeder.trace.",
    "v2-leecher.trace.",
};

/// Fails unless `trace_dir` has a non-empty trace for each named daemon. strace
/// with `-ff` names each thread's file `<label>.trace.<tid>`, and threads with
/// no traced calls leave empty files. `check` stays general for other trace
/// directories; this guard belongs to the full `run`.
fn expectNodeTraces(trace_dir: []const u8, comptime prefixes: []const []const u8) !void {
    var traces = try fs.cwd().openDir(trace_dir, .{ .iterate = true });
    defer traces.close();
    var seen: [prefixes.len]bool = @splat(false);
    var files = traces.iterate();
    while (try files.next()) |file| {
        const stat = traces.statFile(file.name) catch continue;
        if (stat.size == 0) continue;
        for (prefixes, 0..) |prefix, i| {
            if (std.mem.startsWith(u8, file.name, prefix)) seen[i] = true;
        }
    }
    for (prefixes, seen) |prefix, present| {
        if (!present) {
            printReport("no trace of the daemon {s} in {s}\n", .{ prefix, trace_dir });
            return error.MissingTrace;
        }
    }
}

test "a missing daemon trace is an error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(dir_path);

    // All but one daemon, plus an empty file for the missing one.
    var name_buf: [64]u8 = undefined;
    for (trace_prefixes[0 .. trace_prefixes.len - 1]) |prefix| {
        const name = try std.fmt.bufPrint(&name_buf, "{s}1", .{prefix});
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = "x" });
    }
    const last = try std.fmt.bufPrint(&name_buf, "{s}1", .{trace_prefixes[trace_prefixes.len - 1]});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = last, .data = "" });
    try std.testing.expectError(error.MissingTrace, expectNodeTraces(dir_path, trace_prefixes[0..]));

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = last, .data = "x" });
    try expectNodeTraces(dir_path, trace_prefixes[0..]);
}

/// Judges the traces in a directory, as `straceArgv` writes them.
pub fn check(shell: *Shell, trace_dir: []const u8) !void {
    const arena = shell.arena.allocator();
    var calls: std.ArrayList(Call) = .empty;
    var traces = try fs.cwd().openDir(trace_dir, .{ .iterate = true });
    defer traces.close();
    var files = traces.iterate();
    while (try files.next()) |file| {
        const text = traces.readFileAlloc(arena, file.name, 256 * 1024 * 1024) catch |err| {
            if (err != error.StreamTooLong) return err;
            // A normal one has 10 MB.
            printReport("{s}/{s} is larger than 256 MB: this thread repeats a call without end\n", .{ trace_dir, file.name });
            return error.ThreadSpins;
        };
        try parseThread(arena, text, &calls);
    }
    try judge(arena, calls.items);
}

/// The payload of the v2 transfer: one file of four pieces, so that its Merkle
/// tree does not fit in its root and a peer must ask for the hashes.
const v2 = struct {
    const name = "v2.bin";
    const piece_length: u32 = 32 * 1024;
    const size: u64 = 4 * piece_length;
    const block_size: u32 = 16 * 1024;
    const seed: u64 = 23;
};

const Sha256 = std.crypto.hash.sha2.Sha256;

fn sha256(data: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    Sha256.hash(data, &digest, .{});
    return digest;
}

fn hashPair(left: [32]u8, right: [32]u8) [32]u8 {
    var hasher = Sha256.init(.{});
    hasher.update(&left);
    hasher.update(&right);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

/// The root over a power-of-two layer of hashes.
fn layerRoot(allocator: std.mem.Allocator, hashes: []const [32]u8) ![32]u8 {
    std.debug.assert(std.math.isPowerOfTwo(hashes.len));
    const current = try allocator.dupe([32]u8, hashes);
    defer allocator.free(current);
    var len = current.len;
    while (len > 1) {
        for (0..len / 2) |i| current[i] = hashPair(current[2 * i], current[2 * i + 1]);
        len /= 2;
    }
    return current[0];
}

/// The hashes of the pieces of one file, as BEP 52 builds them: blocks of 16
/// KiB, and each piece a tree over the blocks of the piece, with zero hashes
/// for the blocks past the end of the file.
fn pieceHashes(allocator: std.mem.Allocator, data: []const u8, piece_length: u32) ![]([32]u8) {
    std.debug.assert(piece_length >= v2.block_size and std.math.isPowerOfTwo(piece_length));
    const piece_count: usize = @intCast(std.math.divCeil(u64, data.len, piece_length) catch unreachable);
    if (piece_count == 0) return error.EmptyFile;
    const length: u32 = @intCast(@min(piece_length, data.len));
    const leaf_count: usize = std.math.ceilPowerOfTwoAssert(usize, (length + v2.block_size - 1) / v2.block_size);

    const hashes = try allocator.alloc([32]u8, piece_count);
    errdefer allocator.free(hashes);
    const leaves = try allocator.alloc([32]u8, leaf_count);
    defer allocator.free(leaves);
    for (hashes, 0..) |*hash, i| {
        const start = i * piece_length;
        const piece = data[start..@min(start + piece_length, data.len)];
        for (leaves, 0..) |*leaf, b| {
            const block_start = @min(b * v2.block_size, piece.len);
            const block = piece[block_start..@min(block_start + v2.block_size, piece.len)];
            leaf.* = if (block.len > 0) sha256(block) else @splat(0);
        }
        hash.* = try layerRoot(allocator, leaves);
    }
    return hashes;
}

/// The `pieces root` of one file: the Merkle tree over its pieces, padded to a
/// power of two with the hash of a piece past the end.
fn fileRoot(allocator: std.mem.Allocator, hashes: []const [32]u8, piece_length: u32) ![32]u8 {
    const padded_count = std.math.ceilPowerOfTwoAssert(usize, hashes.len);
    const padded = try allocator.alloc([32]u8, padded_count);
    defer allocator.free(padded);
    @memcpy(padded[0..hashes.len], hashes);
    if (hashes.len < padded_count) {
        const leaves_per_piece = std.math.ceilPowerOfTwoAssert(usize, (piece_length + v2.block_size - 1) / v2.block_size);
        const empty_leaves = try allocator.alloc([32]u8, leaves_per_piece);
        defer allocator.free(empty_leaves);
        @memset(empty_leaves, @splat(0));
        const empty_piece = try layerRoot(allocator, empty_leaves);
        @memset(padded[hashes.len..], empty_piece);
    }
    return try layerRoot(allocator, padded);
}

/// Writes a single-file pure v2 torrent without `piece layers`. BEP 52
/// `.torrent` files normally carry `piece layers` for files with more than one
/// piece, but we intentionally omit that dictionary (as a magnet-fetched v2
/// `info` dictionary would) so the seeder cannot answer from metainfo memory
/// and must read the file from disk to build the Merkle tree a peer asks for.
/// The returned Fixture carries only the fields that `Node` uses, and its
/// payload is this one file.
fn createV2Fixture(shell: *Shell, dir: []const u8, tracker_url: []const u8) !Fixture {
    const allocator = shell.arena.allocator();
    const root = try shell.path(&.{ dir, "source" });
    try shell.makePath(root);
    const file = try shell.path(&.{ root, v2.name });
    try harness.writeRandomFile(file, v2.size, v2.seed);

    const data = try fs.cwd().readFileAlloc(allocator, file, v2.size + 1);
    const hashes = try pieceHashes(allocator, data, v2.piece_length);
    const root_hash = try fileRoot(allocator, hashes, v2.piece_length);

    var output: std.ArrayList(u8) = .empty;
    try output.print(allocator, "d8:announce{d}:{s}4:infod9:file treed{d}:{s}d0:d6:lengthi{d}e11:pieces root32:", .{
        tracker_url.len, tracker_url, v2.name.len, v2.name, v2.size,
    });
    try output.appendSlice(allocator, &root_hash);
    try output.print(allocator, "eee12:meta versioni2e4:name{d}:{s}12:piece lengthi{d}eee", .{
        v2.name.len, v2.name, v2.piece_length,
    });

    const torrent = try shell.path(&.{ dir, "payload.torrent" });
    try shell.writeFile(torrent, output.items);
    return .{
        .root = root,
        .torrent = torrent,
        .info_hash = try harness.torrentInfoHash(shell, torrent),
    };
}

test "the v2 file tree is BEP 52's" {
    const allocator = std.testing.allocator;
    // The same file and torrent that the hash message tests use, whose tree
    // follows from the BEP 52 text alone.
    const size = 4 * 32768 + 20000;
    const data = try allocator.alloc(u8, size);
    defer allocator.free(data);
    for (data, 0..) |*byte, i| byte.* = @intCast(i % 251);

    var expected_root: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&expected_root, "1cb0f8e8dd90f3dcffd5d87879d4021ac7d03bdf446c84e0e5fe074c8bb62ded") catch unreachable;
    var expected_layer: [160]u8 = undefined;
    _ = std.fmt.hexToBytes(&expected_layer, "d9e13d0b676ad681164ef0b7b5910d1328ea83a047cad57e619d76bbe3a08525e28097eaaa55956702cf8195d1a551dbabb63e3d679b294cf33d506a6b5ef479" ++
        "c652249676984ba0be8db1d26efa9e0c67cd14299b02eaab326419a0f91a1aecac13964b51d3110275d8500b340b92fd2ac4bab61bd18eef21651b1e26ec4a78" ++
        "63e5db4c752b68f813772b7a2803ca2113e6275032304636e433870dba122068") catch unreachable;

    const hashes = try pieceHashes(allocator, data, v2.piece_length);
    defer allocator.free(hashes);
    try std.testing.expectEqual(@as(usize, 5), hashes.len);
    try std.testing.expectEqualSlices(u8, &expected_layer, std.mem.sliceAsBytes(hashes));
    const root_hash = try fileRoot(allocator, hashes, v2.piece_length);
    try std.testing.expectEqualSlices(u8, &expected_root, &root_hash);
}

/// Starts two daemons under strace that move a v2 torrent without `piece
/// layers`, so that the seeder must read its file to answer the leecher's
/// request for the Merkle hashes.
fn v2Transfer(shell: *Shell, dir: []const u8, trace_dir: []const u8) !void {
    const v2_dir = try shell.path(&.{ dir, "v2" });
    try shell.makePath(v2_dir);
    const tracker_port = try shell.portOrFree(null);
    const fixture = try createV2Fixture(shell, v2_dir, try shell.fmt("http://127.0.0.1:{d}/announce", .{tracker_port}));
    var tracker = try harness.startTracker(shell, v2_dir, tracker_port, fixture.info_hash);
    defer tracker.stop();

    var seeder: Node = try .create(shell, dir, "v2-seeder", fixture, .{ .transport = "tcp_only" });
    defer seeder.stop();
    var leecher: Node = try .create(shell, dir, "v2-leecher", fixture, .{ .transport = "tcp_only" });
    defer leecher.stop();
    try shell.exec(&.{
        "cp",
        try shell.path(&.{ fixture.root, v2.name }),
        try shell.path(&.{ seeder.data_dir, v2.name }),
    }, .{});

    for ([_]*Node{ &seeder, &leecher }) |node| {
        const trace = try straceArgv(shell, trace_dir, node.name);
        node.prefix = try std.mem.concat(shell.arena.allocator(), []const u8, &.{ trace, &.{ "-E", "MALLOC_ARENA_MAX=1" } });
        try node.start();
    }
    try seeder.addAndCheck(fixture, 1);
    try leecher.add(fixture);
    try leecher.waitForProgress(1, 120);
    try shell.exec(&.{
        "cmp",
        try shell.path(&.{ fixture.root, v2.name }),
        try shell.path(&.{ leecher.data_dir, v2.name }),
    }, .{});
}

fn work(shell: *Shell, dir: []const u8, trace_dir: []const u8) !void {
    const tracker_port = try shell.portOrFree(null);
    const fixture = try Fixture.create(shell, dir, try shell.fmt("http://127.0.0.1:{d}/announce", .{tracker_port}), 21);
    var tracker = try harness.startTracker(shell, dir, tracker_port, fixture.info_hash);
    defer tracker.stop();
    var seeder: Node = try .create(shell, dir, "seeder", fixture, .{ .has = .everything });
    defer seeder.stop();
    var over_tcp: Node = try .create(shell, dir, "tcp", fixture, .{ .transport = "tcp_only" });
    defer over_tcp.stop();
    // Exercise descriptor-relative creation and pool reopens under strace
    // alongside the unconfined seeder. Also cover a two-root move and deletion.
    const moved = try shell.path(&.{ dir, "moved" });
    try shell.makePath(moved);
    over_tcp.config.allowed_roots = &.{ over_tcp.data_dir, moved };
    var over_utp: Node = try .create(shell, dir, "utp", fixture, .{ .transport = "utp_only", .encryption = "disabled" });
    defer over_utp.stop();
    over_utp.config.allowed_roots = &.{over_utp.data_dir};
    for ([_]*Node{ &seeder, &over_tcp, &over_utp }) |node| {
        // glibc 2.44 reads /proc/sys/vm/overcommit_memory when it trims a
        // secondary arena. Use one arena only in the traced test processes.
        const trace = try straceArgv(shell, trace_dir, node.name);
        node.prefix = try std.mem.concat(shell.arena.allocator(), []const u8, &.{ trace, &.{ "-E", "MALLOC_ARENA_MAX=1" } });
        try node.start();
    }
    try seeder.addAndCheck(fixture, 1);
    for ([_]*Node{ &over_tcp, &over_utp }) |node| try node.add(fixture);
    for ([_]*Node{ &over_tcp, &over_utp }) |node| {
        // strace makes this slow: 60 to 150 s on a busy machine.
        try node.waitForProgress(1, 450);
        try fixture.expectIn(shell, node.data_dir);
        // Include the on-demand procfs sample in the daemon syscall trace.
        const report = try harness.apiGet(shell, node.config.ports.api, node.sid, "/metrics");
        defer shell.allocator.free(report);
        const received = "varuna_payload_received_bytes_total ";
        const start = (std.mem.indexOf(u8, report, "\n" ++ received) orelse return error.NoPayloadMetric) + 1 + received.len;
        const end = std.mem.indexOfScalarPos(u8, report, start, '\n') orelse return error.TruncatedMetrics;
        if (try std.fmt.parseUnsigned(u64, report[start..end], 10) < Fixture.total_size) return error.UncountedPayload;
        if (std.mem.indexOf(u8, report, fixture.info_hash) != null) return error.PrivateMetric;
    }
    const hash = fixture.info_hash;
    try over_tcp.post("/api/v2/torrents/stop", try shell.fmt("hashes={s}", .{hash}));
    try over_tcp.post("/api/v2/torrents/start", try shell.fmt("hashes={s}", .{hash}));
    try over_tcp.post("/api/v2/torrents/setLocation", try shell.fmt("hashes={s}&location={s}", .{ hash, try harness.urlEncode(shell, moved) }));
    @import("thread_compat").sleep(2 * std.time.ns_per_s);
    try over_utp.post("/api/v2/torrents/delete", try shell.fmt("hashes={s}&deleteFiles=true", .{hash}));
    @import("thread_compat").sleep(2 * std.time.ns_per_s);
    try v2Transfer(shell, dir, trace_dir);
}

/// The ring wakes the loop, so it has little to read by itself. A read in every
/// pass would be several for each block that is transferred.
const max_loop_reads = 50;

fn judge(arena: std.mem.Allocator, calls: []const Call) !void {
    // An empty or cut trace would pass every rule.
    var counts: [rules.len]usize = @splat(0);
    var violations: std.StringArrayHashMapUnmanaged(struct { count: usize, example: Call }) = .empty;
    for (calls) |call| {
        for (&rules, &counts) |*rule, *count| {
            if (!rule.matches(call)) continue;
            count.* += 1;
            break;
        } else {
            const key = try std.fmt.allocPrint(arena, "{s} in {s} on the {s} thread", .{ call.name, nearest(call), @tagName(call.thread) });
            const entry = try violations.getOrPut(arena, key);
            if (!entry.found_existing) entry.value_ptr.* = .{ .count = 0, .example = call };
            entry.value_ptr.count += 1;
        }
    }
    if (counts[ruleAbout("eventfd")] == 0 or counts[ruleAbout("storage.sqlite_backend.")] == 0) {
        printReport("the trace has {d} calls and lacks those of every daemon; is this a debug build under strace -k?\n", .{calls.len});
        return error.TraceIsIncomplete;
    }

    var loop_reads: usize = 0;
    for (calls) |call| {
        if (call.thread == .event_loop and std.mem.eql(u8, call.name, "read") and rules[ruleAbout("eventfd")].matches(call)) loop_reads += 1;
    }
    for (rules, counts) |rule, count| printReport("{d:>7} calls: {s}\n", .{ count, rule.reason });
    for (violations.keys(), violations.values()) |key, group| {
        printReport("error: {d} calls outside io_uring: {s}, for example\n  {s}\n", .{ group.count, key, group.example.line });
        for (group.example.stack) |function| printReport("    {s}\n", .{function});
    }
    if (violations.count() > 0) return error.IoPolicyViolation;
    if (loop_reads > max_loop_reads) {
        printReport("error: the event loop read an eventfd or a signalfd {d} times; does it do so in every pass?\n", .{loop_reads});
        return error.LoopPolls;
    }
}

fn ruleAbout(comptime word: []const u8) usize {
    inline for (rules, 0..) |rule, i| {
        inline for (rule.targets ++ rule.in) |text| if (comptime std.mem.eql(u8, text, word)) return i;
    }
    @compileError("no rule about " ++ word);
}

/// The innermost function that is not a wrapper of the call itself.
fn nearest(call: Call) []const u8 {
    for (call.stack) |function| {
        for ([_][]const u8{ "os.linux.", "posix.", "posix_compat.", "fs_compat.", "Io." }) |wrapper| {
            if (std.mem.startsWith(u8, function, wrapper)) break;
        } else return function;
    }
    return "an unknown function";
}

test "a call without a rule breaks the policy" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const sqlite = "storage.sqlite_backend.SqliteBackend.open";
    const usual = [_]Call{
        .{ .name = "read", .target = "{eventfd-count=0}", .line = "", .stack = &.{}, .thread = .event_loop },
        .{ .name = "pread64", .target = "/resume.db", .line = "", .stack = &.{sqlite}, .thread = .other },
    };
    try judge(arena.allocator(), &usual);
    // The same function on the wrong thread, and a socket on any thread.
    for ([_]Call{
        .{ .name = "pread64", .target = "/resume.db", .line = "", .stack = &.{sqlite}, .thread = .event_loop },
        .{ .name = "sendto", .target = "TCP:[1->2]", .line = "", .stack = &.{"io.peer_handler.send"}, .thread = .other },
    }) |bad| try std.testing.expectError(error.IoPolicyViolation, judge(arena.allocator(), &(usual ++ .{bad})));
    try std.testing.expectError(error.TraceIsIncomplete, judge(arena.allocator(), usual[0..1]));
    try std.testing.expectError(error.LoopPolls, judge(arena.allocator(), &(@as([max_loop_reads]Call, @splat(usual[0])) ++ usual)));
}
