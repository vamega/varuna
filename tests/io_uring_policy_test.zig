//! Static AST-based `io_uring` policy gate for daemon core modules.
//!
//! Uses Zig's own `std.zig.Ast` parser to scan every non-test `.zig` file under
//! the daemon directories, skipping `test "..." { ... }` subtrees (`.test_decl`)
//! and `*_test.zig` files. Any blocking POSIX/Linux I/O call, direct blocking
//! stdlib stream/file type, or blocking `thread.sleep` outside the explicit,
//! audited allowlist below fails the build.
//!
//! Every allowlist entry must match at least once (0-match entries fail the
//! test so stale exemptions cannot linger). Keep this allowlist minimal and
//! aligned with the `io_uring Policy` section of `AGENTS.md`.

const std = @import("std");
const fs = @import("fs_compat");
const printReport = @import("logging").report;
const Ast = std.zig.Ast;
const testing = std.testing;

const daemon_dirs = [_][]const u8{
    "src/daemon",
    "src/io",
    "src/net",
    "src/rpc",
    "src/storage",
    "src/tracker",
    "src/dht",
    "src/torrent",
    "src/crypto",
};

const daemon_files = [_][]const u8{
    "src/main.zig",
};

const forbidden_io_fns = [_][]const u8{
    "pread",
    "pwrite",
    "preadv",
    "pwritev",
    "pread64",
    "pwrite64",
    "read",
    "write",
    "readv",
    "writev",
    "sendto",
    "recvfrom",
    "sendmsg",
    "recvmsg",
    "connect",
    "accept",
    "accept4",
    "fsync",
    "fdatasync",
    "sendfile",
    "splice",
    "copy_file_range",
};

const AllowEntry = struct {
    path: []const u8,
    /// When non-null, restricts the exemption to a single top-level declaration
    /// name (e.g. an inline test helper or narrow wrapper) so new calls in the
    /// same file are still caught.
    decl: ?[]const u8 = null,
    symbol: []const u8,
    reason: []const u8,
};

