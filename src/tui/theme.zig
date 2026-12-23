//! Colours. The palette is dark, like the May mock-up. Plain text keeps the
//! terminal's own colours, so it stays readable on a light background.
const std = @import("std");
const vaxis = @import("vaxis");
const State = @import("store.zig").State;

pub const Color = vaxis.Color;
pub const Style = vaxis.Style;

/// What the terminal can show.
pub const Depth = enum { mono, indexed, rgb };

pub const Theme = struct {
    depth: Depth = .rgb,

    pub fn color(self: Theme, hex: u24) Color {
        const c = Color.rgbFromUint(hex);
        return switch (self.depth) {
            .rgb => c,
            .indexed => .{ .index = nearest(c.rgb) },
            .mono => .default,
        };
    }

    pub fn fg(self: Theme, hex: u24) Style {
        return .{ .fg = self.color(hex) };
    }

    pub fn accent(self: Theme) Style {
        return self.fg(0x7aa2f7);
    }
    pub fn dim(self: Theme) Style {
        return self.fg(0x7982a9);
    }
    pub fn border(self: Theme, focused: bool) Style {
        return self.fg(if (focused) 0x7aa2f7 else 0x414868);
    }
    pub fn good(self: Theme) Style {
        return self.fg(0x73daca);
    }
    pub fn warn(self: Theme) Style {
        return self.fg(0xe0af68);
    }
    pub fn bad(self: Theme) Style {
        return self.fg(0xf7768e);
    }
    pub fn down(self: Theme) Style {
        return self.fg(0x7dcfff);
    }
    pub fn up(self: Theme) Style {
        return self.fg(0x9ece6a);
    }
    pub fn mark(self: Theme) Style {
        return self.fg(0xbb9af7);
    }

    /// Puts `s` on the background of a selected row.
    pub fn selected(self: Theme, s: Style, focused: bool) Style {
        var out = s;
        if (self.depth == .mono) {
            out.reverse = focused;
            out.bold = true;
            return out;
        }
        out.bg = self.color(if (focused) 0x2f3f6b else 0x24283b);
        if (out.fg == .default) out.fg = self.color(0xe4e9ff);
        if (focused) out.bold = true;
        return out;
    }

    pub fn state(self: Theme, s: State) Style {
        return switch (s) {
            .downloading => self.down(),
            .seeding => self.up(),
            .finished => self.good(),
            .paused => self.warn(),
            .failed => self.bad(),
            .checking, .moving, .metadata => self.mark(),
            .stalled_down, .stalled_up, .queued, .unknown => self.dim(),
        };
    }
};

pub fn glyph(s: State) []const u8 {
    return switch (s) {
        .downloading, .stalled_down => "↓",
        .seeding, .stalled_up => "↑",
        .finished => "✓",
        .paused => "‖",
        .failed => "!",
        .checking => "≡",
        .moving => "→",
        .metadata => "◇",
        .queued => "◌",
        .unknown => "?",
    };
}

/// The nearest colour of the xterm cube or grey ramp.
fn nearest(c: [3]u8) u8 {
    var best: u8 = 16;
    var best_distance: u32 = std.math.maxInt(u32);
    for (16..256) |i| {
        const p = indexed(@intCast(i));
        var d: u32 = 0;
        for (p, c) |x, y| {
            const e = @as(i32, x) - y;
            d += @intCast(e * e);
        }
        if (d < best_distance) {
            best_distance = d;
            best = @intCast(i);
        }
    }
    return best;
}

/// The usual colours of the xterm palette.
pub fn indexed(i: u8) [3]u8 {
    const basic = [16]u24{
        0x15161e, 0xf7768e, 0x9ece6a, 0xe0af68, 0x7aa2f7, 0xbb9af7, 0x7dcfff, 0xa9b1d6,
        0x414868, 0xf7768e, 0x9ece6a, 0xe0af68, 0x7aa2f7, 0xbb9af7, 0x7dcfff, 0xc0caf5,
    };
    if (i < 16) return Color.rgbFromUint(basic[i]).rgb;
    if (i >= 232) return @splat(8 + (i - 232) * 10);
    const levels = [6]u8{ 0, 95, 135, 175, 215, 255 };
    const n = i - 16;
    return .{ levels[n / 36], levels[n / 6 % 6], levels[n % 6] };
}

test "nearest finds exact palette colours" {
    try std.testing.expectEqual(@as(u8, 196), nearest(.{ 255, 0, 0 }));
    try std.testing.expectEqual(@as(u8, 232), nearest(.{ 8, 8, 8 }));
}
