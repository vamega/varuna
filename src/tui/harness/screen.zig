//! zig build tui-screen: shows the client's screen after a list of keys.
const std = @import("std");
const printReport = @import("logging").report;
const tui = @import("tui");
const pty = @import("pty.zig");

/// The emulator reports every sequence that it does not know.
pub const std_options: std.Options = .{ .log_level = .err };

const usage =
    \\Usage: zig build tui-screen -- [options]
    \\
    \\Draws varuna-tui after a list of keys and prints or saves the screen.
    \\
    \\  --keys SCRIPT      steps separated by spaces. A step is one of
    \\                       j                a key: one character, or enter esc tab
    \\                                        backtab backspace delete up down left right
    \\                                        home end pgup pgdn space ctrl-r
    \\                       "some text"      typed text
    \\                       paste:"text"     pasted text
    \\                       resize:80x24
    \\                       wait:"text"      wait until the text is on the screen
    \\                       gone:"text"      wait until it is not on the screen
    \\                       shot:NAME        also save this moment as NAME
    \\  --size 120x36      columns and rows
    \\  --format FORMAT    text (the default), snapshot (text and styles), svg, png
    \\  --out FILE         default: standard output, or zig-out/tui/screen.png
    \\  --colour MODE      rgb (the default), 256, none
    \\  --daemon KIND      the imitation of the daemon in memory: demo (the default),
    \\                     empty, many, offline, silent, login (the password is secret),
    \\                     error (keys: / "blender" enter)
    \\  --real [ADDRESS]   run the real varuna-tui in a pseudo-terminal instead.
    \\                     Set VARUNA_PASSWORD to sign in.
    \\
    \\png needs rsvg-convert and fonts: nix develop .#tui
    \\
;

const Format = enum { text, snapshot, svg, png };

const Options = struct {
    keys: []const u8 = "",
    cols: u16 = 120,
    rows: u16 = 36,
    format: Format = .text,
    out: ?[]const u8 = null,
    depth: tui.theme.Depth = .rgb,
    daemon: tui.fixture.Daemon = .{},
    real: bool = false,
    address: ?[]const u8 = null,
    program: []const u8 = "",
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const options = parse(arena, init) catch |err| switch (err) {
        error.Usage => {
            printReport("{s}", .{usage});
            std.process.exit(2);
        },
        else => return err,
    };
    if (options.real) try real(init, options) else try memory(init, options);
}

fn memory(init: std.process.Init, options: Options) !void {
    var s: tui.session.Session = try .init(init.gpa, .{
        .cols = options.cols,
        .rows = options.rows,
        .daemon = options.daemon,
        .theme = .{ .depth = options.depth },
    });
    defer s.deinit();
    try s.advance(1);
    var script: tui.key.Script = .{ .rest = options.keys };
    while (try nextStep(&script)) |step| {
        s.do(step) catch |err| {
            try save(init, options, try s.frame(), null);
            return err;
        };
        if (step == .shot) try save(init, options, try s.frame(), step.shot);
    }
    try save(init, options, try s.frame(), null);
}

fn real(init: std.process.Init, options: Options) !void {
    const arena = init.arena.allocator();
    var env: std.ArrayList([]const u8) = .empty;
    var it = init.environ_map.iterator();
    while (it.next()) |e| {
        if (std.mem.eql(u8, e.key_ptr.*, "TERM") or std.mem.eql(u8, e.key_ptr.*, "COLORTERM") or std.mem.eql(u8, e.key_ptr.*, "NO_COLOR")) continue;
        try env.append(arena, try std.fmt.allocPrint(arena, "{s}={s}", .{ e.key_ptr.*, e.value_ptr.* }));
    }
    try env.append(arena, "TERM=xterm-256color");
    try env.append(arena, switch (options.depth) {
        .rgb => "COLORTERM=truecolor",
        .indexed => "COLORTERM=",
        .mono => "NO_COLOR=1",
    });
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, options.program);
    if (options.address) |a| try argv.append(arena, a);

    const p = try pty.Program.start(init.gpa, init.io, .{ .argv = argv.items, .env = env.items, .cols = options.cols, .rows = options.rows });
    defer p.deinit();
    try p.waitFor("varuna", true, 15_000);
    var script: tui.key.Script = .{ .rest = options.keys };
    while (try nextStep(&script)) |step| {
        try p.do(step, 15_000);
        if (step == .shot) try save(init, options, try p.screen(arena), step.shot);
    }
    try save(init, options, try p.screen(arena), null);
}

