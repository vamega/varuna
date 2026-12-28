//! A web seed gives a torrent of many small files, and nothing is asked of it
//! at full speed again and again when it fails.

const std = @import("std");
const printReport = @import("logging").report;
const testing = std.testing;
const varuna = @import("varuna");
const once = @import("received_once_test.zig");
const Download = once.Download;
const File = once.File;
const Bitfield = varuna.bitfield.Bitfield;

/// The files that peers and trackers see most: some are empty, and some have
/// padding after them.
fn smallFiles(files: []File, largest: u32, seed: u64) void {
    var rng: std.Random.DefaultPrng = .init(seed);
    const random = rng.random();
    for (files, 0..) |*f, i| {
        const padding = i > 0 and !files[i - 1].padding and random.uintLessThan(u32, 8) == 0;
        f.* = .{ .size = if (random.uintLessThan(u32, 8) == 0) 0 else random.intRangeAtMost(u32, 1, largest), .padding = padding };
    }
    files[0] = .{ .size = largest };
}

test "a web seed alone gives a torrent of many small files" {
    const Case = struct { files: usize, largest: u32, piece_size: u32, max_request: u32 = 16 * 1024 * 1024 };
    for ([_]Case{
        // Hundreds of files in one piece.
        .{ .files = 700, .largest = 200, .piece_size = 1024 * 1024 },
        .{ .files = 700, .largest = 200, .piece_size = 32 * 1024 },
        .{ .files = 700, .largest = 200, .piece_size = 32 * 1024, .max_request = 1 },
        // Few files in each piece, but many in a run of them.
        .{ .files = 300, .largest = 4000, .piece_size = 4096 },
    }, 0..) |case, i| {
        errdefer printReport("{}\n", .{case});
        const files = try testing.allocator.alloc(File, case.files);
        defer testing.allocator.free(files);
        smallFiles(files, case.largest, i);
        var d: Download = undefined;
        try d.initFiles(case.piece_size, files, &.{});
        defer d.deinit();
        d.el.web_seed_max_request_bytes = case.max_request;
        try d.finish();
        try testing.expectEqual(0, d.webSeed().failed_requests);
        // They stay open from one file to the next, and there are few.
        try testing.expect(d.server.conns.items.len <= varuna.net.web_seed.max_parallel_requests_per_seed);
    }
}

test "a web seed gives a v2 torrent of many small files" {
    var sizes: [200]u32 = undefined;
    for (&sizes, 0..) |*size, i| size.* = @intCast(1 + i * 37 % 1000);
    var d: Download = undefined;
    try d.initV2(16 * 1024, &sizes);
    defer d.deinit();
    try d.finish();
    try testing.expectEqual(0, d.webSeed().failed_requests);
}

test "skipped files come from a web seed only where they share a piece" {
    var files: [400]File = undefined;
    smallFiles(&files, 200, 1);
    var d: Download = undefined;
    try d.initFiles(2048, &files, &.{});
    defer d.deinit();
    // Only the files of one piece in the middle are wanted.
    var wanted = try Bitfield.init(testing.allocator, d.session.pieceCount());
    const piece = d.session.pieceCount() / 2;
    try wanted.set(piece);
    d.tracker.setWanted(wanted);
    try d.passes(1_000);
    try testing.expectEqual(1, d.tracker.completedCount());
    try testing.expectEqual(1, d.tracker.complete.count);
    try testing.expect(d.server.requests >= 10);
    try testing.expectEqual(d.session.layout.pieceSpanCount(piece), d.server.requests);
}

test "a web seed gives a file whose URL is long" {
    // Three 255-byte components encode to 2,295 bytes, beyond the HTTP
    // executor URL limit while fitting the native path limit.
    const name: [255]u8 = @splat(0xe4);
    var d: Download = undefined;
    try d.initFiles(1024, &.{ .{ .size = 1500 }, .{ .size = 100 } }, &@as([3][]const u8, @splat(&name)));
    defer d.deinit();

    const manager = d.el.getTorrentContext(d.tid).?.web_seed_manager.?;
    const url = try manager.buildFileUrl(testing.allocator, 0, 0);
    defer testing.allocator.free(url);
    try testing.expect(url.len > 2048);

    try d.finish();
}

test "a web seed that lacks a file gives the others" {
    var files: [100]File = @splat(.{ .size = 1000 });
    files[99].size = 3000;
    var d: Download = undefined;
    // Each piece has the ends of two files, or three.
    try d.initFiles(1500, &files, &.{});
    defer d.deinit();
    d.el.web_seed_max_request_bytes = 10_000;
    d.server.lacks = &.{ 11, 50 };
    try d.passes(1_000);
    try testing.expect(d.webSeed().state != .disabled);
    // Pieces 7 and 33.
    try testing.expectEqual(d.tracker.piece_count - 2, d.tracker.complete.count);
    try testing.expectEqual(0, d.tracker.in_progress.count);
    // Nothing else is asked for, ever.
    const requests = d.server.requests;
    d.el.clock.advance(1_000);
    try d.passes(1_000);
    try testing.expectEqual(requests, d.server.requests);
    // The peer has the rest, and only that.
    try d.addPeer(.honest);
    try d.finish();
    try testing.expectEqual(requests, d.server.requests);
}