const allowlist = [_]AllowEntry{
    // ── Alternate non-io_uring IO backends (documented in AGENTS.md) ────────
    .{ .path = "src/io/epoll_mmap_io.zig", .decl = "EpollMmapIO", .symbol = "posix.read", .reason = "epoll fallback backend: drain non-blocking wakeup eventfd" },
    .{ .path = "src/io/epoll_mmap_io.zig", .decl = "EpollMmapIO", .symbol = "posix.connect", .reason = "epoll fallback backend: non-blocking socket connect" },
    .{ .path = "src/io/epoll_mmap_io.zig", .decl = "doRecvmsg", .symbol = "linux.recvmsg", .reason = "epoll fallback backend: non-blocking readiness-driven recvmsg" },
    .{ .path = "src/io/epoll_mmap_io.zig", .decl = "doSendmsg", .symbol = "linux.sendmsg", .reason = "epoll fallback backend: non-blocking readiness-driven sendmsg" },
    .{ .path = "src/io/epoll_mmap_io.zig", .decl = "doAccept", .symbol = "posix.accept", .reason = "epoll fallback backend: non-blocking readiness-driven accept" },

    .{ .path = "src/io/epoll_posix_io.zig", .decl = "EpollPosixIO", .symbol = "posix.read", .reason = "epoll fallback backend: drain non-blocking wakeup eventfd" },
    .{ .path = "src/io/epoll_posix_io.zig", .decl = "EpollPosixIO", .symbol = "posix.connect", .reason = "epoll fallback backend: non-blocking socket connect" },
    .{ .path = "src/io/epoll_posix_io.zig", .decl = "doRecvmsg", .symbol = "linux.recvmsg", .reason = "epoll fallback backend: non-blocking readiness-driven recvmsg" },
    .{ .path = "src/io/epoll_posix_io.zig", .decl = "doSendmsg", .symbol = "linux.sendmsg", .reason = "epoll fallback backend: non-blocking readiness-driven sendmsg" },
    .{ .path = "src/io/epoll_posix_io.zig", .decl = "doAccept", .symbol = "posix.accept", .reason = "epoll fallback backend: non-blocking readiness-driven accept" },

    .{ .path = "src/io/kqueue_mmap_io.zig", .decl = "KqueueMmapIO", .symbol = "posix.connect", .reason = "macOS kqueue dev backend: non-blocking socket connect" },
    .{ .path = "src/io/kqueue_mmap_io.zig", .decl = "KqueueMmapIO", .symbol = "posix.accept", .reason = "macOS kqueue dev backend: non-blocking socket accept" },

    .{ .path = "src/io/kqueue_posix_io.zig", .decl = "KqueuePosixIO", .symbol = "posix.connect", .reason = "macOS kqueue dev backend: non-blocking socket connect" },
    .{ .path = "src/io/kqueue_posix_io.zig", .decl = "KqueuePosixIO", .symbol = "posix.accept", .reason = "macOS kqueue dev backend: non-blocking socket accept" },

    .{ .path = "src/io/posix_file_pool.zig", .decl = "BlockingOpPool", .symbol = "thread.sleep", .reason = "test-only `builtin.is_test` worker hold hook in non-io_uring file pool" },
    .{ .path = "src/io/posix_file_pool.zig", .decl = "executeRead", .symbol = "posix.pread", .reason = "non-io_uring backend worker pool: disk read" },
    .{ .path = "src/io/posix_file_pool.zig", .decl = "executeWrite", .symbol = "posix.write", .reason = "non-io_uring backend worker pool: stream write" },
    .{ .path = "src/io/posix_file_pool.zig", .decl = "executeWrite", .symbol = "posix.pwrite", .reason = "non-io_uring backend worker pool: positioned disk write" },
    .{ .path = "src/io/posix_file_pool.zig", .decl = "executeFsync", .symbol = "linux.fdatasync", .reason = "non-io_uring backend worker pool: fdatasync" },
    .{ .path = "src/io/posix_file_pool.zig", .decl = "executeFsync", .symbol = "linux.fsync", .reason = "non-io_uring backend worker pool: fsync" },
    .{ .path = "src/io/posix_file_pool.zig", .decl = "executeFsync", .symbol = "posix.fsync", .reason = "non-io_uring backend worker pool: macOS/POSIX fsync" },
    .{ .path = "src/io/posix_file_pool.zig", .decl = "executeCopyFileChunk", .symbol = "linux.copy_file_range", .reason = "non-io_uring backend worker pool: copy_file_range offload" },
    .{ .path = "src/io/posix_file_pool.zig", .decl = "executeCopyFileChunkReadWrite", .symbol = "posix.pread", .reason = "non-io_uring backend worker pool: cross-fs copy fallback read" },
    .{ .path = "src/io/posix_file_pool.zig", .decl = "executeCopyFileChunkReadWrite", .symbol = "posix.pwrite", .reason = "non-io_uring backend worker pool: cross-fs copy fallback write" },

    // ── Non-blocking eventfd / signalfd wakeups (no file or network I/O) ────
    .{ .path = "src/io/signal.zig", .decl = "consume", .symbol = "posix.read", .reason = "drain non-blocking signalfd" },
    .{ .path = "src/io/signal.zig", .decl = "handleSignal", .symbol = "posix.write", .reason = "async-signal-safe wakeup write in signal handler" },
    .{ .path = "src/io/wakeup.zig", .decl = "Wakeup", .symbol = "posix.write", .reason = "wake event loop via non-blocking eventfd" },
    .{ .path = "src/io/dns_threadpool.zig", .decl = "signalCompletion", .symbol = "posix.write", .reason = "wake event loop via eventfd from DNS worker thread" },
    .{ .path = "src/io/http_executor.zig", .decl = "HttpExecutorOf", .symbol = "posix.read", .reason = "drain non-blocking DNS completion eventfd" },
    .{ .path = "src/tracker/udp_executor.zig", .decl = "UdpTrackerExecutorOf", .symbol = "posix.read", .reason = "drain non-blocking DNS completion eventfd" },

    // ── One-shot sd_notify (documented exception in AGENTS.md) ──────────────
    .{ .path = "src/daemon/systemd.zig", .decl = "notify", .symbol = "posix.connect", .reason = "one-shot AF_UNIX sd_notify connect (READY=1 / STOPPING=1)" },
    .{ .path = "src/daemon/systemd.zig", .decl = "notify", .symbol = "posix.write", .reason = "one-shot AF_UNIX sd_notify write (READY=1 / STOPPING=1)" },

    // ── Pre-existing documented daemon idle & standalone tool/compat helpers ─
    .{ .path = "src/daemon/main_loop.zig", .decl = "MainLoopOf", .symbol = "thread.sleep", .reason = "idle backoff sleep only when zero ring I/O and no log output exist" },
    .{ .path = "src/crypto/mse.zig", .decl = "sendAll", .symbol = "posix.write", .reason = "synchronous MSE helper for standalone tools/tests (daemon uses async peer_steps)" },
    .{ .path = "src/crypto/mse.zig", .decl = "recvExact", .symbol = "posix.read", .reason = "synchronous MSE helper for standalone tools/tests (daemon uses async peer_steps)" },
    .{ .path = "src/crypto/mse.zig", .decl = "handshakeResponder", .symbol = "posix.read", .reason = "synchronous MSE helper for standalone tools/tests (daemon uses async peer_steps)" },
    .{ .path = "src/net/peer_wire.zig", .decl = "sendAll", .symbol = "posix.write", .reason = "synchronous peer-wire framing helper for standalone tools/tests (daemon uses io/protocol)" },
    .{ .path = "src/net/peer_wire.zig", .decl = "recvExact", .symbol = "posix.read", .reason = "synchronous peer-wire framing helper for standalone tools/tests (daemon uses io/protocol)" },
    .{ .path = "src/net/std_net_compat.zig", .decl = "tcpConnectToAddress", .symbol = "posix.connect", .reason = "stdlib net compatibility shim used by varuna-ctl/varuna-tui/tests" },

    // ── Narrowly scoped inline test helpers outside `.test_decl` blocks ─────
    .{ .path = "src/io/dns_cares.zig", .decl = "TestDnsServer", .symbol = "linux.recvfrom", .reason = "inline unit test DNS responder helper" },
    .{ .path = "src/io/dns_cares.zig", .decl = "TestDnsServer", .symbol = "linux.sendto", .reason = "inline unit test DNS responder helper" },
    .{ .path = "src/io/real_io.zig", .decl = "mainThreadSleeps", .symbol = "posix.read", .reason = "inline unit test helper reading /proc/<pid>/stat" },
    .{ .path = "src/io/real_io.zig", .decl = "expectWaitSurvivesSignal", .symbol = "posix.read", .reason = "inline unit test helper driving forked child socketpair" },
    .{ .path = "src/io/real_io.zig", .decl = "expectWaitSurvivesSignal", .symbol = "posix.write", .reason = "inline unit test helper driving forked child socketpair" },
    .{ .path = "src/io/real_io.zig", .decl = "expectChildPanic", .symbol = "posix.read", .reason = "inline unit test helper reading forked child stderr pipe" },
    .{ .path = "src/rpc/server.zig", .decl = "pollServerUntilReadable", .symbol = "thread.sleep", .reason = "inline unit test helper polling ApiServer" },
    .{ .path = "src/storage/move_job.zig", .decl = "expectEventLoopEventuallyState", .symbol = "thread.sleep", .reason = "inline unit test helper polling MoveJob state" },
};

