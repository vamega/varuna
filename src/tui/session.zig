//! The client in memory: a script of keys goes in, screens come out. No
//! terminal, no network, no clock.
const std = @import("std");
const vaxis = @import("vaxis");
const fixture = @import("fixture.zig");
const grid = @import("grid.zig");
const key = @import("key.zig");
const model = @import("model.zig");
const render = @import("render.zig");
const theme = @import("theme.zig");

pub const Options = struct {
    cols: u16 = 120,
    rows: u16 = 36,
    daemon: fixture.Daemon = .{},
    theme: theme.Theme = .{},
};

pub const Session = struct {
    gpa: std.mem.Allocator,
    /// For one frame.
    arena: std.heap.ArenaAllocator,
    state: model.State,
    screen: vaxis.Screen,
    daemon: fixture.Daemon,
    theme: theme.Theme,
    now: i64 = 0,

    pub fn init(gpa: std.mem.Allocator, options: Options) !Session {
        var self: Session = .{
            .gpa = gpa,
            .arena = .init(gpa),
            .state = .init(gpa),
            .screen = try .init(gpa, .{ .cols = options.cols, .rows = options.rows, .x_pixel = 0, .y_pixel = 0 }),
            .daemon = options.daemon,
            .theme = options.theme,
        };
        self.screen.width_method = .unicode;
        self.state.address = "127.0.0.1:8080";
        return self;
    }

    pub fn deinit(self: *Session) void {
        self.daemon.log.deinit(self.gpa);
        self.screen.deinit(self.gpa);
        self.state.deinit();
        self.arena.deinit();
    }

    /// Lets time pass and lets the daemon answer.
    pub fn advance(self: *Session, ms: i64) !void {
        self.now += ms;
        try self.state.tick(self.now);
        try self.exchange();
        // Answers can lead to new requests, such as details after the list.
        for (0..4) |_| {
            try self.state.tick(self.now);
            if (self.state.outbox.items.len == 0) break;
            try self.exchange();
        }
    }

    fn exchange(self: *Session) !void {
        var waiting: usize = 0;
        while (self.state.outbox.items.len > waiting) {
            const request = self.state.outbox.items[waiting];
            const response = try self.daemon.answer(self.gpa, request) orelse {
                waiting += 1;
                continue;
            };
            _ = self.state.outbox.orderedRemove(waiting);
            try self.state.receive(response);
        }
    }

    pub fn run(self: *Session, script: []const u8) !void {
        var s: key.Script = .{ .rest = script };
        while (try s.next()) |step| try self.do(step);
    }

    pub fn do(self: *Session, step: key.Step) !void {
        switch (step) {
            .key => |k| try self.state.key(k),
            .text => |t| {
                var it = (try std.unicode.Utf8View.init(t)).iterator();
                while (it.nextCodepoint()) |c| try self.state.key(.{ .char = c });
            },
            .paste => |t| try self.state.paste(t),
            .resize => |r| {
                const method = self.screen.width_method;
                self.screen.deinit(self.gpa);
                self.screen = try .init(self.gpa, .{ .cols = r.cols, .rows = r.rows, .x_pixel = 0, .y_pixel = 0 });
                self.screen.width_method = method;
            },
            .wait, .gone => |wanted| {
                for (0..40) |_| {
                    if (try (try self.frame()).contains(self.arena.allocator(), wanted) == (step == .wait)) return;
                    try self.advance(500);
                }
                return error.WaitTimedOut;
            },
            .shot => {},
        }
        // As in the real program, scroll positions settle with every frame.
        _ = try self.frame();
        try self.advance(1);
    }

    /// Draws the screen. The result is valid until the next call.
    pub fn frame(self: *Session) !grid.Grid {
        _ = self.arena.reset(.retain_capacity);
        const win: vaxis.Window = .{
            .x_off = 0,
            .y_off = 0,
            .parent_x_off = 0,
            .parent_y_off = 0,
            .width = self.screen.width,
            .height = self.screen.height,
            .screen = &self.screen,
        };
        render.draw(&self.state, win, self.arena.allocator(), self.theme);
        return .fromScreen(self.arena.allocator(), &self.screen);
    }
};
