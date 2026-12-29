//! PieceStoreOf(SimIO) integration tests.
//!
//! Drives the parameterised piece store through SimIO so the
//! `fallocate` + `fsync` + `read` + `write` ops route through the IO
//! contract end-to-end. These tests force the second instantiation
//! (`PieceStoreOf(SimIO)`) through the typechecker and exercise the
//! happy-path (init creates files + sync flushes + writePiece submits
//! per-span writes + readPiece reconstructs piece data from
//! per-span reads) plus the fault-injected paths (fallocate ->
//! NoSpaceLeft, fsync -> InputOutput, write -> NoSpaceLeft, read ->
//! InputOutput) that the BUGGIFY harness will eventually wrap.
//!
//! PieceStore intentionally still uses real `fs.cwd().createFile`
//! to open the on-disk files — the tested surface is the *async*
//! pre-allocation + flush + per-piece I/O, not the file-open path.
//! Files end up zero-length under SimIO (no real kernel fallocate
//! fires); read content comes from `SimIO.setFileBytes`, which
//! sidesteps the simulator's "writes don't actually mutate disk"
//! decoupling for round-trip tests.

const std = @import("std");
const varuna = @import("varuna");
const fs = @import("fs_compat");
const posix = @import("posix_compat");
const confinement = varuna.storage.path_confinement;
const Session = varuna.torrent.session.Session;
const writer_mod = varuna.storage.writer;
const sim_io_mod = varuna.io.sim_io;
const SimIO = sim_io_mod.SimIO;
const LoanCheckingAllocator = varuna.io.kernel_loans.LoanCheckingAllocator;

const PieceStoreOfSim = writer_mod.PieceStoreOf(SimIO);

/// Minimal single-file v1 torrent (bencoded). 3-byte file, 4-byte
/// pieces => 1 piece (the BT spec lets the last piece be short).
const torrent_3byte_single =
    "d4:infod" ++
    "6:lengthi3e" ++
    "4:name3:abc" ++
    "12:piece lengthi4e" ++
    "6:pieces20:01234567890123456789" ++
    "ee";

/// Multi-file v1 torrent: alpha (3 bytes) + beta/gamma (7 bytes), 4-byte
/// pieces. Two open files at PieceStore.init, so two fallocate
/// completions must drain before init returns. Piece 0 spans both
/// files: alpha[0..3] (3 bytes) + beta/gamma[0..1] (1 byte) = 4 bytes.
const torrent_multifile =
    "d4:infod5:filesl" ++
    "d6:lengthi3e4:pathl5:alphaee" ++
    "d6:lengthi7e4:pathl4:beta5:gammaeee" ++
    "4:name4:root" ++
    "12:piece lengthi4e" ++
    "6:pieces60:abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ12345678ee";

/// 3-file v1 torrent: alpha (3 bytes) + beta (3 bytes) + gamma (3 bytes),
/// 9-byte piece length. Single piece spanning all three files (3 + 3 +
/// 3 = 9 bytes), so writePiece/readPiece submit three completions and
/// must drain all three before returning. Hash is a placeholder — these
/// tests don't exercise hash verification.
const torrent_3file =
    "d4:infod5:filesl" ++
    "d6:lengthi3e4:pathl5:alphaee" ++
    "d6:lengthi3e4:pathl4:betaee" ++
    "d6:lengthi3e4:pathl5:gammaeee" ++
    "4:name4:root" ++
    "12:piece lengthi9e" ++
    "6:pieces20:01234567890123456789" ++
    "ee";