test "a web seed that has nothing is left alone" {
    var all: [100]usize = undefined;
    for (&all, 0..) |*n, i| n.* = i;
    for ([_]usize{ 1, 60 }) |file_count| {
        var files: [60]File = @splat(.{ .size = 1000 });
        var d: Download = undefined;
        try d.initFiles(500, files[0..file_count], &.{});
        defer d.deinit();
        d.server.lacks = &all;
        try d.passes(500);
        // Not all at once.
        try testing.expect(d.server.requests <= 15);
        for (0..20) |_| {
            d.el.clock.advance(400);
            try d.passes(200);
        }
        try testing.expectEqual(.disabled, d.webSeed().state);
        try testing.expect(d.server.requests >= file_count and d.server.requests <= file_count + 3);
        try testing.expectEqual(0, d.tracker.in_progress.count);
    }
}

test "files that a web seed has on a mirror are asked for there" {
    var files: [100]File = @splat(.{ .size = 1000 });
    const Case = struct { files: usize, piece_size: u32 = 1000, mirror: @FieldType(@FieldType(Download, "server"), "mirror"), lacks: ?usize = null, redirects: u32 };
    for ([_]Case{
        // Three requests go out before the first answer.
        .{ .files = 100, .mirror = .same_names, .redirects = 3 },
        .{ .files = 100, .mirror = .other_names, .redirects = 100 },
        // The parts of one file.
        .{ .files = 1, .piece_size = 10, .mirror = .same_names, .redirects = 3 },
        .{ .files = 1, .piece_size = 10, .mirror = .other_names, .redirects = 3 },
        // The mirror is not one for all files.
        .{ .files = 100, .mirror = .same_names, .lacks = 70, .redirects = 60 },
    }) |case| {
        errdefer printReport("{}\n", .{case});
        var d: Download = undefined;
        try d.initFiles(case.piece_size, files[0..case.files], &.{});
        defer d.deinit();
        d.el.web_seed_max_request_bytes = 50;
        d.server.mirror = case.mirror;
        d.server.mirror_lacks = case.lacks;
        for (0..5) |_| {
            try d.passes(500);
            d.el.clock.advance(10);
        }
        try d.finish();
        try testing.expect(d.server.redirects <= case.redirects);
        try testing.expect(d.webSeed().failed_requests <= @as(u32, if (case.lacks == null) 0 else 3));
    }
}

test "a web seed that sends only whole files gives those that are wanted whole" {
    // The last one needs many requests.
    var files: [21]File = @splat(.{ .size = 1000 });
    files[20].size = 4 * 1024 * 1024;
    var d: Download = undefined;
    try d.initFiles(20 * 1000, &files, &.{});
    defer d.deinit();
    d.el.web_seed_max_request_bytes = 100_000;
    d.server.ignores_range = true;
    try d.passes(100);
    // The large file is refused before all of it has come.
    try testing.expect(d.webSeed().failed_requests > 0);
    for (0..20) |_| {
        d.el.clock.advance(10);
        try d.passes(200);
    }
    try testing.expectEqual(1, d.tracker.complete.count);
    try testing.expect(d.tracker.complete.has(0));
    // Two tries with the large file, and then the small ones alone.
    try testing.expect(d.server.requests <= 3 * 20 + 8);
}

test "a web seed that ignores the range once is asked again" {
    var d: Download = undefined;
    try d.initFiles(10_000, &.{.{ .size = 100_000 }}, &.{});
    defer d.deinit();
    d.el.web_seed_max_request_bytes = 10_000;
    d.server.ignores_range = true;
    try d.passes(50);
    try testing.expectEqual(.backoff, d.webSeed().state);
    d.server.ignores_range = false;
    d.el.clock.advance(5);
    try d.finish();
    try testing.expectEqual(null, d.webSeed().has);
}

test "what a web seed fails to give comes from peers" {
    var files: [300]File = undefined;
    smallFiles(&files, 200, 2);
    // The simulated peer wants whole pieces.
    var total: u32 = 0;
    for (files[0..299]) |f| total += f.size;
    files[299] = .{ .size = 4096 - total % 4096 };
    var d: Download = undefined;
    try d.initFiles(4096, &files, &.{});
    defer d.deinit();
    d.server.refuses = true;
    const limit = 48 * 1024;
    try testing.expect(d.data.len > limit / 2);
    d.el.setGlobalDlLimit(limit);
    try d.passes(100);
    // What did not come does not count, nor what was not asked for.
    try testing.expectEqual(limit, d.el.allowance(d.tid, .download));
    d.el.setGlobalDlLimit(0);
    const seed = d.webSeed();
    try testing.expectEqual(.backoff, seed.state);
    // The requests that failed side by side were one failure.
    try testing.expectEqual(1, seed.consecutive_failures);
    // Each run has stopped at its first failure.
    try testing.expect(d.server.requests <= 9);
    try testing.expectEqual(0, d.tracker.in_progress.count);
    try d.addPeer(.honest);
    try d.finish();
}

test "a web seed with wrong bytes is asked less and less" {
    for ([_]usize{ 1, 40 }) |file_count| {
        const files = try testing.allocator.alloc(File, file_count);
        defer testing.allocator.free(files);
        @memset(files, .{ .size = 1000 });
        var d: Download = undefined;
        try d.initFiles(500, files, &.{});
        defer d.deinit();
        d.server.corrupts = true;
        try d.passes(1_000);
        const seed = d.webSeed();
        try testing.expectEqual(.backoff, seed.state);
        try testing.expectEqual(1, seed.consecutive_failures);
        const requests = d.server.requests;
        d.el.clock.advance(5);
        try d.passes(1_000);
        try testing.expectEqual(2, seed.consecutive_failures);
        try testing.expect(d.server.requests <= 2 * requests);
        // It may get better.
        d.server.corrupts = false;
        d.el.clock.advance(10);
        try d.finish();
        try testing.expectEqual(0, seed.consecutive_failures);
    }
}
