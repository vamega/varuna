//! A screen as data: what an in-memory frame or a terminal emulator shows.
//! It turns into text, into a snapshot with colours, and into an SVG picture.
const std = @import("std");
const vaxis = @import("vaxis");
const text_mod = @import("text.zig");
const theme = @import("theme.zig");

const Allocator = std.mem.Allocator;
const Style = vaxis.Style;
const Color = vaxis.Color;
const Writer = std.Io.Writer;

pub const Cell = struct {
    text: []const u8 = " ",
    style: Style = .{},
    /// 0 for the second column of a wide character.
    width: u8 = 1,
};

pub const Grid = struct {
    width: usize,
    height: usize,
    cells: []Cell,
    cursor: ?struct { x: usize, y: usize } = null,

    pub fn init(arena: Allocator, width: usize, height: usize) Allocator.Error!Grid {
        const cells = try arena.alloc(Cell, width * height);
        @memset(cells, .{});
        return .{ .width = width, .height = height, .cells = cells };
    }

    pub fn fromScreen(arena: Allocator, screen: *const vaxis.Screen) Allocator.Error!Grid {
        var g: Grid = try .init(arena, screen.width, screen.height);
        for (0..g.height) |y| {
            var x: usize = 0;
            while (x < g.width) : (x += 1) {
                const c = screen.buf[y * g.width + x];
                g.at(x, y).* = .{ .text = try arena.dupe(u8, c.char.grapheme), .style = c.style, .width = c.char.width };
                if (c.char.width == 2 and x + 1 < g.width) {
                    x += 1;
                    g.at(x, y).* = .{ .text = "", .style = c.style, .width = 0 };
                }
            }
        }
        if (screen.cursor_vis) g.cursor = .{ .x = screen.cursor.col, .y = screen.cursor.row };
        return g;
    }

    pub fn at(self: Grid, x: usize, y: usize) *Cell {
        return &self.cells[y * self.width + x];
    }

    fn line(self: Grid, y: usize) []const Cell {
        return self.cells[y * self.width ..][0..self.width];
    }

    /// The text of one row, without spaces at the end.
    pub fn rowText(self: Grid, arena: Allocator, y: usize) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (self.line(y)) |c| try out.appendSlice(arena, c.text);
        return std.mem.trimEnd(u8, out.items, " ");
    }

    pub fn contains(self: Grid, arena: Allocator, needle: []const u8) Allocator.Error!bool {
        for (0..self.height) |y| {
            if (std.mem.indexOf(u8, try self.rowText(arena, y), needle) != null) return true;
        }
        return false;
    }

    pub fn writeText(self: Grid, arena: Allocator, w: *Writer) !void {
        for (0..self.height) |y| try w.print("{s}\n", .{try self.rowText(arena, y)});
    }

    /// The text, then one letter per cell for its style, then what each letter
    /// means. "." is the default style.
    pub fn writeSnapshot(self: Grid, arena: Allocator, w: *Writer) !void {
        try w.print("size {d}x{d}\n", .{ self.width, self.height });
        if (self.cursor) |c| try w.print("cursor {d},{d}\n", .{ c.x, c.y });
        try w.writeAll("--- text\n");
        try self.writeText(arena, w);
        try w.writeAll("--- styles\n");
        var legend: std.ArrayList(Style) = .empty;
        for (0..self.height) |y| {
            const buf = try arena.alloc(u8, self.width);
            for (self.line(y), buf) |c, *b| {
                b.* = letter: {
                    if (c.style.eql(.{})) break :letter '.';
                    for (legend.items, 0..) |s, i| if (s.eql(c.style)) break :letter letters[@min(i, letters.len - 1)];
                    try legend.append(arena, c.style);
                    break :letter letters[@min(legend.items.len, letters.len) - 1];
                };
            }
            try w.print("{s}\n", .{std.mem.trimEnd(u8, buf, ".")});
        }
        try w.writeAll("--- legend\n");
        for (legend.items, 0..) |s, i| {
            if (i >= letters.len) break;
            try w.print("{c} ", .{letters[i]});
            try writeStyle(w, s);
            try w.writeByte('\n');
        }
    }

    const letters = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";

    // ── Picture ───────────────────────────────────────────

    const cell_w = 9;
    const cell_h = 18;
    const background: [3]u8 = .{ 0x16, 0x17, 0x20 };
    const foreground: [3]u8 = .{ 0xc0, 0xca, 0xf5 };

    pub fn writeSvg(self: Grid, w: *Writer) !void {
        const pad = 10;
        try w.print(
            \\<svg xmlns="http://www.w3.org/2000/svg" width="{d}" height="{d}" font-family="DejaVu Sans Mono, WenQuanYi Micro Hei Mono, monospace" font-size="15" xml:space="preserve">
            \\<rect width="100%" height="100%" fill="{f}"/>
            \\<g transform="translate({d},{d})">
            \\
        , .{ self.width * cell_w + 2 * pad, self.height * cell_h + 2 * pad, Hex{ .c = background }, pad, pad });
        for (0..self.height) |y| {
            // Backgrounds first, in runs.
            var x: usize = 0;
            while (x < self.width) {
                const bg = self.colors(x, y).bg;
                var end = x + 1;
                while (end < self.width and std.mem.eql(u8, &self.colors(end, y).bg, &bg)) end += 1;
                if (!std.mem.eql(u8, &bg, &background))
                    try w.print("<rect x=\"{d}\" y=\"{d}\" width=\"{d}\" height=\"{d}\" fill=\"{f}\"/>\n", .{ x * cell_w, y * cell_h, (end - x) * cell_w, cell_h, Hex{ .c = bg } });
                x = end;
            }
            for (0..self.width) |i| try self.svgCell(w, i, y);
        }
        try w.writeAll("</g></svg>\n");
    }

    fn svgCell(self: Grid, w: *Writer, x: usize, y: usize) !void {
        const c = self.at(x, y);
        const fg = self.colors(x, y).fg;
        const px = x * cell_w;
        const py = y * cell_h;
        if (c.width == 0 or std.mem.eql(u8, c.text, " ") or c.text.len == 0) return;
        const cp = std.unicode.utf8Decode(c.text[0 .. std.unicode.utf8ByteSequenceLength(c.text[0]) catch 1]) catch 0xfffd;
        // Fonts leave gaps between block characters, so draw those as shapes.
        const r = Rect{ .w = w, .x = px, .y = py, .fg = fg };
        switch (cp) {
            '█' => return r.fill(0, 0, cell_w, cell_h),
            '▁'...'▇' => {
                const h = (cp - '▁' + 1) * cell_h / 8;
                return r.fill(0, cell_h - h, cell_w, h);
            },
            '▉'...'▏' => return r.fill(0, 0, @max(1, ('▏' - cp + 1) * cell_w / 8), cell_h),
            '─' => return r.fill(0, 9, cell_w, 1),
            '━' => return r.fill(0, 7, cell_w, 4),
            '╸' => return r.fill(0, 7, cell_w / 2, 4),
            '│' => return r.fill(4, 0, 1, cell_h),
            '┃' => return r.fill(3, 0, 3, cell_h),
            '╭' => return w.print("<path d=\"M{d} {d}v-4q0-5 5-5\" fill=\"none\" stroke=\"{f}\"/>\n", .{ px + 4, py + cell_h, Hex{ .c = fg } }),
            '╮' => return w.print("<path d=\"M{d} {d}v-4q0-5-5-5\" fill=\"none\" stroke=\"{f}\"/>\n", .{ px + 4, py + cell_h, Hex{ .c = fg } }),
            '╰' => return w.print("<path d=\"M{d} {d}v5q0 4 5 4\" fill=\"none\" stroke=\"{f}\"/>\n", .{ px + 4, py, Hex{ .c = fg } }),
            '╯' => return w.print("<path d=\"M{d} {d}v5q0 4-5 4\" fill=\"none\" stroke=\"{f}\"/>\n", .{ px + 4, py, Hex{ .c = fg } }),
            else => {},
        }
        try w.print("<text x=\"{d}\" y=\"{d}\" fill=\"{f}\"{s}{s}>", .{
            px,                                                py + 14,                                              Hex{ .c = fg },
            if (c.style.bold) " font-weight=\"bold\"" else "", if (c.style.italic) " font-style=\"italic\"" else "",
        });
        for (c.text) |b| switch (b) {
            '<' => try w.writeAll("&lt;"),
            '&' => try w.writeAll("&amp;"),
            else => try w.writeByte(b),
        };
        try w.writeAll("</text>\n");
    }

    const Rect = struct {
        w: *Writer,
        x: usize,
        y: usize,
        fg: [3]u8,

        fn fill(self: Rect, x: usize, y: usize, width: usize, height: usize) !void {
            try self.w.print("<rect x=\"{d}\" y=\"{d}\" width=\"{d}\" height=\"{d}\" fill=\"{f}\"/>\n", .{ self.x + x, self.y + y, width, height, Hex{ .c = self.fg } });
        }
    };

    fn colors(self: Grid, x: usize, y: usize) struct { fg: [3]u8, bg: [3]u8 } {
        const s = self.at(x, y).style;
        var fg = rgb(s.fg, foreground);
        const bg = rgb(s.bg, background);
        if (s.dim) for (&fg) |*v| {
            v.* = v.* / 2 + 16;
        };
        const at_cursor = if (self.cursor) |c| c.x == x and c.y == y else false;
        return if (s.reverse != at_cursor) .{ .fg = bg, .bg = fg } else .{ .fg = fg, .bg = bg };
    }

    fn rgb(c: Color, default: [3]u8) [3]u8 {
        return switch (c) {
            .default => default,
            .index => |i| theme.indexed(i),
            .rgb => |v| v,
        };
    }
};