test "PieceStoreOf(SimIO): confined files use SimIO device identity without host stat" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var io = try SimIO.init(allocator, .{});
    defer io.deinit();
    try confinement.run(.{}, &io, .{ .mkdirat = .{ .dir_fd = posix.AT.FDCWD, .path = "/data", .mode = 0o755 } });
    const roots = try confinement.Roots.init(allocator, &io, &.{"/data"});
    defer roots.deinit(allocator, &io);
    var session = try Session.load(allocator, torrent_3byte_single, "/data");
    defer session.deinit(allocator);
    session.roots = roots;
    const path = session.manifest.files[0].full_path;

    const StorageDevice = varuna.io.disk_failure.StorageDevice;
    for ([_]?u64{ 42, 0, null }) |expected| {
        var created = false;
        const fd = try confinement.createFile(roots, &io, path, &created);
        try io.setFileDevice(fd, expected);
        confinement.close(&io, fd);

        const expected_device: ?StorageDevice = if (expected) |dev| StorageDevice.single(dev) else null;
        var store = try PieceStoreOfSim.init(allocator, &session, &io);
        defer store.deinit();
        try std.testing.expectEqual(expected_device, store.file_devices[0]);

        var pooled = try PieceStoreOfSim.initPooled(allocator, &session, &io, null, false, 1);
        defer pooled.deinit();
        try std.testing.expectEqual(expected_device, pooled.file_devices[0]);
    }
}

test "PieceStoreOf(SimIO): storage devices preserve mergerfs backing and pool metadata" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const StorageDevice = varuna.io.disk_failure.StorageDevice;
    var io = try SimIO.init(allocator, .{});
    defer io.deinit();
    try confinement.run(.{}, &io, .{ .mkdirat = .{ .dir_fd = posix.AT.FDCWD, .path = "/data", .mode = 0o755 } });
    const roots = try confinement.Roots.init(allocator, &io, &.{"/data"});
    defer roots.deinit(allocator, &io);
    var session = try Session.load(allocator, torrent_3byte_single, "/data");
    defer session.deinit(allocator);
    session.roots = roots;
    const path = session.manifest.files[0].full_path;

    const cases = [_]struct { device: StorageDevice, mount_identity: u64 }{
        .{ .device = .{ .backing = 1, .mount = 100, .multi_device_pool = false }, .mount_identity = 100 },
        .{ .device = .{ .backing = 50, .mount = 50, .multi_device_pool = true }, .mount_identity = 50 },
    };
    for (cases) |case| {
        var created = false;
        const fd = try confinement.createFile(roots, &io, path, &created);
        try io.setFileStorageDevice(fd, case.device);
        confinement.close(&io, fd);

        var store = try PieceStoreOfSim.init(allocator, &session, &io);
        defer store.deinit();
        try std.testing.expectEqual(@as(?StorageDevice, case.device), store.file_devices[0]);

        var pooled = try PieceStoreOfSim.initPooled(allocator, &session, &io, null, false, 1);
        defer pooled.deinit();
        try std.testing.expectEqual(@as(?StorageDevice, case.device), pooled.file_devices[0]);
        // The inode-revalidation identity keeps the mount `st_dev`.
        try std.testing.expectEqual(case.mount_identity, pooled.identities[0].device);
    }
}

test "PieceStoreOf(SimIO): init + sync happy path" {
    const allocator = std.testing.allocator;

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const target_root = try fs.path.join(allocator, &.{
        ".zig-cache", "tmp", &tmp.sub_path, "download",
    });
    defer allocator.free(target_root);

    const session = try Session.load(allocator, torrent_multifile, target_root);
    defer session.deinit(allocator);

    var sim = try SimIO.init(allocator, .{ .seed = 0xfeedface });
    defer sim.deinit();

    var store = try PieceStoreOfSim.init(allocator, &session, &sim);
    defer store.deinit();

    // Both files must be open (no priorities filtered).
    try std.testing.expect(store.files.len == 2);

    // Sync drains two fsyncs through SimIO -> contract -> heap. With no
    // fault injection this completes in a single tick.
    try store.sync(&sim);
}

