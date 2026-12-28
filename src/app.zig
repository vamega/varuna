const std = @import("std");
const io_backend = @import("io/backend.zig");
const runtime = @import("runtime/root.zig");
const torrent = @import("torrent/root.zig");
const version = @import("version.zig");
const importer = @import("tools/importer.zig");

const fs = @import("fs_compat");

/// With >log 2>&1 both streams share an offset. Positional writes would
/// overwrite warnings on stderr when the next startup message is flushed.
pub fn daemonOutput(output: std.Io.File, buffer: []u8) std.Io.File.Writer {
    return output.writerStreaming(std.Io.Threaded.global_single_threaded.io(), buffer);
}

pub fn writeStartupBanner(writer: *std.Io.Writer) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();

    const summary = runtime.probe.detectCurrent(arena.allocator()) catch |err| {
        try writer.print("varuna bootstrap\n", .{});
        try writer.print("minimum kernel: {}.{}\n", .{
            runtime.requirements.minimum_supported.major,
            runtime.requirements.minimum_supported.minor,
        });
        try writer.print("preferred kernel: {}.{}\n", .{
            runtime.requirements.preferred_supported.major,
            runtime.requirements.preferred_supported.minor,
        });
        try writer.print("kernel probe: unavailable ({s})\n", .{@errorName(err)});
        return;
    };

    try writeStartupBannerForSummary(writer, summary);
}

pub fn writeStartupBannerForSummary(
    writer: *std.Io.Writer,
    summary: runtime.probe.Summary,
) !void {
    try writer.print("varuna bootstrap\n", .{});
    try writer.print("minimum kernel: {}.{}\n", .{
        runtime.requirements.minimum_supported.major,
        runtime.requirements.minimum_supported.minor,
    });
    try writer.print("preferred kernel: {}.{}\n", .{
        runtime.requirements.preferred_supported.major,
        runtime.requirements.preferred_supported.minor,
    });

    try writer.print("current kernel: {s} ({s})\n", .{ summary.release, summary.machine });
    try writer.print("kernel support: {s}\n", .{@tagName(summary.support)});
    if (summary.is_wsl) {
        try writer.print("environment: wsl\n", .{});
    }
    try writer.print("io_uring: {s}\n", .{if (summary.io_uring_available) "available" else "unavailable"});
}

pub fn run(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    writer: *std.Io.Writer,
) !void {
    if (args.len <= 1) {
        try writeStartupBanner(writer);
        try writeUsage(writer);
        return;
    }

    if (std.mem.eql(u8, args[1], "--version") or std.mem.eql(u8, args[1], "-V")) {
        try writer.print("varuna-tools {s}\n", .{version.string});
        return;
    }

    if (std.mem.eql(u8, args[1], "inspect")) {
        if (args.len != 3) {
            return error.InvalidArguments;
        }
        try runInspect(allocator, args[2], writer);
        return;
    }

    if (std.mem.eql(u8, args[1], "verify")) {
        if (args.len < 4) {
            return error.InvalidArguments;
        }
        try runVerify(allocator, args[2], args[3], writer);
        return;
    }

    if (std.mem.eql(u8, args[1], "create")) {
        try runCreate(allocator, args[2..], writer);
        return;
    }

    if (std.mem.eql(u8, args[1], "import")) {
        try runImport(allocator, args[2..], writer);
        return;
    }

    return error.UnknownCommand;
}

fn runInspect(
    allocator: std.mem.Allocator,
    torrent_path: []const u8,
    writer: *std.Io.Writer,
) !void {
    const torrent_bytes = try fs.cwd().readFileAlloc(allocator, torrent_path, 16 * 1024 * 1024);
    defer allocator.free(torrent_bytes);

    const metainfo = try torrent.metainfo.parse(allocator, torrent_bytes);
    defer torrent.metainfo.freeMetainfo(allocator, metainfo);

    const info_hash_hex = std.fmt.bytesToHex(metainfo.info_hash, .lower);
    try writer.print("name={s}\n", .{metainfo.name});
    try writer.print("info_hash={s}\n", .{info_hash_hex[0..]});
    if (metainfo.info_hash_v2) |v2_hash| {
        const v2_hex = std.fmt.bytesToHex(v2_hash, .lower);
        try writer.print("info_hash_v2={s}\n", .{v2_hex[0..]});
    }
    try writer.print("version={s}\n", .{@tagName(metainfo.version)});
    try writer.print("announce={s}\n", .{metainfo.announce orelse ""});
    if (metainfo.announce_list.len > 0) {
        for (metainfo.announce_list) |tier| {
            for (tier) |url| try writer.print("announce_url={s}\n", .{url});
        }
    }
    if (metainfo.comment) |comment| {
        try writer.print("comment={s}\n", .{comment});
    }
    try writer.print("piece_length={}\n", .{metainfo.piece_length});
    try writer.print("pieces={}\n", .{try metainfo.pieceCount()});
    try writer.print("total_size={}\n", .{metainfo.totalSize()});
    try writer.print("mode={s}\n", .{if (metainfo.isMultiFile()) "multi-file" else "single-file"});
    if (metainfo.private) {
        try writer.print("private=yes\n", .{});
    }
    try writer.flush();
}

