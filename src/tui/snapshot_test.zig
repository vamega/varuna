//! Whole screens against files in tests/tui/snapshots, and rules that hold for
//! every screen. To accept new screens: TUI_ACCEPT=1 zig build test-tui
const std = @import("std");
const printReport = @import("logging").report;
const api = @import("api.zig");
const fixture = @import("fixture.zig");
const grid = @import("grid.zig");
const session = @import("session.zig");
const Session = session.Session;

const testing = std.testing;
const io = testing.io;
const dir = "tests/tui/snapshots";

const Case = struct {
    name: []const u8,
    cols: u16 = 120,
    rows: u16 = 36,
    keys: []const u8 = "",
    options: session.Options = .{},
};

const cases = [_]Case{
    .{ .name = "main-120x36" },
    .{ .name = "main-200x50", .cols = 200, .rows = 50 },
    .{ .name = "main-80x24", .cols = 80, .rows = 24 },
    .{ .name = "main-50x12", .cols = 50, .rows = 12 },
    .{ .name = "main-24x6", .cols = 24, .rows = 6 },
    .{ .name = "main-15x3", .cols = 15, .rows = 3 },
    .{ .name = "main-256-colours", .options = .{ .theme = .{ .depth = .indexed } } },
    .{ .name = "main-no-colour", .options = .{ .theme = .{ .depth = .mono } } },
    .{ .name = "sidebar-80x24", .cols = 80, .rows = 24, .keys = "1 j j" },
    .{ .name = "filter-category", .keys = "1 G k k k" },
    .{ .name = "search", .keys = "/ \"linux iso\"" },
    .{ .name = "search-nothing", .keys = "/ \"zzz9\" enter" },
    .{ .name = "sort-down", .keys = "s s s s" },
    .{ .name = "marked", .keys = "m m j m" },
    .{ .name = "files", .keys = "] 3 j j" },
    .{ .name = "trackers", .keys = "] ] 3 j" },
    .{ .name = "tracker-add", .cols = 80, .rows = 24, .keys = "] ] 3 a" },
    .{ .name = "tracker-edit", .cols = 80, .rows = 24, .keys = "] ] 3 j e" },
    .{ .name = "tracker-remove", .cols = 80, .rows = 24, .keys = "] ] 3 j delete" },
    .{ .name = "peers", .keys = "[ 3" },
    .{ .name = "help", .keys = "?" },
    .{ .name = "help-60x14", .cols = 60, .rows = 14, .keys = "? j j j" },
    .{ .name = "add", .keys = "a \"magnet:?xt=urn:btih:0123456789012345678901234567890123456789&dn=long+name\" tab tab \"linux\"" },
    .{ .name = "remove-keep", .keys = "d" },
    .{ .name = "remove-delete", .keys = "m m d j" },
    .{ .name = "remove-50x12", .cols = 50, .rows = 12, .keys = "d j" },
    .{ .name = "remove-preview", .keys = "d j", .options = .{ .daemon = .{ .delete_preview_body = fixture.preview_shared } } },
    .{ .name = "warnings-badge", .options = .{ .daemon = .{ .warnings_body = fixture.sample_warnings } } },
    .{ .name = "warnings-overlay", .keys = "W", .options = .{ .daemon = .{ .warnings_body = fixture.sample_warnings } } },
    .{ .name = "warnings-healthy", .keys = "W" },
    .{ .name = "recheck", .keys = "r" },
    .{ .name = "limits", .keys = "b tab \"5\"" },
    .{ .name = "limits-global", .keys = "B" },
    .{ .name = "torrent-actions", .keys = "x" },
    .{ .name = "move-data", .cols = 80, .rows = 24, .keys = "x m ctrl-u \"/srv/new location\"" },
    .{ .name = "move-preview-conflict", .cols = 100, .rows = 30, .keys = "x m ctrl-u \"/srv/movies\" enter", .options = .{ .daemon = .{ .move_preview_body = fixture.preview_move_conflict } } },
    .{ .name = "queue-and-seeding", .keys = "Q" },
    .{ .name = "share-limits", .cols = 80, .rows = 24, .keys = "Q l" },
    .{ .name = "settings", .keys = "P" },
    .{ .name = "settings-edit", .cols = 80, .rows = 24, .keys = "P [ [ G enter" },
    .{ .name = "category", .keys = "c" },
    .{ .name = "tags", .keys = "t j" },
    .{ .name = "tags-new", .keys = "t n \"seed box\"" },
    .{ .name = "no-torrents", .options = .{ .daemon = .{ .empty = true } } },
    .{ .name = "offline", .options = .{ .daemon = .{ .mode = .down } } },
    .{ .name = "error-no-reason", .keys = "/ \"blender\" enter" },
    .{ .name = "error", .keys = "/ \"blender\" enter", .options = .{ .daemon = .{ .failure = fixture.disk_full } } },
    .{ .name = "error-80x24", .cols = 80, .rows = 24, .keys = "/ \"blender\" enter", .options = .{ .daemon = .{ .failure = fixture.disk_full } } },
    .{ .name = "error-long", .keys = "/ \"blender\" enter", .options = .{ .daemon = .{ .failure = fixture.disk_gone } } },
    .{ .name = "error-long-80x24", .cols = 80, .rows = 24, .keys = "/ \"blender\" enter", .options = .{ .daemon = .{ .failure = fixture.disk_gone } } },
    .{ .name = "login", .options = .{ .daemon = .{ .password = "secret" } }, .keys = "\"wrong\" enter" },
};

test "screens match their snapshots" {
    const accept = testing.environ.containsConstant("TUI_ACCEPT");
    var bad: usize = 0;
    for (cases) |c| {
        var options = c.options;
        options.cols = c.cols;
        options.rows = c.rows;
        var s: Session = try .init(testing.allocator, options);
        defer s.deinit();
        try s.advance(1);
        try s.run(c.keys);
        const g = try s.frame();

        const a = s.arena.allocator();
        var out: std.Io.Writer.Allocating = .init(a);
        try g.writeSnapshot(a, &out.writer);
        const path = try std.fmt.allocPrint(a, dir ++ "/{s}.snap", .{c.name});
        const old = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20)) catch |err| switch (err) {
            error.FileNotFound => "",
            else => return err,
        };
        var report: std.Io.Writer.Allocating = .init(a);
        if (!try grid.diff(a, &report.writer, old, out.written())) continue;
        if (accept) {
            try std.Io.Dir.cwd().createDirPath(io, dir);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.written() });
            printReport("accepted {s}\n", .{path});
        } else {
            bad += 1;
            printReport("\n=== {s} (- expected, + now)\n{s}", .{ path, report.written() });
        }
    }
    if (bad > 0) {
        printReport("\n{d} screens differ. If that is right: TUI_ACCEPT=1 zig build test-tui\n", .{bad});
        return error.SnapshotMismatch;
    }
}