test "PieceStoreOf(SimIO): fallocate fault propagates from init" {
    const allocator = std.testing.allocator;

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const target_root = try fs.path.join(allocator, &.{
        ".zig-cache", "tmp", &tmp.sub_path, "download",
    });
    defer allocator.free(target_root);

    const session = try Session.load(allocator, torrent_3byte_single, target_root);
    defer session.deinit(allocator);

    var sim = try SimIO.init(allocator, .{
        .seed = 0xdeadbeef,
        .faults = .{ .fallocate_error_probability = 1.0 },
    });
    defer sim.deinit();

    // PieceStore.init should propagate error.NoSpaceLeft from the
    // SimIO-injected fault. The file gets created (createFile is
    // synchronous, ahead of the contract call) but the state machine
    // returns the error and the caller's errdefer cleans up.
    const result = PieceStoreOfSim.init(allocator, &session, &sim);
    try std.testing.expectError(error.NoSpaceLeft, result);
}

test "PieceStoreOf(SimIO): fsync fault propagates from sync" {
    const allocator = std.testing.allocator;

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const target_root = try fs.path.join(allocator, &.{
        ".zig-cache", "tmp", &tmp.sub_path, "download",
    });
    defer allocator.free(target_root);

    const session = try Session.load(allocator, torrent_3byte_single, target_root);
    defer session.deinit(allocator);

    // Build the store under a clean SimIO so init succeeds, then
    // flip the fault knob before invoking sync. (FaultConfig is on
    // sim.config — direct field write is cleaner than a fresh init.)
    var sim = try SimIO.init(allocator, .{ .seed = 0x12345678 });
    defer sim.deinit();

    var store = try PieceStoreOfSim.init(allocator, &session, &sim);
    defer store.deinit();

    sim.config.faults.fsync_error_probability = 1.0;

    try std.testing.expectError(error.InputOutput, store.sync(&sim));
}

test "PieceStoreOf(SimIO): init leaves its operations alone when the backend fails" {
    var loans: LoanCheckingAllocator = .{ .child = std.testing.allocator };
    const allocator = loans.allocator();

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const target_root = try fs.path.join(std.testing.allocator, &.{
        ".zig-cache", "tmp", &tmp.sub_path, "download",
    });
    defer std.testing.allocator.free(target_root);
    const session = try Session.load(std.testing.allocator, torrent_multifile, target_root);
    defer session.deinit(std.testing.allocator);

    var sim = try SimIO.init(std.testing.allocator, .{ .seed = 0x7ea5e });
    defer sim.deinit();

    // The backend still has both files, and the memory of both operations.
    const files_before = try openFileCount();
    sim.fail_all_ticks = true;
    try std.testing.expectError(error.InjectedTickFailure, PieceStoreOfSim.init(allocator, &session, &sim));
    try std.testing.expectEqual(2, sim.loans.items.len);
    try std.testing.expectEqual(files_before + 2, try openFileCount());
    try std.testing.expectError(error.FileNotFound, tmp.dir.access("download/root/alpha", .{}));
    // The last operation closes the files and frees the memory.
    sim.fail_all_ticks = false;
    while (sim.loans.items.len > 0) try sim.tick(1);
    try std.testing.expectEqual(files_before, try openFileCount());

    // Pooled identity checks only exist on Linux. Keep its injected failure
    // coverage there, and assert the documented unsupported path elsewhere.
    if (comptime @import("builtin").os.tag == .linux) {
        sim.fail_all_ticks = true;
        try std.testing.expectError(error.InjectedTickFailure, PieceStoreOfSim.initPooled(allocator, &session, &sim, null, false, 2));
        try std.testing.expectEqual(files_before + 2, try openFileCount());
        sim.fail_all_ticks = false;
        while (sim.loans.items.len > 0) try sim.tick(1);
        try std.testing.expectEqual(files_before, try openFileCount());
    } else {
        try std.testing.expectError(error.OperationNotSupported, PieceStoreOfSim.initPooled(allocator, &session, &sim, null, false, 2));
        try std.testing.expectEqual(files_before, try openFileCount());
        try std.testing.expectEqual(0, sim.loans.items.len);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access("download/root/alpha", .{}));
        try std.testing.expectError(error.FileNotFound, tmp.dir.access("download/root/beta/gamma", .{}));
    }

    // One failure is not the end of the backend.
    sim.fail_next_tick = true;
    var store = try PieceStoreOfSim.init(allocator, &session, &sim);
    store.deinit();
}