const TokenRange = struct {
    first: Ast.TokenIndex,
    last: Ast.TokenIndex,
};

const Hit = struct {
    path: []const u8,
    line: usize,
    column: usize,
    decl: []const u8,
    symbol: []const u8,
};

fn isForbiddenIoFn(name: []const u8) bool {
    for (forbidden_io_fns) |item| {
        if (std.mem.eql(u8, name, item)) return true;
    }
    return false;
}

/// Extract a dot-separated field-access chain (e.g. `std.os.linux.pread64` or
/// `@import("posix_compat").pread`) into `out`, returning the slice in left-to-right order.
fn extractChain(tree: *const Ast, start: Ast.Node.Index, out: [][]const u8) ?[]const []const u8 {
    var count: usize = 0;
    var cur = start;
    while (tree.nodeTag(cur) == .field_access) {
        if (count >= out.len) return null;
        const data = tree.nodeData(cur).node_and_token;
        out[count] = tree.tokenSlice(data[1]);
        count += 1;
        cur = data[0];
    }
    if (count == 0 or count >= out.len) return null;

    switch (tree.nodeTag(cur)) {
        .identifier => {
            out[count] = tree.tokenSlice(tree.nodeMainToken(cur));
            count += 1;
        },
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
            if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(cur)), "@import")) return null;
            var param_buf: [2]Ast.Node.Index = undefined;
            const params = tree.builtinCallParams(&param_buf, cur) orelse return null;
            if (params.len != 1 or tree.nodeTag(params[0]) != .string_literal) return null;
            const raw = tree.tokenSlice(tree.nodeMainToken(params[0]));
            if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"') return null;
            out[count] = raw[1 .. raw.len - 1];
            count += 1;
        },
        else => return null,
    }

    std.mem.reverse([]const u8, out[0..count]);
    return out[0..count];
}

