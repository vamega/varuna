//! varuna-tui: a terminal client for the daemon. This file connects the state
//! in `model.zig` to a terminal and to the network.
const std = @import("std");
const logging = @import("logging");
const log = logging.scoped(.tui);
const vaxis = @import("vaxis");
const varuna = @import("varuna");
const tui = @import("tui");
const target = @import("ctl_api").target;
const Net = @import("net.zig").Net;
const terminal = @import("terminal.zig");

pub const panic = terminal.Panic;
pub const debug = terminal.debug;
pub const std_options: std.Options = .{ .logFn = logging.stdLog, .log_level = .debug };

/// Stderr may be the screen we are drawing. Keep complete diagnostics
/// until the screen is restored. Redirected stderr can stream immediately.
const ScreenLog = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    bytes: [16 * 1024]u8 = undefined,
    len: usize = 0,
    dropped: usize = 0,
    drawing: bool = false,

    fn send(ctx: *anyopaque, level: logging.Level, encoded: logging.Encoded) void {
        const line = encoded.line;
        const self: *ScreenLog = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.drawing) return logging.console(line);
        // Leave room for one maximum-size record at each higher level.
        const reserve: usize = switch (level) {
            .debug => 3 * logging.line_size,
            .info => 2 * logging.line_size,
            .warn => logging.line_size,
            .@"error" => 0,
        };
        if (line.len + reserve > self.bytes.len - self.len) {
            self.dropped += 1;
            return;
        }
        @memcpy(self.bytes[self.len..][0..line.len], line);
        self.len += line.len;
    }

    fn finish(self: *ScreenLog) void {
        self.mutex.lockUncancelable(self.io);
        self.drawing = false;
        if (self.len != 0) logging.console(self.bytes[0..self.len]);
        const dropped = self.dropped;
        self.mutex.unlock(self.io);
        if (dropped != 0) log.err("terminal log buffer full", .{ .dropped = dropped });
    }
};

// The client exits with workers still running. Keep the sink valid until exit.
var screen_log: ScreenLog = undefined;

const usage =
    \\Usage: varuna-tui [options] [target]
    \\
    \\Without a target it uses the address and login from varuna's config file.
    \\A target may be host:port, http://host[:port][/prefix], or
    \\https://host[:port][/prefix]. A bare host uses HTTP and port 8080;
    \\http:// uses port 80 and https:// uses port 443.
    \\
    \\  --username NAME        user name of the WebAPI
    \\  --password-file FILE   read the password from the first line of FILE
    \\  --ca-file FILE         trust certificates signed by the CAs in FILE
    \\  --colour MODE          rgb, 256, none, or auto (the default)
    \\  -h, --help             show this text
    \\  -V, --version          show the version
    \\
    \\HTTPS verifies the server certificate and host name; SSL_CERT_FILE is read
    \\too. The password can also be in the environment variable VARUNA_PASSWORD.
    \\Without a password the program asks. Press ? inside for the keys.
    \\
;

const Options = struct {
    target: target.Target,
    username: []const u8,
    password: ?[]const u8,
    ca_file: ?[]const u8 = null,
    depth: ?tui.theme.Depth = null,
    logs: logging.Options = .{},
};

const Event = union(enum) {
    key_press: vaxis.Key,
    paste: []const u8,
    winsize: vaxis.Winsize,
    response: tui.api.Response,
    tick,
};

const Loop = vaxis.Loop(Event);

pub fn main(init: std.process.Init) u8 {
    start(init) catch |err| {
        log.err("terminal client failed", .{ .reason = err });
        return 1;
    };
    return 0;
}

fn start(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const options = parseArgs(arena, io, init) catch |err| switch (err) {
        error.Reported => std.process.exit(2),
        error.Help, error.Version => return,
        else => return err,
    };
    screen_log = .{ .io = io, .drawing = try std.Io.File.stderr().isTty(io) };
    logging.configure(options.logs, .{ .context = &screen_log, .send = ScreenLog.send });
    run(init, options) catch |err| {
        terminal.restore();
        screen_log.finish();
        if (err == error.NoDevice or err == error.FileNotFound or err == error.NotATerminal) {
            log.err("varuna-tui needs a terminal", .{});
            std.process.exit(1);
        }
        return err;
    };
}