test "PieceStoreOf(SimIO): sync leaves its operations alone when the backend fails" {
    var loans: LoanCheckingAllocator = .{ .child = std.testing.allocator };
    const allocator = loans.allocator();

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const target_root = try fs.path.join(std.testing.allocator, &.{
        ".zig-cache", "tmp", &tmp.sub_path, "download",
    });
    defer std.testing.allocator.free(target_root);
    const session = try Session.load(std.testing.allocator, torrent_multifile, target_root);
    defer session.deinit(std.testing.allocator);

    var sim = try SimIO.init(std.testing.allocator, .{ .seed = 0x7ea5f });
    defer sim.deinit();
    const files_before = try openFileCount();
    {
        var store = try PieceStoreOfSim.init(allocator, &session, &sim);
        defer store.deinit();

        sim.fail_next_tick = true;
        try store.sync(&sim);

        // The files stay open while the store or an operation needs them.
        for (0..2) |_| {
            sim.fail_all_ticks = true;
            try std.testing.expectError(error.InjectedTickFailure, store.sync(&sim));
            try std.testing.expectEqual(2, sim.loans.items.len);
            sim.fail_all_ticks = false;
            while (sim.loans.items.len > 0) try sim.tick(1);
            try std.testing.expectEqual(files_before + 2, try openFileCount());
            for (store.files) |file| _ = try file.stat();
            try store.sync(&sim);
        }

        sim.fail_all_ticks = true;
        try std.testing.expectError(error.InjectedTickFailure, store.sync(&sim));
    }
    try std.testing.expectEqual(files_before + 2, try openFileCount());
    sim.fail_all_ticks = false;
    while (sim.loans.items.len > 0) try sim.tick(1);
    try std.testing.expectEqual(files_before, try openFileCount());
}

fn openFileCount() !usize {
    var dir = fs.openDirAbsolute("/dev/fd", .{ .iterate = true }) catch return error.SkipZigTest;
    defer dir.close();
    var count: usize = 0;
    var iter = dir.iterate();
    while (try iter.next()) |_| count += 1;
    return count;
}

test "PieceStoreOf(SimIO): do_not_download priority skips fallocate" {
    // A skipped file gets its length only.
    const allocator = std.testing.allocator;

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const target_root = try fs.path.join(allocator, &.{
        ".zig-cache", "tmp", &tmp.sub_path, "download",
    });
    defer allocator.free(target_root);

    const session = try Session.load(allocator, torrent_3byte_single, target_root);
    defer session.deinit(allocator);

    var sim = try SimIO.init(allocator, .{
        .seed = 0xfacefeed,
        .faults = .{ .fallocate_error_probability = 1.0 },
    });
    defer sim.deinit();

    const FilePriority = varuna.torrent.file_priority.FilePriority;
    const priorities = [_]FilePriority{.do_not_download};
    var store = try PieceStoreOfSim.initWithPriorities(
        allocator,
        &session,
        &sim,
        priorities[0..],
    );
    defer store.deinit();

    try std.testing.expectEqual(@as(usize, 1), store.files.len);
}

// ── writePiece / readPiece against the IO contract ────────