fn classifyCall(parts: []const []const u8) ?[]const u8 {
    if (parts.len < 2) return null;
    const fn_name = parts[parts.len - 1];

    // Blocking sleeps: `thread.sleep`, `Thread.sleep`, `std.Thread.sleep`, `@import("thread_compat").sleep`.
    if (std.mem.eql(u8, fn_name, "sleep")) {
        if (parts.len == 2 and (std.mem.eql(u8, parts[0], "thread") or
            std.mem.eql(u8, parts[0], "Thread") or
            std.mem.eql(u8, parts[0], "thread_compat")))
        {
            return "thread.sleep";
        }
        if (parts.len == 3 and std.mem.eql(u8, parts[0], "std") and std.mem.eql(u8, parts[1], "Thread")) {
            return "thread.sleep";
        }
        return null;
    }

    if (!isForbiddenIoFn(fn_name)) return null;

    if (parts.len == 2) {
        if (std.mem.eql(u8, parts[0], "posix") or std.mem.eql(u8, parts[0], "posix_compat")) return "posix";
        if (std.mem.eql(u8, parts[0], "linux")) return "linux";
        if (std.mem.eql(u8, parts[0], "os")) return "os";
    } else if (parts.len == 3) {
        if (std.mem.eql(u8, parts[0], "std") and std.mem.eql(u8, parts[1], "posix")) return "posix";
        if (std.mem.eql(u8, parts[0], "os") and std.mem.eql(u8, parts[1], "linux")) return "linux";
    } else if (parts.len == 4) {
        if (std.mem.eql(u8, parts[0], "std") and std.mem.eql(u8, parts[1], "os") and std.mem.eql(u8, parts[2], "linux")) return "linux";
    }
    return null;
}

fn classifyTypePath(parts: []const []const u8) ?[]const u8 {
    if (parts.len == 3 and std.mem.eql(u8, parts[0], "std")) {
        if (std.mem.eql(u8, parts[1], "net") and std.mem.eql(u8, parts[2], "Stream")) return "std.net.Stream";
        if (std.mem.eql(u8, parts[1], "fs") and std.mem.eql(u8, parts[2], "File")) return "std.fs.File";
    }
    return null;
}

fn isInsideAny(ranges: []const TokenRange, tok: Ast.TokenIndex) bool {
    for (ranges) |r| {
        if (tok >= r.first and tok <= r.last) return true;
    }
    return false;
}

fn rootDeclName(tree: *const Ast, tok: Ast.TokenIndex) []const u8 {
    var fn_buf: [1]Ast.Node.Index = undefined;
    for (tree.rootDecls()) |decl| {
        const first = tree.firstToken(decl);
        const last = tree.lastToken(decl);
        if (tok < first or tok > last) continue;
        if (tree.fullFnProto(&fn_buf, decl)) |proto| {
            if (proto.name_token) |name_tok| return tree.tokenSlice(name_tok);
        }
        if (tree.fullVarDecl(decl)) |var_decl| {
            return tree.tokenSlice(var_decl.ast.mut_token + 1);
        }
        return "<decl>";
    }
    return "<root>";
}