const Hex = struct {
    c: [3]u8,
    pub fn format(self: Hex, w: *Writer) Writer.Error!void {
        try w.print("#{x:0>2}{x:0>2}{x:0>2}", .{ self.c[0], self.c[1], self.c[2] });
    }
};

fn writeStyle(w: *Writer, s: Style) !void {
    var sep: []const u8 = "";
    for ([_][]const u8{ "fg", "bg" }, [_]Color{ s.fg, s.bg }) |name, color| {
        switch (color) {
            .default => continue,
            .index => |i| try w.print("{s}{s}={d}", .{ sep, name, i }),
            .rgb => |c| try w.print("{s}{s}={f}", .{ sep, name, Hex{ .c = c } }),
        }
        sep = " ";
    }
    inline for (.{ "bold", "dim", "italic", "blink", "reverse", "invisible", "strikethrough" }) |name| {
        if (@field(s, name)) {
            try w.print("{s}{s}", .{ sep, name });
            sep = " ";
        }
    }
    if (s.ul_style != .off) try w.print("{s}underline", .{sep});
}

// ── Comparing snapshots ───────────────────────────────────

/// A snapshot file, read back.
const Parsed = struct {
    size: []const u8 = "",
    cursor: []const u8 = "",
    text: std.ArrayList([]const u8) = .empty,
    styles: std.ArrayList([]const u8) = .empty,
    legend: [256][]const u8 = @splat("default"),

    fn parse(arena: Allocator, bytes: []const u8) Allocator.Error!Parsed {
        var p: Parsed = .{};
        var part: enum { head, text, styles, legend } = .head;
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, bytes, "\n"), '\n');
        while (lines.next()) |l| {
            if (std.mem.eql(u8, l, "--- text")) {
                part = .text;
            } else if (std.mem.eql(u8, l, "--- styles")) {
                part = .styles;
            } else if (std.mem.eql(u8, l, "--- legend")) {
                part = .legend;
            } else switch (part) {
                .head => if (std.mem.startsWith(u8, l, "cursor")) {
                    p.cursor = l;
                } else {
                    p.size = l;
                },
                .text => try p.text.append(arena, l),
                .styles => try p.styles.append(arena, l),
                .legend => if (l.len > 2) {
                    p.legend[l[0]] = l[2..];
                },
            }
        }
        return p;
    }

    fn style(self: *const Parsed, y: usize, x: usize) []const u8 {
        if (y >= self.styles.items.len or x >= self.styles.items[y].len) return "default";
        return self.legend[self.styles.items[y][x]];
    }

    fn row(self: *const Parsed, y: usize) []const u8 {
        return if (y < self.text.items.len) self.text.items[y] else "";
    }
};

