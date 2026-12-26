//! Runs a program in a pseudo-terminal and shows what a user would see. Ghostty's
//! emulator turns the output into a screen, and it shares no code with libvaxis,
//! which wrote that output.
//!
//! Nothing here waits for a fixed time. `waitFor` ends when a text is on the
//! screen, and `send` returns when the program has read the keys.
const std = @import("std");
const printReport = @import("logging").report;
const vt = @import("ghostty-vt");
const tui = @import("tui");
const vaxis = @import("vaxis");

const linux = std.os.linux;
const posix = std.posix;
const Grid = tui.grid.Grid;

pub const Options = struct {
    argv: []const []const u8,
    /// "NAME=value" for each variable of the program.
    env: []const []const u8,
    cols: u16 = 120,
    rows: u16 = 36,
};

pub const Program = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    pid: linux.pid_t,
    master: posix.fd_t,
    /// Stays open here, so that the terminal settings can be read after the
    /// program has ended.
    slave: posix.fd_t,
    before: linux.termios,
    terminal: vt.Terminal,
    stream: vt.TerminalStream,
    /// Everything the program wrote.
    raw: std.ArrayList(u8) = .empty,
    status: ?u32 = null,

    /// Heap-allocated, because the emulator keeps pointers into it.
    pub fn start(gpa: std.mem.Allocator, io: std.Io, options: Options) !*Program {
        const self = try gpa.create(Program);
        errdefer gpa.destroy(self);

        const master: posix.fd_t = @intCast(try check(linux.open("/dev/ptmx", .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true }, 0)));
        errdefer _ = linux.close(master);
        var unlock: c_int = 0;
        _ = try check(linux.ioctl(master, linux.T.IOCSPTLCK, @intFromPtr(&unlock)));
        var number: c_uint = 0;
        _ = try check(linux.ioctl(master, linux.T.IOCGPTN, @intFromPtr(&number)));
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrintSentinel(&name_buf, "/dev/pts/{d}", .{number}, 0);
        const slave: posix.fd_t = @intCast(try check(linux.open(name, .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true }, 0)));
        errdefer _ = linux.close(slave);

        var terminal: vt.Terminal = try .init(io, gpa, .{ .cols = options.cols, .rows = options.rows });
        errdefer terminal.deinit(gpa);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .pid = undefined,
            .master = master,
            .slave = slave,
            .before = try settings(slave),
            .terminal = terminal,
            .stream = undefined,
        };
        self.stream = self.terminal.vtStream();
        self.stream.handler.effects.write_pty = answer;
        self.stream.handler.effects.device_attributes = attributes;
        try self.setSize(options.cols, options.rows);

        // Prepare everything before the fork: the child may only make system
        // calls.
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const argv = try a.allocSentinel(?[*:0]const u8, options.argv.len, null);
        for (argv, options.argv) |*to, from| to.* = try a.dupeSentinel(u8, from, 0);
        const env = try a.allocSentinel(?[*:0]const u8, options.env.len, null);
        for (env, options.env) |*to, from| to.* = try a.dupeSentinel(u8, from, 0);

        const pid = try check(linux.fork());
        if (pid == 0) {
            _ = linux.setsid();
            _ = linux.ioctl(slave, linux.T.IOCSCTTY, 0);
            for (0..3) |fd| _ = linux.dup2(slave, @intCast(fd));
            _ = linux.execve(argv[0].?, argv, env);
            linux.exit(127);
        }
        self.pid = @intCast(pid);
        return self;
    }

    pub fn deinit(self: *Program) void {
        if (!self.ended()) {
            _ = linux.kill(self.pid, .KILL);
            var status: i32 = 0;
            _ = linux.waitpid(self.pid, &status, 0);
        }
        _ = linux.close(self.master);
        _ = linux.close(self.slave);
        self.stream.deinit();
        self.terminal.deinit(self.gpa);
        self.raw.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    fn of(handler: *vt.TerminalStream.Handler) *Program {
        const stream: *vt.TerminalStream = @alignCast(@fieldParentPtr("handler", handler));
        return @alignCast(@fieldParentPtr("stream", stream));
    }

    fn answer(handler: *vt.TerminalStream.Handler, bytes: []const u8) void {
        of(handler).write(bytes) catch {};
    }

    fn attributes(_: *vt.TerminalStream.Handler) vt.device_attributes.Attributes {
        return .{};
    }

    fn write(self: *Program, bytes: []const u8) !void {
        var rest = bytes;
        while (rest.len > 0) rest = rest[try check(linux.write(self.master, rest.ptr, rest.len))..];
    }

    fn setSize(self: *Program, cols: u16, rows: u16) !void {
        var size: posix.winsize = .{ .row = rows, .col = cols, .xpixel = 0, .ypixel = 0 };
        _ = try check(linux.ioctl(self.master, linux.T.IOCSWINSZ, @intFromPtr(&size)));
    }

    pub fn resize(self: *Program, cols: u16, rows: u16) !void {
        try self.terminal.resize(self.gpa, .{ .cols = cols, .rows = rows });
        try self.setSize(cols, rows);
    }

    /// Reads output for at most `ms`. Returns whether there was any.
    pub fn pump(self: *Program, ms: i32) !bool {
        var fds = [1]posix.pollfd{.{ .fd = self.master, .events = posix.POLL.IN, .revents = 0 }};
        if (try posix.poll(&fds, ms) == 0) return false;
        var buf: [65536]u8 = undefined;
        const n = try check(linux.read(self.master, &buf, buf.len));
        try self.raw.appendSlice(self.gpa, buf[0..n]);
        self.stream.nextSlice(buf[0..n]);
        return n > 0;
    }

    /// Types `bytes` and returns when the program has read them. So an escape
    /// key and the next key never arrive as one sequence.
    pub fn send(self: *Program, bytes: []const u8) !void {
        try self.write(bytes);
        const deadline = self.now() + 30_000;
        while (self.now() < deadline) {
            var unread: c_int = 0;
            _ = try check(linux.ioctl(self.slave, linux.T.FIONREAD, @intFromPtr(&unread)));
            if (unread == 0) break;
            if (self.ended()) return error.ProgramEnded;
            _ = try self.pump(5);
        } else return error.ProgramDoesNotRead;
        // A short pause of the output usually means that the screen is complete.
        // Tests must not depend on it. They wait for a text.
        while (try self.pump(25)) {}
    }

    fn now(self: *Program) i64 {
        return std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
    }

    pub fn do(self: *Program, step: tui.key.Step, timeout_ms: i64) !void {
        switch (step) {
            .key => |k| {
                var b: [8]u8 = undefined;
                try self.send(k.encode(&b));
            },
            .text => |t| try self.send(t),
            .paste => |t| {
                try self.write("\x1b[200~");
                try self.write(t);
                try self.send("\x1b[201~");
            },
            .resize => |r| {
                try self.resize(r.cols, r.rows);
                while (try self.pump(50)) {}
            },
            .wait => |t| try self.waitFor(t, true, timeout_ms),
            .gone => |t| try self.waitFor(t, false, timeout_ms),
            .shot => {},
        }
    }

    pub fn run(self: *Program, script: []const u8) !void {
        var s: tui.key.Script = .{ .rest = script };
        while (try s.next()) |step| try self.do(step, 60_000);
    }

    pub fn waitFor(self: *Program, text: []const u8, present: bool, timeout_ms: i64) !void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const deadline = self.now() + timeout_ms;
        while (true) {
            _ = arena.reset(.retain_capacity);
            const g = try self.screen(arena.allocator());
            if (try g.contains(arena.allocator(), text) == present) return;
            if (self.ended() or self.now() >= deadline) {
                var out: std.Io.Writer.Allocating = .init(arena.allocator());
                try g.writeText(arena.allocator(), &out.writer);
                printReport("{s} \"{s}\" {s}. The screen:\n{s}\n", .{
                    if (self.status != null) "The program ended while waiting for" else "Timed out waiting for",
                    text,
                    if (present) "to appear" else "to go away",
                    out.written(),
                });
                return if (self.status != null) error.ProgramEnded else error.WaitTimedOut;
            }
            _ = try self.pump(50);
        }
    }

    pub fn kill(self: *Program, signal: linux.SIG) void {
        _ = linux.kill(self.pid, signal);
    }

    pub fn ended(self: *Program) bool {
        if (self.status != null) return true;
        var status: i32 = 0;
        if (linux.waitpid(self.pid, &status, linux.W.NOHANG) != self.pid) return false;
        self.status = @bitCast(status);
        return true;
    }

    /// Waits for the end of the program and returns its wait status.
    pub fn waitEnd(self: *Program, timeout_ms: i64) !u32 {
        const deadline = self.now() + timeout_ms;
        while (!self.ended()) {
            if (self.now() >= deadline) return error.WaitTimedOut;
            _ = try self.pump(20);
        }
        while (try self.pump(0)) {}
        return self.status.?;
    }

    /// Whether the terminal is as it was before the program started: same
    /// settings, first screen, visible cursor, no special input modes.
    pub fn isRestored(self: *Program) !bool {
        const s = try settings(self.slave);
        const m = &self.terminal.modes;
        return std.meta.eql(s.lflag, self.before.lflag) and std.meta.eql(s.iflag, self.before.iflag) and
            std.meta.eql(s.oflag, self.before.oflag) and
            self.terminal.screens.active_key == .primary and
            m.get(.cursor_visible) and !m.get(.bracketed_paste) and !m.get(.synchronized_output) and
            self.terminal.screens.active.kitty_keyboard.current().int() == 0;
    }

    pub fn screen(self: *Program, arena: std.mem.Allocator) !Grid {
        const t = &self.terminal;
        var g: Grid = try .init(arena, t.cols, t.rows);
        const active = t.screens.active;
        for (0..g.height) |y| for (0..g.width) |x| {
            const c = active.pages.getCell(.{ .active = .{ .x = @intCast(x), .y = @intCast(y) } }) orelse continue;
            const out = g.at(x, y);
            out.style = styleOf(c.style());
            switch (c.cell.content_tag) {
                .bg_color_palette => out.style.bg = .{ .index = c.cell.content.color_palette.data },
                .bg_color_rgb => {
                    const rgb = c.cell.content.color_rgb;
                    out.style.bg = .{ .rgb = .{ rgb.r, rgb.g, rgb.b } };
                },
                .codepoint, .codepoint_grapheme => {},
            }
            switch (c.cell.wide) {
                .wide => out.width = 2,
                .spacer_tail => {
                    out.width = 0;
                    out.text = "";
                    continue;
                },
                .narrow, .spacer_head => {},
            }
            if (!c.cell.hasText()) continue;
            var text: std.ArrayList(u8) = .empty;
            try appendCodepoint(arena, &text, c.cell.content.codepoint.data);
            if (c.cell.hasGrapheme()) {
                for (c.node.page().lookupGrapheme(c.cell) orelse &.{}) |cp| try appendCodepoint(arena, &text, cp);
            }
            out.text = text.items;
        };
        if (t.modes.get(.cursor_visible)) g.cursor = .{ .x = active.cursor.x, .y = active.cursor.y };
        return g;
    }
};

