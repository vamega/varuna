//! Static AST-based `io_uring` policy gate for daemon core modules.
//!
//! Uses Zig's own `std.zig.Ast` parser to scan every non-test `.zig` file under
//! the daemon directories, skipping `test "..." { ... }` subtrees (`.test_decl`)
//! and `*_test.zig` files. Resolves lexically scoped `const` aliases (both module
//! aliases like `const p = std.posix; p.pread(...)` and function/type aliases
//! like `const pr = posix.pread; pr(...)` or `const f = std.fs; f.File`) and
//! scopes every allowlist exemption to its exact enclosing function declaration.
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
    /// Exact enclosing function declaration path (e.g. `MainLoopOf.tick`,
    /// `EpollPosixIO.connect`, `notify`). Every exemption is pinned to a
    /// specific function so adding blocking I/O to any other method in the
    /// same struct/file immediately fails the check.
    decl: []const u8,
    symbol: []const u8,
    reason: []const u8,
};

const allowlist = [_]AllowEntry{
    // ── Alternate non-io_uring IO backends (documented in AGENTS.md) ────────
    .{ .path = "src/io/epoll_mmap_io.zig", .decl = "EpollMmapIO.tick", .symbol = "posix.read", .reason = "epoll fallback backend: drain non-blocking wakeup eventfd" },
    .{ .path = "src/io/epoll_mmap_io.zig", .decl = "EpollMmapIO.connect", .symbol = "posix.connect", .reason = "epoll fallback backend: non-blocking socket connect" },
    .{ .path = "src/io/epoll_mmap_io.zig", .decl = "doRecvmsg", .symbol = "linux.recvmsg", .reason = "epoll fallback backend: non-blocking readiness-driven recvmsg" },
    .{ .path = "src/io/epoll_mmap_io.zig", .decl = "doSendmsg", .symbol = "linux.sendmsg", .reason = "epoll fallback backend: non-blocking readiness-driven sendmsg" },
    .{ .path = "src/io/epoll_mmap_io.zig", .decl = "doAccept", .symbol = "posix.accept", .reason = "epoll fallback backend: non-blocking readiness-driven accept" },

    .{ .path = "src/io/epoll_posix_io.zig", .decl = "EpollPosixIO.tick", .symbol = "posix.read", .reason = "epoll fallback backend: drain non-blocking wakeup eventfd" },
    .{ .path = "src/io/epoll_posix_io.zig", .decl = "EpollPosixIO.connect", .symbol = "posix.connect", .reason = "epoll fallback backend: non-blocking socket connect" },
    .{ .path = "src/io/epoll_posix_io.zig", .decl = "doRecvmsg", .symbol = "linux.recvmsg", .reason = "epoll fallback backend: non-blocking readiness-driven recvmsg" },
    .{ .path = "src/io/epoll_posix_io.zig", .decl = "doSendmsg", .symbol = "linux.sendmsg", .reason = "epoll fallback backend: non-blocking readiness-driven sendmsg" },
    .{ .path = "src/io/epoll_posix_io.zig", .decl = "doAccept", .symbol = "posix.accept", .reason = "epoll fallback backend: non-blocking readiness-driven accept" },

    .{ .path = "src/io/kqueue_mmap_io.zig", .decl = "KqueueMmapIO.connect", .symbol = "posix.connect", .reason = "macOS kqueue dev backend: non-blocking socket connect" },
    .{ .path = "src/io/kqueue_mmap_io.zig", .decl = "KqueueMmapIO.tryAccept", .symbol = "posix.accept", .reason = "macOS kqueue dev backend: non-blocking socket accept" },

    .{ .path = "src/io/kqueue_posix_io.zig", .decl = "KqueuePosixIO.connect", .symbol = "posix.connect", .reason = "macOS kqueue dev backend: non-blocking socket connect" },
    .{ .path = "src/io/kqueue_posix_io.zig", .decl = "KqueuePosixIO.tryAccept", .symbol = "posix.accept", .reason = "macOS kqueue dev backend: non-blocking socket accept" },

    .{ .path = "src/io/posix_file_pool.zig", .decl = "BlockingOpPool.workerFn", .symbol = "thread.sleep", .reason = "test-only `builtin.is_test` worker hold hook in non-io_uring file pool" },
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
    .{ .path = "src/io/wakeup.zig", .decl = "Wakeup.notify", .symbol = "posix.write", .reason = "wake event loop via non-blocking eventfd" },
    .{ .path = "src/io/dns_threadpool.zig", .decl = "signalCompletion", .symbol = "posix.write", .reason = "wake event loop via eventfd from DNS worker thread" },
    .{ .path = "src/io/http_executor.zig", .decl = "HttpExecutorOf.dnsPollComplete", .symbol = "posix.read", .reason = "drain non-blocking DNS completion eventfd" },
    .{ .path = "src/tracker/udp_executor.zig", .decl = "UdpTrackerExecutorOf.udpDnsPollComplete", .symbol = "posix.read", .reason = "drain non-blocking DNS completion eventfd" },

    // ── One-shot sd_notify (documented exception in AGENTS.md) ──────────────
    .{ .path = "src/daemon/systemd.zig", .decl = "notify", .symbol = "posix.connect", .reason = "one-shot AF_UNIX sd_notify connect (READY=1 / STOPPING=1)" },
    .{ .path = "src/daemon/systemd.zig", .decl = "notify", .symbol = "posix.write", .reason = "one-shot AF_UNIX sd_notify write (READY=1 / STOPPING=1)" },

    // ── Pre-existing documented daemon idle & standalone tool/compat helpers ─
    .{ .path = "src/daemon/main_loop.zig", .decl = "MainLoopOf.tick", .symbol = "thread.sleep", .reason = "idle backoff sleep only when zero ring I/O and no log output exist" },
    .{ .path = "src/crypto/mse.zig", .decl = "sendAll", .symbol = "posix.write", .reason = "synchronous MSE helper for standalone tools/tests (daemon uses async peer_steps)" },
    .{ .path = "src/crypto/mse.zig", .decl = "recvExact", .symbol = "posix.read", .reason = "synchronous MSE helper for standalone tools/tests (daemon uses async peer_steps)" },
    .{ .path = "src/crypto/mse.zig", .decl = "handshakeResponder", .symbol = "posix.read", .reason = "synchronous MSE helper for standalone tools/tests (daemon uses async peer_steps)" },
    .{ .path = "src/net/peer_wire.zig", .decl = "sendAll", .symbol = "posix.write", .reason = "synchronous peer-wire framing helper for standalone tools/tests (daemon uses io/protocol)" },
    .{ .path = "src/net/peer_wire.zig", .decl = "recvExact", .symbol = "posix.read", .reason = "synchronous peer-wire framing helper for standalone tools/tests (daemon uses io/protocol)" },
    .{ .path = "src/net/std_net_compat.zig", .decl = "tcpConnectToAddress", .symbol = "posix.connect", .reason = "stdlib net compatibility shim used by varuna-ctl/varuna-tui/tests" },

    // ── Narrowly scoped inline test helpers outside `.test_decl` blocks ─────
    .{ .path = "src/io/dns_cares.zig", .decl = "TestDnsServer.answerOne", .symbol = "linux.recvfrom", .reason = "inline unit test DNS responder helper" },
    .{ .path = "src/io/dns_cares.zig", .decl = "TestDnsServer.answerOne", .symbol = "linux.sendto", .reason = "inline unit test DNS responder helper" },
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

const Scope = struct {
    first: Ast.TokenIndex,
    last: Ast.TokenIndex,
    is_container: bool,
};

const NamedDecl = struct {
    first: Ast.TokenIndex,
    last: Ast.TokenIndex,
    name: []const u8,
};

const Binding = struct {
    name: []const u8,
    vis_first: Ast.TokenIndex,
    vis_last: Ast.TokenIndex,
    decl_first: Ast.TokenIndex,
    decl_last: Ast.TokenIndex,
    /// `null` means the identifier is shadowed by a non-alias local/var/param.
    rhs: ?[]const []const u8,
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

fn isContainerTag(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .container_decl,
        .container_decl_trailing,
        .container_decl_two,
        .container_decl_two_trailing,
        .container_decl_arg,
        .container_decl_arg_trailing,
        .tagged_union,
        .tagged_union_trailing,
        .tagged_union_two,
        .tagged_union_two_trailing,
        .tagged_union_enum_tag,
        .tagged_union_enum_tag_trailing,
        => true,
        else => false,
    };
}

fn isBlockTag(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .block,
        .block_semicolon,
        .block_two,
        .block_two_semicolon,
        => true,
        else => false,
    };
}