fn scanSource(allocator: std.mem.Allocator, path: []const u8, source: [:0]const u8, hits: *std.ArrayList(Hit)) !void {
    var tree = try Ast.parse(allocator, source, .{ .mode = .zig });
    defer tree.deinit(allocator);
    if (tree.errors.len > 0) return error.ParseError;

    // Collect token ranges of every `test` declaration (top-level or nested).
    var test_ranges: std.ArrayList(TokenRange) = .empty;
    defer test_ranges.deinit(allocator);

    const node_count = tree.nodes.len;
    for (0..node_count) |raw| {
        const idx: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        if (tree.nodeTag(idx) == .test_decl) {
            try test_ranges.append(allocator, .{
                .first = tree.firstToken(idx),
                .last = tree.lastToken(idx),
            });
        }
    }

    var call_buf: [1]Ast.Node.Index = undefined;
    var parts_buf: [8][]const u8 = undefined;

    for (0..node_count) |raw| {
        const idx: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        const main_tok = tree.nodeMainToken(idx);
        if (isInsideAny(test_ranges.items, main_tok)) continue;

        if (tree.fullCall(&call_buf, idx)) |call| {
            if (extractChain(&tree, call.ast.fn_expr, &parts_buf)) |parts| {
                if (classifyCall(parts)) |prefix| {
                    const symbol = if (std.mem.eql(u8, prefix, "thread.sleep"))
                        try allocator.dupe(u8, prefix)
                    else
                        try std.fmt.allocPrint(allocator, "{s}.{s}", .{ prefix, parts[parts.len - 1] });
                    const tok = tree.firstToken(call.ast.fn_expr);
                    const loc = tree.tokenLocation(0, tok);
                    try hits.append(allocator, .{
                        .path = try allocator.dupe(u8, path),
                        .line = loc.line + 1,
                        .column = loc.column + 1,
                        .decl = try allocator.dupe(u8, rootDeclName(&tree, tok)),
                        .symbol = symbol,
                    });
                }
            }
        } else if (tree.nodeTag(idx) == .field_access) {
            if (extractChain(&tree, idx, &parts_buf)) |parts| {
                if (classifyTypePath(parts)) |sym| {
                    const tok = tree.firstToken(idx);
                    const loc = tree.tokenLocation(0, tok);
                    try hits.append(allocator, .{
                        .path = try allocator.dupe(u8, path),
                        .line = loc.line + 1,
                        .column = loc.column + 1,
                        .decl = try allocator.dupe(u8, rootDeclName(&tree, tok)),
                        .symbol = try allocator.dupe(u8, sym),
                    });
                }
            }
        }
    }
}

fn collectDir(allocator: std.mem.Allocator, dir_path: []const u8, out: *std.ArrayList([]const u8)) !void {
    var dir = try fs.cwd().openDir(dir_path, .{ .iterate = true });
    defer dir.close();
    var it = dir.iterate();
    while (try it.next()) |entry| {
        const joined = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_path, entry.name });
        switch (entry.kind) {
            .directory => try collectDir(allocator, joined, out),
            .file => {
                if (!std.mem.endsWith(u8, entry.name, ".zig")) continue;
                if (std.mem.endsWith(u8, entry.name, "_test.zig")) continue;
                try out.append(allocator, joined);
            },
            else => {},
        }
    }
}