fn run(init: std.process.Init, options: Options) !void {
    const gpa = init.gpa;
    const io = init.io;

    var buffer: [16384]u8 = undefined;
    var tty: vaxis.Tty = try .init(io, &buffer);
    terminal.guard(tty.fd.handle, tty.termios);
    const w = tty.writer();
    var vx = try vaxis.init(io, gpa, init.environ_map, .{});
    vx.setPasteAllocator(gpa);

    var loop: Loop = .init(io, &tty, &vx);
    try loop.installResizeHandler();
    try loop.start();
    try vx.enterAltScreen(w);
    try w.flush();
    try vx.queryTerminal(w, .fromMilliseconds(500));
    try vx.setBracketedPaste(w, true);
    try vx.setTitle(w, "varuna");
    try w.flush();

    var state: tui.model.State = .init(gpa);
    state.address = try options.target.display(init.arena.allocator());
    if (options.password) |p| state.setLogin(options.username, p) else state.user.set(options.username);

    var net: Net = .{
        .gpa = gpa,
        .io = io,
        .scheme = switch (options.target.scheme) {
            .http => .http,
            .https => .https,
        },
        .host = options.target.host,
        .port = options.target.port,
        .base_path = options.target.base_path,
        .ca_file = options.ca_file,
        .home = init.environ_map.get("HOME") orelse "/",
        .context = &loop,
        .deliver = deliver,
    };
    try net.start();
    (try std.Thread.spawn(.{}, tickForever, .{ io, &loop })).detach();

    const theme: tui.theme.Theme = .{ .depth = options.depth orelse if (vx.caps.no_color) .mono else if (vx.caps.rgb) .rgb else .indexed };
    // Cells point to text of the frame, and the next frame is compared with
    // them. So two arenas take turns.
    var arenas: [2]std.heap.ArenaAllocator = .{ .init(gpa), .init(gpa) };
    var turn: usize = 0;

    while (!state.quit) {
        try handle(&state, &vx, w, gpa, try loop.nextEvent());
        while (try loop.tryEvent()) |event| try handle(&state, &vx, w, gpa, event);
        try state.tick(now(io));
        for (state.outbox.items) |r| try net.send(r);
        state.outbox.clearRetainingCapacity();
        if (state.quit) break;
        if (state.clipboard) |link| {
            const sent = if (vx.copyToSystemClipboard(w, null, .{ .text = link })) |_| true else |_| false;
            state.clipboard_finished(sent);
        }
        if (state.repaint) vx.queueRefresh();
        state.repaint = false;

        turn ^= 1;
        _ = arenas[turn].reset(.retain_capacity);
        tui.render.draw(&state, vx.window(), arenas[turn].allocator(), theme);
        try vx.render(w);
        try w.flush();
    }
    vx.resetState(w) catch {};
    w.flush() catch {};
    terminal.restore();
    screen_log.finish();
    // Workers may still wait for an answer. Do not wait for them.
    std.process.exit(0);
}