/// Extract an identifier / field-access / `@import("...")` chain into `out`
/// in left-to-right order. Supports single identifiers (`pr`), field chains
/// (`std.os.linux.pread64`), `@import("posix_compat").pread`, and trivial
/// wrappers (`&posix.pread`, `pr.*`, `(posix.pread)`).
fn extractRawChain(allocator: std.mem.Allocator, tree: *const Ast, start: Ast.Node.Index, out: [][]const u8) !?[]const []const u8 {
    var count: usize = 0;
    var cur = start;
    while (true) {
        switch (tree.nodeTag(cur)) {
            .grouped_expression => cur = tree.nodeData(cur).node_and_token[0],
            .address_of, .deref => cur = tree.nodeData(cur).node,
            .field_access => {
                if (count >= out.len) return null;
                const data = tree.nodeData(cur).node_and_token;
                out[count] = tree.tokenSlice(data[1]);
                count += 1;
                cur = data[0];
            },
            .identifier => {
                if (count >= out.len) return null;
                out[count] = tree.tokenSlice(tree.nodeMainToken(cur));
                count += 1;
                break;
            },
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
                if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(cur)), "@import")) return null;
                var param_buf: [2]Ast.Node.Index = undefined;
                const params = tree.builtinCallParams(&param_buf, cur) orelse return null;
                if (params.len != 1 or tree.nodeTag(params[0]) != .string_literal) return null;
                const raw = tree.tokenSlice(tree.nodeMainToken(params[0]));
                if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"') return null;
                if (count >= out.len) return null;
                out[count] = try std.fmt.allocPrint(allocator, "@import:{s}", .{raw[1 .. raw.len - 1]});
                count += 1;
                break;
            },
            else => return null,
        }
    }
    if (count == 0) return null;
    std.mem.reverse([]const u8, out[0..count]);
    return out[0..count];
}