fn runCreate(
    allocator: std.mem.Allocator,
    sub_args: []const []const u8,
    writer: *std.Io.Writer,
) !void {
    var announce_url: ?[]const u8 = null;
    var output_path: ?[]const u8 = null;
    var piece_length: u32 = 0;
    var name: ?[]const u8 = null;
    var private = false;
    var web_seed: ?[]const u8 = null;
    var comment: ?[]const u8 = null;
    var source: ?[]const u8 = null;
    var input_path: ?[]const u8 = null;
    var threads: u32 = 0;
    var hybrid = false;
    var pad_files = false;

    var i: usize = 0;
    while (i < sub_args.len) : (i += 1) {
        const arg = sub_args[i];

        if (std.mem.eql(u8, arg, "-a") or std.mem.eql(u8, arg, "--announce")) {
            i += 1;
            if (i >= sub_args.len) return error.InvalidArguments;
            announce_url = sub_args[i];
        } else if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) {
            i += 1;
            if (i >= sub_args.len) return error.InvalidArguments;
            output_path = sub_args[i];
        } else if (std.mem.eql(u8, arg, "-l") or std.mem.eql(u8, arg, "--piece-length")) {
            i += 1;
            if (i >= sub_args.len) return error.InvalidArguments;
            piece_length = parsePieceLength(sub_args[i]) orelse return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "-n") or std.mem.eql(u8, arg, "--name")) {
            i += 1;
            if (i >= sub_args.len) return error.InvalidArguments;
            name = sub_args[i];
        } else if (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--private")) {
            private = true;
        } else if (std.mem.eql(u8, arg, "-w") or std.mem.eql(u8, arg, "--web-seed")) {
            i += 1;
            if (i >= sub_args.len) return error.InvalidArguments;
            web_seed = sub_args[i];
        } else if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--comment")) {
            i += 1;
            if (i >= sub_args.len) return error.InvalidArguments;
            comment = sub_args[i];
        } else if (std.mem.eql(u8, arg, "-s") or std.mem.eql(u8, arg, "--source")) {
            i += 1;
            if (i >= sub_args.len) return error.InvalidArguments;
            source = sub_args[i];
        } else if (std.mem.eql(u8, arg, "-t") or std.mem.eql(u8, arg, "--threads")) {
            i += 1;
            if (i >= sub_args.len) return error.InvalidArguments;
            threads = std.fmt.parseInt(u32, sub_args[i], 10) catch return error.InvalidArguments;
            if (threads == 0) return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--hybrid")) {
            hybrid = true;
        } else if (std.mem.eql(u8, arg, "--pad-files")) {
            pad_files = true;
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            input_path = arg;
        } else {
            return error.InvalidArguments;
        }
    }

    const file_path = input_path orelse return error.InvalidArguments;
    const announce = announce_url orelse return error.InvalidArguments;

    const options = torrent.create.CreateOptions{
        .announce_url = announce,
        .piece_length = piece_length,
        .name = name,
        .private = private,
        .comment = comment,
        .source = source,
        .web_seed = web_seed,
        .threads = threads,
        .hybrid = hybrid,
        .pad_files = pad_files,
    };

    const is_dir = blk: {
        var dir = fs.cwd().openDir(file_path, .{}) catch break :blk false;
        dir.close();
        break :blk true;
    };

    var hash_stats: torrent.create.HashStats = undefined;
    const torrent_bytes = if (is_dir)
        try torrent.create.createDirectory(allocator, file_path, options, &hash_stats)
    else
        try torrent.create.createSingleFile(allocator, file_path, options, &hash_stats);
    defer allocator.free(torrent_bytes);

    const dest = output_path orelse blk: {
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(allocator);
        try buf.appendSlice(allocator, fs.path.basename(file_path));
        try buf.appendSlice(allocator, ".torrent");
        const owned = try buf.toOwnedSlice(allocator);
        break :blk owned;
    };
    const should_free_dest = output_path == null;
    defer if (should_free_dest) allocator.free(dest);

    try fs.cwd().writeFile(.{ .sub_path = dest, .data = torrent_bytes });

    const info_hash_val = try torrent.info_hash.compute(torrent_bytes);
    const hex = std.fmt.bytesToHex(info_hash_val, .lower);
    try writer.print("created {s} ({} bytes), info_hash={s}\n", .{ dest, torrent_bytes.len, hex[0..] });

    if (hybrid) {
        const v2_hash = try torrent.info_hash.computeV2(torrent_bytes);
        const v2_hex = std.fmt.bytesToHex(v2_hash, .lower);
        try writer.print("info_hash_v2={s}\n", .{v2_hex[0..]});
    }

    // Print hashing speed
    if (hash_stats.elapsed_ns > 0) {
        const elapsed_ms = hash_stats.elapsed_ns / std.time.ns_per_ms;
        const elapsed_s_f: f64 = @as(f64, @floatFromInt(hash_stats.elapsed_ns)) / @as(f64, @floatFromInt(std.time.ns_per_s));
        const mb_f: f64 = @as(f64, @floatFromInt(hash_stats.total_bytes)) / (1024.0 * 1024.0);
        const speed_mb_s: f64 = if (elapsed_s_f > 0) mb_f / elapsed_s_f else 0;

        if (elapsed_ms >= 1000) {
            try writer.print("hashed {} pieces ({d:.0} MB) in {d:.2}s ({d:.0} MB/s, {} threads)\n", .{
                hash_stats.piece_count,
                mb_f,
                elapsed_s_f,
                speed_mb_s,
                hash_stats.thread_count,
            });
        } else {
            try writer.print("hashed {} pieces ({d:.0} MB) in {}ms ({d:.0} MB/s, {} threads)\n", .{
                hash_stats.piece_count,
                mb_f,
                elapsed_ms,
                speed_mb_s,
                hash_stats.thread_count,
            });
        }
    }

    try writer.flush();
}