fn appendCodepoint(arena: std.mem.Allocator, out: *std.ArrayList(u8), cp: u21) !void {
    var b: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &b) catch return;
    try out.appendSlice(arena, b[0..n]);
}

fn styleOf(s: vt.Style) vaxis.Style {
    return .{
        .fg = colorOf(s.fg_color),
        .bg = colorOf(s.bg_color),
        .bold = s.flags.bold,
        .dim = s.flags.faint,
        .italic = s.flags.italic,
        .blink = s.flags.blink,
        .reverse = s.flags.inverse,
        .invisible = s.flags.invisible,
        .strikethrough = s.flags.strikethrough,
        .ul_style = if (s.flags.underline == .none) .off else .single,
    };
}

fn colorOf(c: vt.Style.Color) vaxis.Color {
    return switch (c.value()) {
        .none => .default,
        .palette => |i| .{ .index = i },
        .rgb => |v| .{ .rgb = .{ v.r, v.g, v.b } },
    };
}

fn settings(fd: posix.fd_t) !linux.termios {
    var t: linux.termios = undefined;
    _ = try check(linux.tcgetattr(fd, &t));
    return t;
}

fn check(result: usize) !usize {
    return switch (linux.errno(result)) {
        .SUCCESS => result,
        else => |e| {
            printReport("pty: system call failed: {t}\n", .{e});
            return error.SystemCallFailed;
        },
    };
}

test "a shell in a pseudo-terminal: text, colour, size and exit status" {
    const gpa = std.testing.allocator;
    var p = try Program.start(gpa, std.testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "printf 'a\\033[31mred\\033[0m\\n'; read x; echo \"got $x\"; exit 3" },
        .env = &.{},
        .cols = 30,
        .rows = 5,
    });
    defer p.deinit();
    try p.run("wait:\"ared\" \"hello\" enter wait:\"got hello\"");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const g = try p.screen(arena.allocator());
    try std.testing.expectEqual(vaxis.Color{ .index = 1 }, g.at(1, 0).style.fg);
    try std.testing.expectEqual(vaxis.Color.default, g.at(0, 0).style.fg);
    try std.testing.expectEqual(@as(u32, 3), linux.W.EXITSTATUS(try p.waitEnd(5000)));
    try std.testing.expect(try p.isRestored());
}