fn findInnermostBinding(bindings: []const Binding, name: []const u8, tok: Ast.TokenIndex) ?*const Binding {
    var best: ?*const Binding = null;
    var best_span: usize = std.math.maxInt(usize);
    for (bindings) |*b| {
        if (!std.mem.eql(u8, b.name, name)) continue;
        if (tok < b.vis_first or tok > b.vis_last) continue;
        // Never resolve a binding against its own initializer.
        if (tok >= b.decl_first and tok <= b.decl_last) continue;
        const span = b.vis_last - b.vis_first;
        if (best == null or span < best_span or (span == best_span and b.decl_first > best.?.decl_first)) {
            best = b;
            best_span = span;
        }
    }
    return best;
}

/// Resolve chained lexically-scoped `const` aliases at token `tok`.
/// Returns `null` if the root identifier is shadowed by a non-alias local/var/param.
fn resolveChain(
    raw: []const []const u8,
    tok: Ast.TokenIndex,
    bindings: []const Binding,
    buf_a: [][]const u8,
    buf_b: [][]const u8,
) ?[]const []const u8 {
    if (raw.len == 0 or raw.len > buf_a.len) return null;
    @memcpy(buf_a[0..raw.len], raw);
    var cur: []const []const u8 = buf_a[0..raw.len];
    var use_b = true;

    for (0..8) |_| {
        if (std.mem.startsWith(u8, cur[0], "@import:")) break;
        const binding = findInnermostBinding(bindings, cur[0], tok) orelse break;
        const rhs = binding.rhs orelse return null;
        if (rhs.len + cur.len - 1 > buf_a.len) break;
        const dst = if (use_b) buf_b else buf_a;
        @memcpy(dst[0..rhs.len], rhs);
        @memcpy(dst[rhs.len .. rhs.len + cur.len - 1], cur[1..]);
        cur = dst[0 .. rhs.len + cur.len - 1];
        use_b = !use_b;
    }
    return cur;
}

fn isStdRoot(s: []const u8) bool {
    return std.mem.eql(u8, s, "std") or std.mem.eql(u8, s, "@import:std");
}