/// Parse a piece length argument. Accepts either raw byte values (e.g. "262144")
/// or power-of-2 exponents (e.g. "18" for 2^18 = 262144). Values <= 24 are
/// treated as exponents; larger values as raw byte counts.
fn parsePieceLength(s: []const u8) ?u32 {
    const val = std.fmt.parseInt(u64, s, 10) catch return null;
    if (val == 0) return null;
    if (val <= 24) {
        // Treat as power of 2
        const shift: u5 = @intCast(val);
        return @as(u32, 1) << shift;
    }
    return std.math.cast(u32, val);
}

fn runVerify(
    allocator: std.mem.Allocator,
    torrent_path: []const u8,
    target_root: []const u8,
    writer: *std.Io.Writer,
) !void {
    const torrent_bytes = try fs.cwd().readFileAlloc(allocator, torrent_path, 16 * 1024 * 1024);
    defer allocator.free(torrent_bytes);

    const session = try torrent.session.Session.load(allocator, torrent_bytes, target_root);
    defer session.deinit(allocator);

    var verify_io = try io_backend.initWithCapacity(allocator, 16);
    defer verify_io.deinit();

    var store = try @import("storage/root.zig").writer.PieceStore.init(allocator, &session, &verify_io);
    defer store.deinit();

    var recheck = try @import("storage/root.zig").verify.recheckExistingData(allocator, &session, &store, &verify_io, null);
    defer recheck.deinit(allocator);

    const piece_count = session.pieceCount();
    const pct = if (piece_count > 0) (recheck.complete_pieces.count * 100) / piece_count else 0;

    try writer.print("name={s}\n", .{session.metainfo.name});
    try writer.print("pieces={}/{} ({}%)\n", .{ recheck.complete_pieces.count, piece_count, pct });
    try writer.print("complete={} bytes\n", .{recheck.bytes_complete});
    try writer.print("remaining={} bytes\n", .{session.totalSize() - recheck.bytes_complete});
    if (recheck.complete_pieces.count == piece_count) {
        try writer.print("status=complete\n", .{});
    } else {
        try writer.print("status=incomplete\n", .{});
    }
    try writer.flush();
}

fn optionValue(args: []const []const u8, index: *usize, arg: []const u8, name: []const u8) ![]const u8 {
    if (arg.len > name.len) {
        if (arg[name.len] != '=') return error.InvalidArguments;
        const value = arg[name.len + 1 ..];
        if (value.len == 0) return error.InvalidArguments;
        return value;
    }
    index.* += 1;
    if (index.* >= args.len) return error.InvalidArguments;
    const value = args[index.*];
    if (value.len == 0) return error.InvalidArguments;
    return value;
}