test "PieceStoreOf(SimIO): writePiece + readPiece across two spans" {
    // Round-trip: writePiece submits two SimIO writes (one per span);
    // readPiece submits two SimIO reads. Reads come back from
    // `SimIO.setFileBytes` registrations because SimIO writes don't
    // actually mutate disk content. The piece data assembled by
    // readPiece must match what writePiece accepted.
    const allocator = std.testing.allocator;

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const target_root = try fs.path.join(allocator, &.{
        ".zig-cache", "tmp", &tmp.sub_path, "download",
    });
    defer allocator.free(target_root);

    const session = try Session.load(allocator, torrent_multifile, target_root);
    defer session.deinit(allocator);

    var sim = try SimIO.init(allocator, .{ .seed = 0x10001 });
    defer sim.deinit();

    var store = try PieceStoreOfSim.init(allocator, &session, &sim);
    defer store.deinit();

    const plan = try varuna.storage.verify.planPieceVerification(allocator, &session, 0);
    defer plan.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), plan.spans.len);

    // Submit the writes; both SimIO completions must drain cleanly.
    try store.writePiece(&sim, plan.spans, "spam");

    // Register expected post-write content per file. Piece 0 spans
    // alpha[0..3] = "spa" and beta/gamma[0..1] = "m".
    try sim.setFileBytes(store.files[0].handle, "spa");
    try sim.setFileBytes(store.files[1].handle, "m");

    var piece_buffer: [4]u8 = undefined;
    try store.readPiece(&sim, plan.spans, piece_buffer[0..]);
    try std.testing.expectEqualStrings("spam", &piece_buffer);
}

test "PieceStoreOf(SimIO): writePiece propagates SimIO write fault" {
    // write_error_probability = 1.0 means every per-span write
    // completes with `error.NoSpaceLeft`. writePiece must surface the
    // first one and the pending counter must drain cleanly so the
    // call returns rather than wedging on tick().
    const allocator = std.testing.allocator;

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const target_root = try fs.path.join(allocator, &.{
        ".zig-cache", "tmp", &tmp.sub_path, "download",
    });
    defer allocator.free(target_root);

    const session = try Session.load(allocator, torrent_multifile, target_root);
    defer session.deinit(allocator);

    // Init under a clean SimIO so files open + fallocate succeed.
    var sim = try SimIO.init(allocator, .{ .seed = 0x20002 });
    defer sim.deinit();

    var store = try PieceStoreOfSim.init(allocator, &session, &sim);
    defer store.deinit();

    const plan = try varuna.storage.verify.planPieceVerification(allocator, &session, 0);
    defer plan.deinit(allocator);

    // Flip the fault knob after init so only the writePiece submissions
    // see the fault. (FaultConfig is on sim.config — direct field
    // write is cleaner than a fresh init.)
    sim.config.faults.write_error_probability = 1.0;

    try std.testing.expectError(error.NoSpaceLeft, store.writePiece(&sim, plan.spans, "spam"));
}

test "PieceStoreOf(SimIO): readPiece propagates SimIO read fault" {
    // Mirror of the write-fault test: read_error_probability = 1.0
    // makes every per-span read complete with `error.InputOutput`.
    // readPiece must surface the first one.
    const allocator = std.testing.allocator;

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const target_root = try fs.path.join(allocator, &.{
        ".zig-cache", "tmp", &tmp.sub_path, "download",
    });
    defer allocator.free(target_root);

    const session = try Session.load(allocator, torrent_multifile, target_root);
    defer session.deinit(allocator);

    var sim = try SimIO.init(allocator, .{ .seed = 0x30003 });
    defer sim.deinit();

    var store = try PieceStoreOfSim.init(allocator, &session, &sim);
    defer store.deinit();

    const plan = try varuna.storage.verify.planPieceVerification(allocator, &session, 0);
    defer plan.deinit(allocator);

    sim.config.faults.read_error_probability = 1.0;

    var piece_buffer: [4]u8 = undefined;
    try std.testing.expectError(error.InputOutput, store.readPiece(&sim, plan.spans, piece_buffer[0..]));
}

// ── truncate fallback path (filesystem-portability) ───────