fn isPosixRoot(s: []const u8) bool {
    return std.mem.eql(u8, s, "posix") or
        std.mem.eql(u8, s, "posix_compat") or
        std.mem.eql(u8, s, "@import:posix_compat");
}

fn isThreadRoot(s: []const u8) bool {
    return std.mem.eql(u8, s, "thread") or
        std.mem.eql(u8, s, "Thread") or
        std.mem.eql(u8, s, "thread_compat") or
        std.mem.eql(u8, s, "@import:thread_compat");
}

fn classifyCall(parts: []const []const u8) ?[]const u8 {
    if (parts.len < 2) return null;
    const fn_name = parts[parts.len - 1];

    if (std.mem.eql(u8, fn_name, "sleep")) {
        if (parts.len == 2 and isThreadRoot(parts[0])) return "thread.sleep";
        if (parts.len == 3 and isStdRoot(parts[0]) and std.mem.eql(u8, parts[1], "Thread")) return "thread.sleep";
        return null;
    }

    if (!isForbiddenIoFn(fn_name)) return null;

    if (parts.len == 2) {
        if (isPosixRoot(parts[0])) return "posix";
        if (std.mem.eql(u8, parts[0], "linux")) return "linux";
        if (std.mem.eql(u8, parts[0], "os")) return "os";
    } else if (parts.len == 3) {
        if (isStdRoot(parts[0]) and std.mem.eql(u8, parts[1], "posix")) return "posix";
        if (std.mem.eql(u8, parts[0], "os") and std.mem.eql(u8, parts[1], "linux")) return "linux";
        if (isStdRoot(parts[0]) and std.mem.eql(u8, parts[1], "os")) return "os";
    } else if (parts.len == 4) {
        if (isStdRoot(parts[0]) and std.mem.eql(u8, parts[1], "os") and std.mem.eql(u8, parts[2], "linux")) return "linux";
    }
    return null;
}