fn runImport(
    allocator: std.mem.Allocator,
    sub_args: []const []const u8,
    writer: *std.Io.Writer,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var from: importer.From = .auto;
    var format: importer.Format = .human;
    var resume_db: ?[]const u8 = null;
    var limit: ?usize = null;
    var apply_mode = false;
    var start_state: importer.StartState = .stopped;
    var include_incomplete = false;
    var batch_size: usize = 64;
    var atomic = false;
    var source_dir: ?[]const u8 = null;
    var path_maps: std.ArrayList(importer.PathMap) = .empty;

    var i: usize = 0;
    while (i < sub_args.len) : (i += 1) {
        const arg = sub_args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            try importer.writeUsage(writer);
            return;
        }
        if (std.mem.eql(u8, arg, "--apply")) {
            apply_mode = true;
        } else if (std.mem.eql(u8, arg, "--include-incomplete")) {
            include_incomplete = true;
        } else if (std.mem.eql(u8, arg, "--atomic")) {
            atomic = true;
        } else if (std.mem.eql(u8, arg, "--start-state") or std.mem.startsWith(u8, arg, "--start-state=")) {
            const value = try optionValue(sub_args, &i, arg, "--start-state");
            start_state = if (std.mem.eql(u8, value, "stopped"))
                .stopped
            else if (std.mem.eql(u8, value, "preserve"))
                .preserve
            else
                return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--batch-size") or std.mem.startsWith(u8, arg, "--batch-size=")) {
            batch_size = std.fmt.parseInt(usize, try optionValue(sub_args, &i, arg, "--batch-size"), 10) catch return error.InvalidArguments;
            if (batch_size == 0) return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--from") or std.mem.startsWith(u8, arg, "--from=")) {
            const value = try optionValue(sub_args, &i, arg, "--from");
            from = if (std.mem.eql(u8, value, "auto"))
                .auto
            else if (std.mem.eql(u8, value, "qbittorrent"))
                .qbittorrent
            else if (std.mem.eql(u8, value, "rtorrent"))
                .rtorrent
            else
                return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--path-map") or std.mem.startsWith(u8, arg, "--path-map=")) {
            const value = try optionValue(sub_args, &i, arg, "--path-map");
            const eq = std.mem.indexOfScalar(u8, value, '=') orelse return error.InvalidArguments;
            if (eq == 0 or eq + 1 >= value.len) return error.InvalidArguments;
            try path_maps.append(arena, .{ .from = value[0..eq], .to = value[eq + 1 ..] });
        } else if (std.mem.eql(u8, arg, "--resume-db") or std.mem.startsWith(u8, arg, "--resume-db=")) {
            resume_db = try optionValue(sub_args, &i, arg, "--resume-db");
        } else if (std.mem.eql(u8, arg, "--format") or std.mem.startsWith(u8, arg, "--format=")) {
            const value = try optionValue(sub_args, &i, arg, "--format");
            format = if (std.mem.eql(u8, value, "human"))
                .human
            else if (std.mem.eql(u8, value, "json"))
                .json
            else
                return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--limit") or std.mem.startsWith(u8, arg, "--limit=")) {
            const value = try optionValue(sub_args, &i, arg, "--limit");
            limit = std.fmt.parseInt(usize, value, 10) catch return error.InvalidArguments;
        } else if (arg.len > 0 and arg[0] == '-') {
            return error.InvalidArguments;
        } else if (source_dir == null) {
            source_dir = arg;
        } else {
            return error.InvalidArguments;
        }
    }

    const dir = source_dir orelse return error.InvalidArguments;
    if (apply_mode and resume_db == null) {
        try writer.writeAll("error: --apply requires explicit --resume-db <path>\n");
        return error.ResumeDbRequired;
    }
    var report = try importer.inspect(arena, .{
        .source_dir = dir,
        .from = from,
        .path_maps = path_maps.items,
        .resume_db = if (apply_mode) null else resume_db,
        .format = format,
        .limit = limit,
        .apply = apply_mode,
        .start_state = start_state,
        .include_incomplete = include_incomplete,
        .batch_size = batch_size,
        .atomic = atomic,
    });
    if (apply_mode) try importer.apply(arena, &report, .{
        .source_dir = dir,
        .from = from,
        .path_maps = path_maps.items,
        .resume_db = resume_db,
        .format = format,
        .limit = limit,
        .apply = true,
        .start_state = start_state,
        .include_incomplete = include_incomplete,
        .batch_size = batch_size,
        .atomic = atomic,
    });
    switch (format) {
        .human => try importer.writeHuman(report, writer),
        .json => try importer.writeJson(report, writer),
    }
}

fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        "usage:\n" ++
            "  varuna-tools -V, --version   show the version\n" ++
            "\n" ++
            "  varuna-tools create [options] <input-path>\n" ++
            "    -a, --announce <url>      Tracker announce URL (required)\n" ++
            "    -o, --output <file>       Output .torrent file (default: <name>.torrent)\n" ++
            "    -l, --piece-length <n>    Piece length in bytes or power of 2 (default: auto)\n" ++
            "    -n, --name <name>         Torrent name (default: basename of input)\n" ++
            "    -p, --private             Mark as private torrent\n" ++
            "    -w, --web-seed <url>      BEP 19 web seed URL\n" ++
            "    -c, --comment <text>      Comment field\n" ++
            "    -s, --source <text>       Source field (private tracker identification)\n" ++
            "    --hybrid                  Create a hybrid v1+v2 torrent (BEP 52)\n" ++
            "    --pad-files               Start each file at a piece, with padding files (BEP 47).\n" ++
            "                              --hybrid does this too\n" ++
            "\n" ++
            "  varuna-tools inspect <torrent-file>\n" ++
            "  varuna-tools verify <torrent-file> <target-root>\n" ++
            "  varuna-tools import [options] <source-dir>\n" ++
            "    --from <auto|qbittorrent|rtorrent>  Source format (default: auto)\n" ++
            "    --path-map <old>=<new>             Prefix-translate save paths (repeatable)\n" ++
            "    --resume-db <path>                 Dry-run check or explicit --apply target\n" ++
            "    --apply                            Apply offline into explicit --resume-db\n" ++
            "    --start-state <stopped|preserve>   Initial run state (default: stopped)\n" ++
            "    --include-incomplete               Import missing/size-mismatch as stopped\n" ++
            "    --batch-size <n>                   Torrents per transaction (default: 64)\n" ++
            "    --atomic                           One transaction for the whole import\n" ++
            "    --format <human|json>              Output format (default: human)\n" ++
            "    --limit <n>                        Inspect at most n torrents\n" ++
            "    -h, --help                         Show import help\n" ++
            "\n" ++
            "For downloading and seeding, use the varuna daemon with varuna-ctl.\n",
    );
}

test "redirected startup output preserves warnings written between flushes" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const log = try tmp.dir.createFile(io, "log", .{});
    defer log.close(io);
    var buffer: [64]u8 = undefined;
    var out = daemonOutput(log, &buffer);
    try out.interface.writeAll("starting\n");
    try out.interface.flush();
    try log.writeStreamingAll(io, "DNS warning\n");
    try out.interface.writeAll("ready\n");
    try out.interface.flush();
    var contents: [64]u8 = undefined;
    try std.testing.expectEqualStrings("starting\nDNS warning\nready\n", try tmp.dir.readFile(io, "log", &contents));
}

test "startup banner mentions kernel floors" {
    var allocating = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer allocating.deinit();
    try writeStartupBanner(&allocating.writer);
    const items = allocating.writer.buffered();

    try std.testing.expect(std.mem.indexOf(u8, items, "6.6") != null);
    try std.testing.expect(std.mem.indexOf(u8, items, "6.8") != null);
}

test "varuna-tools --version prints the canonical version" {
    for ([_][]const u8{ "--version", "-V" }) |flag| {
        var allocating = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer allocating.deinit();
        try run(std.testing.allocator, &.{ "varuna-tools", flag }, &allocating.writer);
        try std.testing.expectEqualStrings("varuna-tools 0.1.0\n", allocating.writer.buffered());
    }
}

test "usage shows offline commands only" {
    var allocating = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer allocating.deinit();
    try run(std.testing.allocator, &.{"varuna-tools"}, &allocating.writer);
    const items = allocating.writer.buffered();

    try std.testing.expect(std.mem.indexOf(u8, items, "inspect") != null);
    try std.testing.expect(std.mem.indexOf(u8, items, "verify") != null);
    try std.testing.expect(std.mem.indexOf(u8, items, "create") != null);
    try std.testing.expect(std.mem.indexOf(u8, items, "import") != null);
    // download and seed should NOT appear
    try std.testing.expect(std.mem.indexOf(u8, items, "download <torrent") == null);
    try std.testing.expect(std.mem.indexOf(u8, items, "seed <torrent") == null);
}