fn now(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

fn deliver(context: *anyopaque, response: tui.api.Response) void {
    const loop: *Loop = @ptrCast(@alignCast(context));
    // This fails only when the terminal is gone, and then the program ends.
    loop.postEvent(.{ .response = response }) catch {};
}

fn tickForever(io: std.Io, loop: *Loop) void {
    while (true) {
        io.sleep(.fromMilliseconds(200), .awake) catch return;
        _ = loop.tryPostEvent(.tick) catch return;
    }
}

fn handle(state: *tui.model.State, vx: *vaxis.Vaxis, w: *std.Io.Writer, gpa: std.mem.Allocator, event: Event) !void {
    switch (event) {
        .key_press => |k| {
            // A key can stand for several characters, for example from an input
            // method.
            if (keyOf(k)) |key| {
                try state.key(key);
            } else if (k.text) |text| if (!k.mods.ctrl and !k.mods.alt and !k.mods.super) {
                const view = std.unicode.Utf8View.init(text) catch return;
                var it = view.iterator();
                while (it.nextCodepoint()) |c| if (c >= 0x20 and c != 0x7f) try state.key(.{ .char = c });
            };
        },
        .paste => |text| {
            defer gpa.free(text);
            try state.paste(text);
        },
        .winsize => |size| try vx.resize(gpa, w, size),
        .response => |r| {
            state.now = now(vx.io);
            try state.receive(r);
        },
        .tick => {},
    }
}

fn keyOf(k: vaxis.Key) ?tui.key.Key {
    const K = vaxis.Key;
    if (k.mods.ctrl and k.codepoint >= 'a' and k.codepoint <= 'z') return .{ .ctrl = @intCast(k.codepoint) };
    if (k.mods.ctrl and k.codepoint >= 'A' and k.codepoint <= 'Z') return .{ .ctrl = @intCast(k.codepoint + 32) };
    return switch (k.codepoint) {
        K.enter, K.kp_enter => .enter,
        K.escape => .esc,
        K.tab => if (k.mods.shift) .backtab else .tab,
        K.backspace => .backspace,
        K.delete, K.kp_delete => .delete,
        K.up, K.kp_up => .up,
        K.down, K.kp_down => .down,
        K.left, K.kp_left => .left,
        K.right, K.kp_right => .right,
        K.home, K.kp_home => .home,
        K.end, K.kp_end => .end,
        K.page_up, K.kp_page_up => .pgup,
        K.page_down, K.kp_page_down => .pgdn,
        else => null,
    };
}

fn parseArgs(arena: std.mem.Allocator, io: std.Io, init: std.process.Init) !Options {
    const args = try init.minimal.args.toSlice(arena);
    var address: ?[]const u8 = null;
    var username: ?[]const u8 = null;
    var password: ?[]const u8 = init.environ_map.get("VARUNA_PASSWORD");
    var ca_file: ?[]const u8 = null;
    var depth: ?tui.theme.Depth = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            try std.Io.File.stdout().writeStreamingAll(io, usage);
            return error.Help;
        }
        if (std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version")) {
            try std.Io.File.stdout().writeStreamingAll(io, std.fmt.comptimePrint("varuna-tui {s}\n", .{varuna.version.string}));
            return error.Version;
        }
        if (!std.mem.startsWith(u8, arg, "-")) {
            if (address != null) return complain("only one address, please", arg);
            address = arg;
            continue;
        }
        if (i + 1 == args.len) return complain("unknown option, or its value is missing", arg);
        i += 1;
        const value = args[i];
        if (std.mem.eql(u8, arg, "--username")) {
            username = value;
        } else if (std.mem.eql(u8, arg, "--password-file")) {
            const bytes = std.Io.Dir.cwd().readFileAlloc(io, value, arena, .limited(4096)) catch |err|
                return complain(@errorName(err), value);
            password = bytes[0 .. std.mem.indexOfAny(u8, bytes, "\r\n") orelse bytes.len];
        } else if (std.mem.eql(u8, arg, "--ca-file")) {
            if (value.len == 0) return complain("the CA file path is empty", value);
            ca_file = value;
        } else if (std.mem.eql(u8, arg, "--colour") or std.mem.eql(u8, arg, "--color")) {
            const modes = std.StaticStringMap(?tui.theme.Depth).initComptime(.{
                .{ "rgb", .rgb }, .{ "256", .indexed }, .{ "none", .mono }, .{ "auto", null },
            });
            depth = modes.get(value) orelse return complain("unknown colour mode", value);
        } else return complain("unknown option", arg);
    }

    if (address) |given| {
        const parsed = target.parse(given) catch |err| return complain(target.describe(err), given);
        // The login in the config file belongs to another daemon.
        return .{
            .target = parsed,
            .username = username orelse "admin",
            .password = password,
            .ca_file = ca_file,
            .depth = depth,
        };
    }
    const config = varuna.config.loadDefault(arena) catch |err| return complain("cannot read the config file", @errorName(err));
    const d = config.value.daemon;
    return .{
        .logs = try config.value.logging.options(),
        .target = .{ .host = d.apiHost(), .port = d.api_port },
        .username = username orelse d.api_username,
        .password = password orelse d.api_password,
        .ca_file = ca_file,
        .depth = depth,
    };
}

fn complain(what: []const u8, value: []const u8) error{Reported} {
    log.err(what, .{ .value = value });
    logging.report("{s}", .{usage});
    return error.Reported;
}