fn classifyTypePath(parts: []const []const u8) ?[]const u8 {
    if (parts.len == 3 and isStdRoot(parts[0])) {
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

fn findInnermostScope(scopes: []const Scope, first: Ast.TokenIndex, last: Ast.TokenIndex) ?Scope {
    var best: ?Scope = null;
    var best_span: usize = std.math.maxInt(usize);
    for (scopes) |s| {
        if (s.first > first or s.last < last) continue;
        if (s.first == first and s.last == last) continue;
        const span = s.last - s.first;
        if (best == null or span < best_span) {
            best = s;
            best_span = span;
        }
    }
    return best;
}

fn enclosingDeclPath(
    allocator: std.mem.Allocator,
    tree: *const Ast,
    named_decls: []const NamedDecl,
    tok: Ast.TokenIndex,
) ![]const u8 {
    var enclosing: std.ArrayList(NamedDecl) = .empty;
    defer enclosing.deinit(allocator);
    for (named_decls) |d| {
        if (tok >= d.first and tok <= d.last) {
            try enclosing.append(allocator, d);
        }
    }
    if (enclosing.items.len == 0) {
        // Fallback to top-level `const` decl name (e.g. `const F = std.fs.File;`).
        for (tree.rootDecls()) |decl| {
            const first = tree.firstToken(decl);
            const last = tree.lastToken(decl);
            if (tok < first or tok > last) continue;
            if (tree.fullVarDecl(decl)) |vd| {
                return try allocator.dupe(u8, tree.tokenSlice(vd.ast.mut_token + 1));
            }
        }
        return try allocator.dupe(u8, "<root>");
    }

    // Sort outermost -> innermost (wider token span first).
    std.mem.sort(NamedDecl, enclosing.items, {}, struct {
        fn lessThan(_: void, a: NamedDecl, b: NamedDecl) bool {
            const span_a = a.last - a.first;
            const span_b = b.last - b.first;
            if (span_a != span_b) return span_a > span_b;
            return a.first < b.first;
        }
    }.lessThan);

    var out: std.ArrayList(u8) = .empty;
    for (enclosing.items, 0..) |d, i| {
        if (i > 0) try out.append(allocator, '.');
        try out.appendSlice(allocator, d.name);
    }
    return try out.toOwnedSlice(allocator);
}

fn scanSource(allocator: std.mem.Allocator, path: []const u8, source: [:0]const u8, hits: *std.ArrayList(Hit)) !void {
    var tree = try Ast.parse(allocator, source, .{ .mode = .zig });
    defer tree.deinit(allocator);
    if (tree.errors.len > 0) return error.ParseError;

    // Pass 1: collect `.test_decl` ranges, lexical scopes, and named function/container decls.
    var test_ranges: std.ArrayList(TokenRange) = .empty;
    defer test_ranges.deinit(allocator);
    var scopes: std.ArrayList(Scope) = .empty;
    defer scopes.deinit(allocator);
    var named_decls: std.ArrayList(NamedDecl) = .empty;
    defer named_decls.deinit(allocator);

    const last_file_tok: Ast.TokenIndex = if (tree.tokens.len > 0) @intCast(tree.tokens.len - 1) else 0;
    try scopes.append(allocator, .{ .first = 0, .last = last_file_tok, .is_container = true });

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

    var fn_buf: [1]Ast.Node.Index = undefined;
    for (0..node_count) |raw| {
        const idx: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        const tag = tree.nodeTag(idx);
        if (tag == .root or tag == .test_decl) continue;
        const main_tok = tree.nodeMainToken(idx);
        if (isInsideAny(test_ranges.items, main_tok)) continue;

        if (isContainerTag(tag)) {
            try scopes.append(allocator, .{
                .first = tree.firstToken(idx),
                .last = tree.lastToken(idx),
                .is_container = true,
            });
        } else if (isBlockTag(tag) or tag == .fn_decl) {
            try scopes.append(allocator, .{
                .first = tree.firstToken(idx),
                .last = tree.lastToken(idx),
                .is_container = false,
            });
        }

        if (tag == .fn_decl) {
            if (tree.fullFnProto(&fn_buf, idx)) |proto| {
                if (proto.name_token) |name_tok| {
                    try named_decls.append(allocator, .{
                        .first = tree.firstToken(idx),
                        .last = tree.lastToken(idx),
                        .name = tree.tokenSlice(name_tok),
                    });
                }
            }
        } else if (tree.fullVarDecl(idx)) |vd| {
            if (vd.ast.init_node.unwrap()) |init_node| {
                if (isContainerTag(tree.nodeTag(init_node))) {
                    try named_decls.append(allocator, .{
                        .first = tree.firstToken(idx),
                        .last = tree.lastToken(idx),
                        .name = tree.tokenSlice(vd.ast.mut_token + 1),
                    });
                }
            }
        }
    }

    // Pass 2: collect lexically scoped `const` aliases and shadowing locals/params.
    var bindings: std.ArrayList(Binding) = .empty;
    defer bindings.deinit(allocator);
    var tmp_parts: [16][]const u8 = undefined;

    for (0..node_count) |raw| {
        const idx: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        const tag = tree.nodeTag(idx);
        if (tag == .root or tag == .test_decl) continue;
        const main_tok = tree.nodeMainToken(idx);
        if (isInsideAny(test_ranges.items, main_tok)) continue;

        if (tag == .fn_decl) {
            if (tree.fullFnProto(&fn_buf, idx)) |proto| {
                const fn_first = tree.firstToken(idx);
                const fn_last = tree.lastToken(idx);
                var it = proto.iterate(&tree);
                while (it.next()) |param| {
                    if (param.name_token) |name_tok| {
                        try bindings.append(allocator, .{
                            .name = tree.tokenSlice(name_tok),
                            .vis_first = fn_first,
                            .vis_last = fn_last,
                            .decl_first = name_tok,
                            .decl_last = name_tok,
                            .rhs = null,
                        });
                    }
                }
            }
        } else if (tree.fullVarDecl(idx)) |vd| {
            const name = tree.tokenSlice(vd.ast.mut_token + 1);
            const decl_first = tree.firstToken(idx);
            const decl_last = tree.lastToken(idx);
            const scope = findInnermostScope(scopes.items, decl_first, decl_last) orelse continue;
            const vis_first = if (scope.is_container) scope.first else decl_last + 1;
            const vis_last = scope.last;
            if (vis_first > vis_last) continue;

            const is_const = std.mem.eql(u8, tree.tokenSlice(vd.ast.mut_token), "const");
            var rhs: ?[]const []const u8 = null;
            if (is_const) {
                if (vd.ast.init_node.unwrap()) |init_node| {
                    if (try extractRawChain(allocator, &tree, init_node, &tmp_parts)) |chain| {
                        rhs = try allocator.dupe([]const u8, chain);
                    }
                }
            }
            try bindings.append(allocator, .{
                .name = name,
                .vis_first = vis_first,
                .vis_last = vis_last,
                .decl_first = decl_first,
                .decl_last = decl_last,
                .rhs = rhs,
            });
        }
    }

    // Pass 3: scan every non-test call and field-access/identifier expression.
    var call_buf: [1]Ast.Node.Index = undefined;
    var res_buf_a: [16][]const u8 = undefined;
    var res_buf_b: [16][]const u8 = undefined;

    for (0..node_count) |raw| {
        const idx: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        const tag = tree.nodeTag(idx);
        if (tag == .root or tag == .test_decl) continue;
        const main_tok = tree.nodeMainToken(idx);
        if (isInsideAny(test_ranges.items, main_tok)) continue;

        if (tree.fullCall(&call_buf, idx)) |call| {
            if (try extractRawChain(allocator, &tree, call.ast.fn_expr, &tmp_parts)) |raw_parts| {
                const tok = tree.firstToken(call.ast.fn_expr);
                if (resolveChain(raw_parts, tok, bindings.items, &res_buf_a, &res_buf_b)) |parts| {
                    if (classifyCall(parts)) |prefix| {
                        const symbol = if (std.mem.eql(u8, prefix, "thread.sleep"))
                            try allocator.dupe(u8, prefix)
                        else
                            try std.fmt.allocPrint(allocator, "{s}.{s}", .{ prefix, parts[parts.len - 1] });
                        const loc = tree.tokenLocation(0, tok);
                        try hits.append(allocator, .{
                            .path = try allocator.dupe(u8, path),
                            .line = loc.line + 1,
                            .column = loc.column + 1,
                            .decl = try enclosingDeclPath(allocator, &tree, named_decls.items, tok),
                            .symbol = symbol,
                        });
                    }
                }
            }
        } else if (tag == .field_access or tag == .identifier) {
            if (try extractRawChain(allocator, &tree, idx, &tmp_parts)) |raw_parts| {
                const tok = tree.firstToken(idx);
                if (resolveChain(raw_parts, tok, bindings.items, &res_buf_a, &res_buf_b)) |parts| {
                    if (classifyTypePath(parts)) |sym| {
                        const loc = tree.tokenLocation(0, tok);
                        try hits.append(allocator, .{
                            .path = try allocator.dupe(u8, path),
                            .line = loc.line + 1,
                            .column = loc.column + 1,
                            .decl = try enclosingDeclPath(allocator, &tree, named_decls.items, tok),
                            .symbol = try allocator.dupe(u8, sym),
                        });
                    }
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
    var counts: [allowlist.len + 8]usize = @splat(0);
    std.debug.assert(entries.len <= counts.len);
    var res: EvalResult = .{};

    for (hits) |hit| {
        var allowed = false;
        for (entries, 0..) |entry, i| {
            if (!std.mem.eql(u8, entry.path, hit.path)) continue;
            if (!std.mem.eql(u8, entry.symbol, hit.symbol)) continue;
            if (!std.mem.eql(u8, entry.decl, hit.decl)) continue;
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
                    "io_uring policy stale allowlist entry: {s} (`{s}`) `{s}` matched 0 times\n",
                    .{ entry.path, entry.decl, entry.symbol },
                );
            }
        }
    }
    return res;
}

test "io_uring policy AST checker catches direct calls, alias bypasses, and wrong-method calls while ignoring test blocks" {
    // Guarantee `src/io/hasher.zig` and `src/io/hash_messages.zig` stay 100% unallowlisted.
    inline for (allowlist) |entry| {
        try testing.expect(!std.mem.eql(u8, entry.path, "src/io/hasher.zig"));
        try testing.expect(!std.mem.eql(u8, entry.path, "src/io/hash_messages.zig"));
    }

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Direct calls & blocking types outside test blocks.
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

    // 2. Alias bypass attempts: module aliases, chained aliases, function aliases,
    //    address/deref aliases, import aliases, and aliased std.fs.File / std.Thread.sleep.
    const alias_snippet: [:0]const u8 =
        \\const s = @import("std");
        \\const p = s.posix;
        \\const pc = @import("posix_compat");
        \\const o = s.os;
        \\const l = o.linux;
        \\const pr = p.pread;
        \\const pr_ptr = &pc.read;
        \\const f = s.fs;
        \\
        \\fn aliasedBad(fd: i32, buf: []u8) !void {
        \\    const sl = s.Thread.sleep;
        \\    _ = f.File;
        \\    sl(1);
        \\    _ = try p.pread(fd, buf, 0);
        \\    _ = try pr(fd, buf, 0);
        \\    _ = try pr_ptr.*(fd, buf);
        \\    _ = l.pread64(fd, buf.ptr, buf.len, 0);
        \\}
    ;
    var alias_hits: std.ArrayList(Hit) = .empty;
    try scanSource(a, "alias.zig", alias_snippet, &alias_hits);
    try testing.expectEqual(@as(usize, 6), alias_hits.items.len);
    try testing.expectEqualStrings("std.fs.File", alias_hits.items[0].symbol);
    try testing.expectEqualStrings("aliasedBad", alias_hits.items[0].decl);
    try testing.expectEqualStrings("thread.sleep", alias_hits.items[1].symbol);
    try testing.expectEqualStrings("posix.pread", alias_hits.items[2].symbol);
    try testing.expectEqualStrings("posix.pread", alias_hits.items[3].symbol);
    try testing.expectEqualStrings("posix.read", alias_hits.items[4].symbol);
    try testing.expectEqualStrings("linux.pread64", alias_hits.items[5].symbol);

    // 3. Function-level scoping: allowlisting `Widget.allowedMethod` does NOT
    //    exempt `Widget.sneakyMethod` in the same struct! Also check stale entries.
    const method_snippet: [:0]const u8 =
        \\const posix = @import("posix_compat");
        \\pub const Widget = struct {
        \\    pub fn allowedMethod(fd: i32, buf: []u8) !usize {
        \\        return posix.read(fd, buf);
        \\    }
        \\    pub fn sneakyMethod(fd: i32, buf: []u8) !usize {
        \\        return posix.read(fd, buf);
        \\    }
        \\    pub fn shadowOk(posix: anytype) void {
        \\        posix.write();
        \\    }
        \\};
    ;
    var method_hits: std.ArrayList(Hit) = .empty;
    try scanSource(a, "widget.zig", method_snippet, &method_hits);
    try testing.expectEqual(@as(usize, 2), method_hits.items.len);
    try testing.expectEqualStrings("Widget.allowedMethod", method_hits.items[0].decl);
    try testing.expectEqualStrings("Widget.sneakyMethod", method_hits.items[1].decl);

    const widget_allow = [_]AllowEntry{
        .{ .path = "widget.zig", .decl = "Widget.allowedMethod", .symbol = "posix.read", .reason = "allowed" },
        .{ .path = "widget.zig", .decl = "Widget.neverMatched", .symbol = "posix.write", .reason = "stale" },
    };
    const eval = try evaluateHits(method_hits.items, &widget_allow, false);
    try testing.expectEqual(@as(usize, 1), eval.violations); // sneakyMethod caught!
    try testing.expectEqual(@as(usize, 1), eval.stale); // neverMatched flagged stale!

    // 4. Test blocks (top-level and nested) are ignored.
    const test_only_snippet: [:0]const u8 =
        \\const posix = @import("posix_compat");
        \\const std = @import("std");
        \\const thread = @import("thread_compat");
        \\
        \\pub const Holder = struct {
        \\    pub fn goodCode() void {}
        \\    test "nested test block is also ignored" {
        \\        var buf: [4]u8 = undefined;
        \\        const pr = posix.pread;
        \\        _ = pr(0, &buf, 0) catch 0;
        \\    }
        \\};
        \\
        \\test "inline unit tests may use blocking posix helpers" {
        \\    var buf: [4]u8 = undefined;
        \\    const p = std.posix;
        \\    _ = p.pread(0, &buf, 0) catch 0;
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