/// Writes what differs, row by row. Returns whether anything does.
pub fn diff(arena: Allocator, w: *Writer, expected: []const u8, actual: []const u8) !bool {
    const e: Parsed = try .parse(arena, expected);
    const a: Parsed = try .parse(arena, actual);
    var different = false;
    inline for (.{ "size", "cursor" }) |f| if (!std.mem.eql(u8, @field(e, f), @field(a, f))) {
        different = true;
        try w.print("- {s}\n+ {s}\n", .{ @field(e, f), @field(a, f) });
    };
    for (0..@max(e.text.items.len, a.text.items.len)) |y| {
        if (!std.mem.eql(u8, e.row(y), a.row(y))) {
            different = true;
            try w.print("row {d}\n  - {s}\n  + {s}\n    ", .{ y, e.row(y), a.row(y) });
            // Point at the columns that changed.
            var ie: text_mod.Graphemes = .init(e.row(y), .unicode);
            var ia: text_mod.Graphemes = .init(a.row(y), .unicode);
            while (true) {
                const ge = ie.next();
                const ga = ia.next();
                if (ge == null and ga == null) break;
                const same = ge != null and ga != null and std.mem.eql(u8, ge.?.bytes, ga.?.bytes);
                for (0..(ga orelse ge.?).width) |_| try w.writeByte(if (same) ' ' else '^');
            }
            try w.writeByte('\n');
        }
        const width = @max(if (y < e.styles.items.len) e.styles.items[y].len else 0, if (y < a.styles.items.len) a.styles.items[y].len else 0);
        var x: usize = 0;
        while (x < width) {
            const se = e.style(y, x);
            const sa = a.style(y, x);
            var end = x + 1;
            while (end < width and std.mem.eql(u8, e.style(y, end), se) and std.mem.eql(u8, a.style(y, end), sa)) end += 1;
            if (!std.mem.eql(u8, se, sa)) {
                different = true;
                try w.print("row {d}, columns {d}-{d}: style [{s}] is now [{s}]\n", .{ y, x, end - 1, se, sa });
            }
            x = end;
        }
    }
    return different;
}

test "diff names the columns and styles that changed" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var g: Grid = try .init(a, 6, 2);
    g.at(1, 0).* = .{ .text = "日", .width = 2 };
    g.at(2, 0).* = .{ .text = "", .width = 0 };
    g.at(3, 0).* = .{ .text = "x", .style = .{ .bold = true } };
    var one: Writer.Allocating = .init(a);
    try g.writeSnapshot(a, &one.writer);
    g.at(3, 0).* = .{ .text = "y", .style = .{ .fg = .{ .index = 3 } } };
    var two: Writer.Allocating = .init(a);
    try g.writeSnapshot(a, &two.writer);
    var out: Writer.Allocating = .init(a);
    try std.testing.expect(!try diff(a, &out.writer, one.written(), one.written()));
    try std.testing.expect(try diff(a, &out.writer, one.written(), two.written()));
    try std.testing.expectEqualStrings(
        \\row 0
        \\  -  日x
        \\  +  日y
        \\       ^
        \\row 0, columns 3-3: style [bold] is now [fg=3]
        \\
    , out.written());
}