fn collectFiles(allocator: std.mem.Allocator, out: *std.ArrayList([]const u8)) !void {
    for (daemon_files) |file| {
        try out.append(allocator, try allocator.dupe(u8, file));
    }
    for (daemon_dirs) |dir_path| {
        try collectDir(allocator, dir_path, out);
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
}

const EvalResult = struct {
    violations: usize = 0,
    stale: usize = 0,
};

fn evaluateHits(hits: []const Hit, entries: []const AllowEntry, report: bool) !EvalResult {
    var counts: [allowlist.len + 4]usize = @splat(0);
    std.debug.assert(entries.len <= counts.len);
    var res: EvalResult = .{};

    for (hits) |hit| {
        var allowed = false;
        for (entries, 0..) |entry, i| {
            if (!std.mem.eql(u8, entry.path, hit.path)) continue;
            if (!std.mem.eql(u8, entry.symbol, hit.symbol)) continue;
            if (entry.decl) |decl| if (!std.mem.eql(u8, decl, hit.decl)) continue;
            counts[i] += 1;
            allowed = true;
            break;
        }
        if (!allowed) {
            res.violations += 1;
            if (report) {
                printReport(
                    "io_uring policy violation: {s}:{d}:{d} in `{s}` uses forbidden `{s}`\n",
                    .{ hit.path, hit.line, hit.column, hit.decl, hit.symbol },
                );
            }
        }
    }

    for (entries, 0..) |entry, i| {
        if (counts[i] == 0) {
            res.stale += 1;
            if (report) {
                printReport(
                    "io_uring policy stale allowlist entry: {s} ({s}) `{s}` matched 0 times\n",
                    .{ entry.path, entry.decl orelse "*", entry.symbol },
                );
            }
        }
    }
    return res;
}

test "io_uring policy AST checker catches blocking calls outside test blocks and ignores test blocks" {
    // Guarantee `src/io/hasher.zig` and `src/io/hash_messages.zig` stay 100% unallowlisted.
    inline for (allowlist) |entry| {
        try testing.expect(!std.mem.eql(u8, entry.path, "src/io/hasher.zig"));
        try testing.expect(!std.mem.eql(u8, entry.path, "src/io/hash_messages.zig"));
    }

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bad_snippet: [:0]const u8 =
        \\const posix = @import("posix_compat");
        \\const std = @import("std");
        \\const thread = @import("thread_compat");
        \\
        \\fn badReader(fd: i32, buf: []u8) !usize {
        \\    _ = std.fs.File;
        \\    _ = std.net.Stream;
        \\    thread.sleep(1);
        \\    _ = std.os.linux.recvfrom(fd, buf.ptr, buf.len, 0, null, null);
        \\    _ = try @import("posix_compat").pread(fd, buf, 0);
        \\    return posix.pread(fd, buf, 0);
        \\}
    ;
    var bad_hits: std.ArrayList(Hit) = .empty;
    try scanSource(a, "synthetic.zig", bad_snippet, &bad_hits);
    try testing.expectEqual(@as(usize, 6), bad_hits.items.len);
    try testing.expectEqualStrings("std.fs.File", bad_hits.items[0].symbol);
    try testing.expectEqualStrings("badReader", bad_hits.items[0].decl);
    try testing.expectEqualStrings("std.net.Stream", bad_hits.items[1].symbol);
    try testing.expectEqualStrings("thread.sleep", bad_hits.items[2].symbol);
    try testing.expectEqualStrings("linux.recvfrom", bad_hits.items[3].symbol);
    try testing.expectEqualStrings("posix.pread", bad_hits.items[4].symbol);
    try testing.expectEqualStrings("posix.pread", bad_hits.items[5].symbol);

    // Unallowlisted hits fail, and an allowlist entry with 0 matches is reported stale.
    const synth_allow = [_]AllowEntry{
        .{ .path = "synthetic.zig", .decl = "badReader", .symbol = "posix.pread", .reason = "test" },
        .{ .path = "synthetic.zig", .decl = "nonexistent", .symbol = "posix.write", .reason = "stale" },
    };
    const eval = try evaluateHits(bad_hits.items, &synth_allow, false);
    try testing.expectEqual(@as(usize, 4), eval.violations);
    try testing.expectEqual(@as(usize, 1), eval.stale);

    const test_only_snippet: [:0]const u8 =
        \\const posix = @import("posix_compat");
        \\const std = @import("std");
        \\const thread = @import("thread_compat");
        \\
        \\pub const Holder = struct {
        \\    pub fn goodCode() void {}
        \\    test "nested test block is also ignored" {
        \\        var buf: [4]u8 = undefined;
        \\        _ = posix.pread(0, &buf, 0) catch 0;
        \\    }
        \\};
        \\
        \\test "inline unit tests may use blocking posix helpers" {
        \\    var buf: [4]u8 = undefined;
        \\    _ = posix.pread(0, &buf, 0) catch 0;
        \\    _ = std.os.linux.recvfrom(0, &buf, 4, 0, null, null);
        \\    _ = std.net.Stream;
        \\    _ = std.fs.File;
        \\    thread.sleep(1);
        \\}
    ;
    var test_hits: std.ArrayList(Hit) = .empty;
    try scanSource(a, "synthetic_ok.zig", test_only_snippet, &test_hits);
    try testing.expectEqual(@as(usize, 0), test_hits.items.len);
}

test "io_uring policy: daemon core files have no unallowlisted blocking I/O" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var files: std.ArrayList([]const u8) = .empty;
    try collectFiles(a, &files);
    try testing.expect(files.items.len > 50);

    var hits: std.ArrayList(Hit) = .empty;
    for (files.items) |path| {
        const raw = try fs.cwd().readFileAlloc(a, path, 16 * 1024 * 1024);
        const source = try a.dupeSentinel(u8, raw, 0);
        try scanSource(a, path, source, &hits);
    }

    const eval = try evaluateHits(hits.items, &allowlist, true);
    try testing.expectEqual(@as(usize, 0), eval.violations);
    try testing.expectEqual(@as(usize, 0), eval.stale);
}