fn nextStep(script: *tui.key.Script) !?tui.key.Step {
    const before = script.rest;
    return script.next() catch |err| {
        printReport("tui-screen: cannot read the keys from here: {s}\n", .{before});
        return err;
    };
}

fn save(init: std.process.Init, options: Options, g: tui.grid.Grid, shot: ?[]const u8) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    var out: std.Io.Writer.Allocating = .init(arena);
    switch (options.format) {
        .text => try g.writeText(arena, &out.writer),
        .snapshot => try g.writeSnapshot(arena, &out.writer),
        .svg, .png => try g.writeSvg(&out.writer),
    }
    const extension = switch (options.format) {
        .text => "txt",
        .snapshot => "snap",
        .svg => "svg",
        .png => "png",
    };
    const path = blk: {
        if (shot) |name| {
            const dir = if (options.out) |o| std.fs.path.dirname(o) orelse "." else "zig-out/tui";
            break :blk try std.fmt.allocPrint(arena, "{s}/{s}.{s}", .{ dir, name, extension });
        }
        break :blk options.out orelse if (options.format == .png) "zig-out/tui/screen.png" else {
            return std.Io.File.stdout().writeStreamingAll(io, out.written());
        };
    };
    if (std.fs.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    if (options.format == .png) {
        const svg = try std.fmt.allocPrint(arena, "{s}.svg", .{path});
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = svg, .data = out.written() });
        defer std.Io.Dir.cwd().deleteFile(io, svg) catch {};
        const result = std.process.run(arena, io, .{ .argv = &.{ "rsvg-convert", "--output", path, svg } }) catch |err| {
            printReport("tui-screen: cannot run rsvg-convert ({t}). Use: nix develop .#tui\n", .{err});
            return err;
        };
        if (result.term != .exited or result.term.exited != 0) {
            printReport("rsvg-convert failed: {s}\n", .{result.stderr});
            return error.RenderFailed;
        }
    } else try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.written() });
    printReport("saved {s}\n", .{path});
}

fn parse(arena: std.mem.Allocator, init: std.process.Init) !Options {
    const args = try init.minimal.args.toSlice(arena);
    var o: Options = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--real")) {
            o.real = true;
            if (i + 1 < args.len and !std.mem.startsWith(u8, args[i + 1], "-")) {
                i += 1;
                o.address = args[i];
            }
            continue;
        }
        i += 1;
        if (i >= args.len) return error.Usage;
        const value = args[i];
        if (std.mem.eql(u8, arg, "--keys")) {
            o.keys = value;
        } else if (std.mem.eql(u8, arg, "--size")) {
            const x = std.mem.indexOfScalar(u8, value, 'x') orelse return error.Usage;
            o.cols = std.fmt.parseInt(u16, value[0..x], 10) catch return error.Usage;
            o.rows = std.fmt.parseInt(u16, value[x + 1 ..], 10) catch return error.Usage;
        } else if (std.mem.eql(u8, arg, "--format")) {
            o.format = std.meta.stringToEnum(Format, value) orelse return error.Usage;
        } else if (std.mem.eql(u8, arg, "--out")) {
            o.out = value;
        } else if (std.mem.eql(u8, arg, "--colour") or std.mem.eql(u8, arg, "--color")) {
            o.depth = if (std.mem.eql(u8, value, "rgb")) .rgb else if (std.mem.eql(u8, value, "256")) .indexed else if (std.mem.eql(u8, value, "none")) .mono else return error.Usage;
        } else if (std.mem.eql(u8, arg, "--daemon")) {
            const kinds = std.StaticStringMap(tui.fixture.Daemon).initComptime(.{
                .{ "demo", tui.fixture.Daemon{} },
                .{ "empty", tui.fixture.Daemon{ .empty = true } },
                .{ "many", tui.fixture.Daemon{ .extra = 5000 } },
                .{ "offline", tui.fixture.Daemon{ .mode = .down } },
                .{ "silent", tui.fixture.Daemon{ .mode = .silent } },
                .{ "error", tui.fixture.Daemon{ .failure = tui.fixture.disk_gone } },
                .{ "login", tui.fixture.Daemon{ .password = "secret" } },
            });
            o.daemon = kinds.get(value) orelse return error.Usage;
        } else if (std.mem.eql(u8, arg, "--program")) {
            o.program = value;
        } else return error.Usage;
    }
    return o;
}