test "PieceStoreOf(SimIO): fallocate OperationNotSupported triggers truncate fallback" {
    // When fallocate returns OperationNotSupported (tmpfs <5.10,
    // FAT32, certain FUSE FSes), PieceStore.init must fall back to
    // io.truncate so each file is still extended to its declared
    // length. With truncate succeeding, init must return cleanly.
    const allocator = std.testing.allocator;

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const target_root = try fs.path.join(allocator, &.{
        ".zig-cache", "tmp", &tmp.sub_path, "download",
    });
    defer allocator.free(target_root);

    const session = try Session.load(allocator, torrent_multifile, target_root);
    defer session.deinit(allocator);

    var sim = try SimIO.init(allocator, .{
        .seed = 0x7777,
        .faults = .{
            // 100% of fallocate calls deliver OperationNotSupported
            // → fallback fires for every file.
            .fallocate_unsupported_probability = 1.0,
            // Truncate succeeds (default 0.0).
        },
    });
    defer sim.deinit();

    var store = try PieceStoreOfSim.init(allocator, &session, &sim);
    defer store.deinit();

    // Both files should still be open; the fallback path doesn't
    // change file ownership, just the disk-extension primitive used.
    try std.testing.expect(store.files.len == 2);
}

test "PieceStoreOf(SimIO): truncate fault propagates from fallback path" {
    // Pair of fault knobs: fallocate forced to OperationNotSupported
    // (so the fallback runs), then truncate forced to InputOutput.
    // PieceStore.init must surface InputOutput, not silently succeed.
    const allocator = std.testing.allocator;

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const target_root = try fs.path.join(allocator, &.{
        ".zig-cache", "tmp", &tmp.sub_path, "download",
    });
    defer allocator.free(target_root);

    const session = try Session.load(allocator, torrent_3byte_single, target_root);
    defer session.deinit(allocator);

    var sim = try SimIO.init(allocator, .{
        .seed = 0xbadbad,
        .faults = .{
            .fallocate_unsupported_probability = 1.0,
            .truncate_error_probability = 1.0,
        },
    });
    defer sim.deinit();

    const result = PieceStoreOfSim.init(allocator, &session, &sim);
    try std.testing.expectError(error.InputOutput, result);
}

test "PieceStoreOf(SimIO): writePiece + readPiece across three spans" {
    // 3-file torrent forces a 3-span piece. Exercises the multi-
    // completion drain path with N > 2 (the existing happy-path test
    // covers N = 2). Confirms `pending` decrements correctly when
    // three completions land in sequence.
    const allocator = std.testing.allocator;

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const target_root = try fs.path.join(allocator, &.{
        ".zig-cache", "tmp", &tmp.sub_path, "download",
    });
    defer allocator.free(target_root);

    const session = try Session.load(allocator, torrent_3file, target_root);
    defer session.deinit(allocator);

    var sim = try SimIO.init(allocator, .{ .seed = 0x40004 });
    defer sim.deinit();

    var store = try PieceStoreOfSim.init(allocator, &session, &sim);
    defer store.deinit();
    try std.testing.expectEqual(@as(usize, 3), store.files.len);

    const plan = try varuna.storage.verify.planPieceVerification(allocator, &session, 0);
    defer plan.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), plan.spans.len);

    // Single piece of 9 bytes spanning alpha (3) + beta (3) + gamma (3).
    const piece_data: []const u8 = "ABCdef-XY"; // 9 bytes
    try store.writePiece(&sim, plan.spans, piece_data);

    try sim.setFileBytes(store.files[0].handle, "ABC");
    try sim.setFileBytes(store.files[1].handle, "def");
    try sim.setFileBytes(store.files[2].handle, "-XY");

    var piece_buffer: [9]u8 = undefined;
    try store.readPiece(&sim, plan.spans, piece_buffer[0..]);
    try std.testing.expectEqualStrings(piece_data, &piece_buffer);
}
