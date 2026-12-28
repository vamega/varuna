//! Draws a `State` into a vaxis window. The only state it changes are the
//! scroll positions and the page size, which depend on the window.
//!
//! All text goes through `put`, which draws printable characters only.
const std = @import("std");
const vaxis = @import("vaxis");
const api = @import("api.zig");
const model = @import("model.zig");
const settings = @import("settings.zig");
const store = @import("store.zig");
const text = @import("text.zig");
const theme_mod = @import("theme.zig");

const Window = vaxis.Window;
const Style = theme_mod.Style;
const State = model.State;
const Theme = theme_mod.Theme;

/// `arena` must live until the window has been sent to the terminal.
pub fn draw(state: *State, win: Window, arena: std.mem.Allocator, theme: Theme) void {
    win.clear();
    win.hideCursor();
    var c: Context = .{ .state = state, .arena = arena, .theme = theme, .method = win.screen.width_method };
    if (win.width < 20 or win.height < 4) {
        _ = put(win, 0, 0, "Window too small", theme.warn(), win.width);
        return;
    }
    c.header(row(win, 0));
    if (state.modal == .settings) {
        c.preferences(sub(win, 0, 1, win.width, win.height - 1), state.modal.settings);
        return;
    }
    c.footer(row(win, win.height - 1));
    const body = sub(win, 0, 1, win.width, win.height - 2);
    c.body(body);
    c.modal(win);
}

/// A window inside `win`. Unlike `Window.child`, it is never larger than `win`.
fn sub(win: Window, x: usize, y: usize, w: usize, h: usize) Window {
    const x0 = @min(x, win.width);
    const y0 = @min(y, win.height);
    return win.child(.{
        .x_off = @intCast(x0),
        .y_off = @intCast(y0),
        .width = @intCast(@min(w, win.width - x0)),
        .height = @intCast(@min(h, win.height - y0)),
    });
}

fn row(win: Window, y: usize) Window {
    return sub(win, 0, y, win.width, 1);
}

/// Draws `str` in at most `max` columns and returns the columns used. Text that
/// does not fit ends in "…".
fn put(win: Window, x: usize, y: usize, str: []const u8, style: Style, max: usize) usize {
    if (x >= win.width or y >= win.height) return 0;
    const room = @min(max, win.width - x);
    const method = win.screen.width_method;
    var it: text.Graphemes = .init(str, method);
    var used: usize = 0;
    while (it.next()) |g| {
        if (used + g.width > room) return ellipsis(win, x, y, str, style, room);
        cell(win, x + used, y, g, style);
        used += g.width;
    }
    return used;
}

fn ellipsis(win: Window, x: usize, y: usize, str: []const u8, style: Style, room: usize) usize {
    if (room == 0) return 0;
    var it: text.Graphemes = .init(str, win.screen.width_method);
    var used: usize = 0;
    while (it.next()) |g| {
        if (used + g.width > room - 1) break;
        used += g.width;
    }
    cell(win, x + used, y, .{ .bytes = "…", .width = 1 }, style);
    // A wide character may have been drawn over the last column.
    if (used + 1 < room) cell(win, x + used + 1, y, .{ .bytes = " ", .width = 1 }, style);
    return used + 1;
}

/// The window keeps `g.bytes`, so they must live until the frame has been sent.
fn cell(win: Window, x: usize, y: usize, g: text.Grapheme, style: Style) void {
    win.writeCell(@intCast(x), @intCast(y), .{ .char = .{ .grapheme = g.bytes, .width = g.width }, .style = style });
    if (g.width == 2) win.writeCell(@intCast(x + 1), @intCast(y), .{ .style = style });
}

fn putRight(win: Window, end: usize, y: usize, str: []const u8, style: Style, max: usize) void {
    const w = @min(text.width(str, win.screen.width_method), max);
    if (w <= end) _ = put(win, end - w, y, str, style, w);
}

fn repeat(win: Window, x: usize, y: usize, glyph: []const u8, n: usize, style: Style) void {
    for (0..n) |i| cell(win, x + i, y, .{ .bytes = glyph, .width = 1 }, style);
}

const OverlayLine = struct { text: []const u8, style: Style };

/// How a list row is highlighted.
const Pen = struct {
    theme: Theme,
    selected: bool = false,
    focused: bool = false,

    fn on(self: Pen, s: Style) Style {
        return if (self.selected) self.theme.selected(s, self.focused) else s;
    }

    fn start(self: Pen, line: Window) void {
        if (self.selected) line.fill(.{ .style = self.on(.{}) });
    }
};

/// Scrolls as little as possible to show `cursor`.
fn follow(top: *usize, cursor: usize, total: usize, rows: usize) void {
    if (rows == 0) return;
    if (cursor < top.*) top.* = cursor;
    if (cursor >= top.* + rows) top.* = cursor + 1 - rows;
    top.* = @min(top.*, total -| rows);
}

const Context = struct {
    state: *State,
    arena: std.mem.Allocator,
    theme: Theme,
    method: vaxis.gwidth.Method,

    /// Text that lives as long as the frame.
    fn fmt(self: *Context, comptime f: []const u8, args: anytype) []const u8 {
        return std.fmt.allocPrint(self.arena, f, args) catch "";
    }

    fn with(self: *Context, comptime f: anytype, value: anytype) []const u8 {
        const buf = self.arena.alloc(u8, 40) catch return "";
        return f(buf, value);
    }

    // ── Header and footer ─────────────────────────────────

    fn header(self: *Context, win: Window) void {
        const s = self.state;
        const t = self.theme;
        var x: usize = 1;
        x += put(win, x, 0, "◆ varuna", bold(t.accent()), win.width);

        // The right side first: speeds matter more than the address.
        var end: usize = win.width -| 1;
        const Side = struct { arrow: []const u8, speed: i64, limit: i64, style: Style };
        for ([_]Side{
            .{ .arrow = "↑", .speed = s.store.up_speed, .limit = s.store.up_limit, .style = t.up() },
            .{ .arrow = "↓", .speed = s.store.dl_speed, .limit = s.store.dl_limit, .style = t.down() },
        }) |side| {
            const speed = if (side.speed > 0) self.with(text.rate, side.speed) else "0 B/s";
            const cap = if (side.limit > 0 and win.width >= 90) self.fmt(" of {s}", .{self.with(text.rate, side.limit)}) else "";
            const w = 2 + @max(speed.len, 10) + cap.len;
            if (end < x + w + 2) break;
            const at = end - w;
            _ = put(win, at, 0, side.arrow, bold(side.style), 1);
            const used = put(win, at + 2, 0, speed, bold(side.style), win.width);
            _ = put(win, at + 2 + used, 0, cap, t.dim(), win.width);
            end = at - 2;
        }

        const Status = struct { style: Style, text: []const u8 };
        const status: Status = switch (s.connection) {
            .online => blk: {
                if (s.sync_since) |since| if (s.now - since > 3000)
                    break :blk .{ .style = t.warn(), .text = self.fmt("waiting for an answer, {d}s", .{@divTrunc(s.now - since, 1000)}) };
                break :blk .{ .style = t.up(), .text = "online" };
            },
            .connecting => .{ .style = t.warn(), .text = "connecting" },
            .signing_in => .{ .style = t.warn(), .text = "signing in" },
            .needs_login => .{ .style = t.warn(), .text = "not signed in" },
            .offline => .{ .style = t.bad(), .text = if (s.sync_since != null or s.now >= s.next_sync)
                self.fmt("offline: {s}; trying again", .{s.problem()})
            else
                self.fmt("offline: {s}; next try in {d}s", .{ s.problem(), @divTrunc(s.next_sync - s.now + 999, 1000) }) },
        };
        x += 2;
        if (x + 4 < end) {
            x += put(win, x, 0, "● ", status.style, 2);
            x += put(win, x, 0, status.text, if (s.connection == .online) t.dim() else status.style, end - x);
        }
        const warning_count = s.warningCount();
        if (warning_count > 0 and x + 3 < end) {
            const badge = self.fmt("! {d} {s}", .{ warning_count, if (warning_count == 1) "warn" else "warns" });
            const style = bold(if (s.hasCriticalWarning()) t.bad() else t.warn());
            if (x + 2 + badge.len < end) x += 2 + put(win, x + 2, 0, badge, style, end - x - 2);
        }
        if (s.address.len > 0 and x + 2 + s.address.len < end) x += 2 + put(win, x + 2, 0, s.address, t.dim(), end - x - 2);
        if (s.connection == .online) {
            const extra = self.fmt("DHT {d}   free {s}", .{ s.store.dht_nodes, self.with(text.size, s.store.free_space) });
            if (s.store.free_space >= 0 and x + 6 + extra.len < end) _ = put(win, x + 3, 0, extra, t.dim(), extra.len);
        }
    }

    const Hint = struct { []const u8, []const u8 };

    fn footer(self: *Context, win: Window) void {
        const s = self.state;
        const t = self.theme;
        var x: usize = 1;
        if (s.toast()) |message| {
            _ = put(win, x, 0, if (s.toast_bad) "✗" else "✓", if (s.toast_bad) t.bad() else t.up(), 1);
            _ = put(win, x + 2, 0, message, if (s.toast_bad) t.bad() else .{}, win.width -| 4);
            return;
        }
        const hints: []const Hint = if (s.modal != .none) &.{} else if (s.searching) &.{
            .{ "enter", "keep" }, .{ "esc", "clear" },
            .{ "↑↓", "move" },
        } else switch (s.pane) {
            .sidebar => &.{ .{ "j/k", "choose" }, .{ "enter", "to list" }, .{ "/", "search" }, .{ "tab", "pane" } },
            .torrents => &.{ .{ "space", "pause/resume" }, .{ "a", "add" }, .{ "d", "remove" }, .{ "/", "search" }, .{ "P", "settings" }, .{ "x", "actions" }, .{ "Q", "queue" }, .{ "s", "sort" }, .{ "m", "mark" }, .{ "c", "category" }, .{ "t", "tags" }, .{ "b", "limits" }, .{ "[ ]", "details" }, .{ "q", "quit" } },
            .details => switch (s.tab) {
                .files => &.{ .{ "space", "skip/want" }, .{ "+/-", "priority" }, .{ "[ ]", "tab" }, .{ "esc", "back" } },
                .trackers => &.{ .{ "a", "add" }, .{ "e", "edit" }, .{ "del", "remove" }, .{ "[ ]", "tab" }, .{ "esc", "back" } },
                else => &.{ .{ "[ ]", "tab" }, .{ "j/k", "scroll" }, .{ "esc", "back" } },
            },
        };
        // Help is always in view.
        var end: usize = win.width;
        if (s.modal == .none and !s.searching and win.width >= 30) {
            end -= 8;
            _ = put(win, end, 0, "?", bold(t.accent()), 1);
            _ = put(win, end + 2, 0, "help", t.dim(), 4);
        }
        if (s.marked > 0 and s.modal == .none) x += put(win, x, 0, self.fmt("{d} marked ", .{s.marked}), bold(t.mark()), 20) + 1;
        for (hints) |h| {
            const need = text.width(h[0], .unicode) + 1 + h[1].len;
            if (x + need >= end) break;
            x += put(win, x, 0, h[0], bold(t.accent()), win.width);
            x += 1 + put(win, x + 1, 0, h[1], t.dim(), win.width);
            x += 2;
        }
    }

    // ── Panes ─────────────────────────────────────────────

    fn body(self: *Context, win: Window) void {
        const s = self.state;
        if (win.width < 64 or win.height < 14) {
            switch (s.pane) {
                .sidebar => self.sidebar(win),
                .torrents => self.torrents(win),
                .details => self.details(win),
            }
            return;
        }
        const side: usize = if (win.width >= 100 or s.pane == .sidebar) std.math.clamp(win.width / 6, 22, 30) else 0;
        if (side > 0) {
            const chart: usize = if (win.height >= 28) 8 else 0;
            self.sidebar(sub(win, 0, 0, side, win.height - chart));
            if (chart > 0) self.speeds(sub(win, 0, win.height - chart, side, chart));
        }
        const lower = std.math.clamp(@as(usize, win.height) * 2 / 5, 7, 20);
        self.torrents(sub(win, side, 0, win.width - side, win.height - lower));
        self.details(sub(win, side, win.height - lower, win.width - side, lower));
    }

    /// Draws a frame and returns the space inside.
    fn box(self: *Context, win: Window, title: []const u8, focused: bool) Window {
        const b = self.theme.border(focused);
        const w: usize = win.width;
        const h: usize = win.height;
        if (w < 2 or h < 2) return sub(win, 0, 0, 0, 0);
        repeat(win, 1, 0, "─", w - 2, b);
        repeat(win, 1, h - 1, "─", w - 2, b);
        for (1..h - 1) |y| {
            repeat(win, 0, y, "│", 1, b);
            repeat(win, w - 1, y, "│", 1, b);
        }
        repeat(win, 0, 0, "╭", 1, b);
        repeat(win, w - 1, 0, "╮", 1, b);
        repeat(win, 0, h - 1, "╰", 1, b);
        repeat(win, w - 1, h - 1, "╯", 1, b);
        if (title.len > 0 and w > 6) {
            const used = put(win, 2, 0, title, if (focused) bold(self.theme.accent()) else self.theme.dim(), w - 4);
            repeat(win, 1, 0, " ", 1, b);
            repeat(win, 2 + used, 0, " ", 1, b);
        }
        return sub(win, 1, 1, w - 2, h - 2);
    }

    /// A thumb on the right border of a box.
    fn scrollbar(self: *Context, outer: Window, first: usize, rows: usize, top: usize, total: usize, focused: bool) void {
        if (total <= rows or rows < 2) return;
        const size = @max(1, rows * rows / total);
        const at = (rows - size) * top / (total - rows);
        for (0..size) |i| repeat(outer, outer.width - 1, first + at + i, "┃", 1, self.theme.border(focused));
    }

    fn sidebar(self: *Context, win: Window) void {
        const s = self.state;
        const t = self.theme;
        const focused = s.pane == .sidebar;
        const in = self.box(win, "1 Filters", focused);
        // A blank line before each heading but the first.
        const lines = self.arena.alloc(?usize, s.items.len * 2) catch return;
        var n: usize = 0;
        var chosen: usize = 0;
        const chosen_item = s.filterRow();
        for (s.items, 0..) |item, i| {
            if (item == .heading and i > 0) {
                lines[n] = null;
                n += 1;
            }
            if (chosen_item == i) chosen = n;
            lines[n] = i;
            n += 1;
        }
        follow(&s.sidebar_top, if (chosen == 1) 0 else chosen, n, in.height);
        if (chosen == 1) s.sidebar_top = 0;
        for (0..in.height) |y| {
            if (s.sidebar_top + y >= n) break;
            const i = lines[s.sidebar_top + y] orelse continue;
            switch (s.items[i]) {
                .heading => |h| _ = put(in, 1, y, h, t.dim(), in.width),
                .choice => |c| {
                    const pen: Pen = .{ .theme = t, .selected = chosen_item == i, .focused = focused };
                    const line = row(in, y);
                    pen.start(line);
                    const count = self.fmt("{d}", .{c.count});
                    const label = if (c.kind == .status) c.status.label() else if (c.value.len > 0) c.value else switch (c.kind) {
                        .tag => "untagged",
                        .tracker => "no tracker",
                        else => "no category",
                    };
                    const faint = c.count == 0 or (c.kind != .status and c.value.len == 0);
                    const style: Style = if (c.kind == .status and c.status == .failed and c.count > 0) t.bad() else if (faint) t.dim() else .{};
                    _ = put(line, 2, 0, label, pen.on(style), in.width -| (4 + count.len));
                    putRight(line, in.width -| 1, 0, count, pen.on(t.dim()), 8);
                },
            }
        }
        self.scrollbar(win, 1, in.height, s.sidebar_top, n, focused);
    }

    fn speeds(self: *Context, win: Window) void {
        const s = self.state;
        const t = self.theme;
        const in = self.box(win, "Speed", false);
        self.graph(sub(in, 0, 0, in.width, 3), "↓", s.store.dl_speed, &s.down_history, t.down());
        self.graph(sub(in, 0, 3, in.width, 3), "↑", s.store.up_speed, &s.up_history, t.up());
    }

    fn graph(self: *Context, win: Window, arrow: []const u8, speed: i64, history: *const [model.history_len]i64, style: Style) void {
        const s = self.state;
        const w = @min(win.width -| 2, model.history_len);
        var peak: i64 = 1;
        const shown = @min(w, s.samples);
        for (0..shown) |i| peak = @max(peak, history[(s.samples - 1 - i) % model.history_len]);
        _ = put(win, 1, 0, arrow, bold(style), 1);
        _ = put(win, 3, 0, if (speed > 0) self.with(text.rate, speed) else "0 B/s", bold(style), win.width);
        const blocks = [_][]const u8{ " ", "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█" };
        for (0..shown) |i| {
            const v = history[(s.samples - 1 - i) % model.history_len];
            // Two rows of eight steps. Any traffic shows at least one step.
            const level: usize = if (v <= 0) 0 else @max(1, @as(usize, @intCast(@divTrunc(v *| 16, peak))));
            const x = win.width - 2 - i;
            repeat(win, x, 1, blocks[@min(level -| 8, 8)], 1, style);
            repeat(win, x, 2, blocks[@min(level, 8)], 1, style);
        }
    }

    const Column = enum {
        progress,
        percent,
        size,
        down,
        up,
        eta,
        ratio,
        peers,
        state,
        category,

        fn width(self: Column) usize {
            return switch (self) {
                .progress => 10,
                .percent => 5,
                .size => 9,
                .down, .up => 10,
                .eta => 7,
                .ratio => 5,
                .peers => 9,
                .state => 12,
                .category => 14,
            };
        }

        fn title(self: Column) []const u8 {
            return switch (self) {
                .progress => "Progress",
                .percent => "Done",
                .size => "Size",
                .down => "Down",
                .up => "Up",
                .eta => "Left",
                .ratio => "Ratio",
                .peers => "Seed/Peer",
                .state => "State",
                .category => "Category",
            };
        }

        fn isLeft(self: Column) bool {
            return self == .progress or self == .state or self == .category;
        }

        fn sorts(self: Column, sort: model.Sort) bool {
            return switch (self) {
                .percent => sort == .progress,
                .size => sort == .size,
                .down => sort == .down,
                .up => sort == .up,
                .eta => sort == .eta,
                .ratio => sort == .ratio,
                .state => sort == .state,
                .progress, .peers, .category => false,
            };
        }

        /// The order in which columns get space.
        const by_importance = [_]Column{ .percent, .down, .up, .progress, .eta, .size, .ratio, .state, .peers, .category };
    };

    fn torrents(self: *Context, win: Window) void {
        const s = self.state;
        const t = self.theme;
        const focused = s.pane == .torrents;
        const total = s.store.torrents.items.len;
        var title: std.Io.Writer.Allocating = .init(self.arena);
        self.torrentsTitle(&title.writer, total) catch {};
        const in = self.box(win, title.written(), focused or s.searching);
        if (s.searching or s.search.len > 0) self.searchBox(win, focused);
        if (in.height < 1) return;

        if (s.visible.len == 0) {
            const message = if (s.samples == 0) switch (s.connection) {
                .offline => "No connection to the daemon yet.",
                .needs_login => "",
                else => "Waiting for the torrent list…",
            } else if (total == 0) "No torrents. Press a to add one." else "Nothing matches. Press esc to clear the filter.";
            _ = put(in, 2, @min(1, in.height - 1), message, t.dim(), in.width -| 3);
            return;
        }

        var shown: std.EnumSet(Column) = .empty;
        var name_width: usize = in.width -| 4;
        for (Column.by_importance) |c| {
            const need = c.width() + 2;
            if (name_width < need + @as(usize, if (shown.count() < 3) 16 else 32)) break;
            name_width -= need;
            shown.insert(c);
        }

        // Column titles, when there is room.
        const has_titles = in.height >= 4;
        if (has_titles) {
            const own = s.sort == .name or s.sort == .queue or s.sort == .added;
            const arrow = if (s.descending) "▼" else "▲";
            var x = 3 + put(in, 3, 0, "Name", if (own) bold(t.accent()) else t.dim(), name_width);
            if (s.sort == .name) x += 1 + put(in, x + 1, 0, arrow, t.accent(), 1);
            x = 3 + name_width;
            for (std.enums.values(Column)) |c| {
                if (!shown.contains(c)) continue;
                const mine = c.sorts(s.sort);
                const label = if (mine) self.fmt("{s}{s}", .{ if (c.isLeft()) c.title() else arrow, if (c.isLeft()) arrow else c.title() }) else c.title();
                const style = if (mine) bold(t.accent()) else t.dim();
                if (c.isLeft()) _ = put(in, x + 2, 0, label, style, c.width()) else putRight(in, x + 2 + c.width(), 0, label, style, c.width());
                x += c.width() + 2;
            }
        }
        const list = sub(in, 0, @intFromBool(has_titles), in.width, in.height);
        const rows: usize = list.height;
        s.page = @max(1, rows);
        follow(&s.top, s.cursor, s.visible.len, rows);
        for (0..rows) |y| {
            const i = s.top + y;
            if (i >= s.visible.len) break;
            self.torrentRow(row(list, y), s.at(i), .{ .theme = t, .selected = i == s.cursor, .focused = focused or s.searching }, name_width, shown);
        }
        self.scrollbar(win, 1 + @as(usize, @intFromBool(has_titles)), rows, s.top, s.visible.len, focused);
    }

    fn torrentsTitle(self: *Context, w: *std.Io.Writer, total: usize) !void {
        const s = self.state;
        try w.writeAll("2 Torrents");
        if (total > 0) {
            if (s.isFiltered()) try w.print(" · {d} of {d}", .{ s.visible.len, total }) else try w.print(" · {d}", .{total});
        }
        if (s.filter == .status) {
            if (s.filter_status != .all) try w.print(" · {s}", .{s.filter_status.label()});
        } else {
            const v = s.filter_value.text();
            try w.print(" · {t} {s}", .{ s.filter, if (v.len > 0) v else "none" });
        }
        if (s.sort != .name) try w.print(" · by {s}", .{s.sort.label()});
    }

    fn searchBox(self: *Context, win: Window, focused: bool) void {
        const s = self.state;
        const t = self.theme;
        // On the bottom border, so that the list keeps its height.
        const y = win.height - 1;
        if (win.width < 12) return;
        const w = @min(win.width - 4, 50);
        const line = sub(win, 2, y, w, 1);
        _ = put(line, 0, 0, " / ", bold(t.accent()), 3);
        const used = self.field(sub(line, 3, 0, w - 4, 1), &s.search, s.searching, "");
        _ = put(line, 3 + used, 0, " ", t.border(focused), 1);
    }

    fn torrentRow(self: *Context, line: Window, x_: *const store.Torrent, pen: Pen, name_width: usize, shown: std.EnumSet(Column)) void {
        const t = self.theme;
        const state_style = t.state(x_.state);
        pen.start(line);
        if (x_.marked) _ = put(line, 0, 0, "▌", pen.on(t.mark()), 1);
        _ = put(line, 1, 0, theme_mod.glyph(x_.state), pen.on(bold(state_style)), 1);
        const name = if (x_.name.len > 0) x_.name else &x_.hash;
        const name_style: Style = if (x_.marked) t.mark() else if (x_.state == .failed) t.bad() else .{};
        _ = put(line, 3, 0, name, pen.on(name_style), name_width);
        var x: usize = 3 + name_width;
        for (std.enums.values(Column)) |c| {
            if (!shown.contains(c)) continue;
            const w = c.width();
            const cell_ = sub(line, x + 2, 0, w, 1);
            switch (c) {
                .progress => self.bar(cell_, x_.progress, state_style, pen),
                .percent => putRight(cell_, w, 0, self.with(text.percent, x_.progress), pen.on(if (x_.progress >= 1) t.dim() else .{}), w),
                .size => putRight(cell_, w, 0, self.with(text.size, x_.size), pen.on(t.dim()), w),
                .down => putRight(cell_, w, 0, self.with(text.rate, x_.dlspeed), pen.on(t.down()), w),
                .up => putRight(cell_, w, 0, self.with(text.rate, x_.upspeed), pen.on(t.up()), w),
                .eta => {
                    const running = x_.state == .downloading or x_.state == .stalled_down;
                    putRight(cell_, w, 0, if (running and x_.progress < 1) self.with(text.duration, x_.eta) else "", pen.on(.{}), w);
                },
                .ratio => putRight(cell_, w, 0, self.with(text.ratio, x_.ratio), pen.on(t.dim()), w),
                .peers => putRight(cell_, w, 0, self.fmt("{d}/{d}", .{ @max(0, x_.num_seeds), @max(0, x_.num_leechs) }), pen.on(t.dim()), w),
                .state => _ = put(cell_, 0, 0, x_.state.label(), pen.on(state_style), w),
                .category => _ = put(cell_, 0, 0, x_.category, pen.on(t.dim()), w),
            }
            x += w + 2;
        }
    }

    /// A line with steps of half a column. Blocks of full height would run
    /// together from row to row.
    fn bar(self: *Context, win: Window, fraction: f64, style: Style, pen: Pen) void {
        const w: usize = win.width;
        const f = std.math.clamp(if (std.math.isNan(fraction)) 0 else fraction, 0, 1);
        // Only a complete torrent fills the bar.
        const halves: usize = if (f >= 1) w * 2 else @min(w * 2 -| 1, @as(usize, @round(f * @as(f64, @floatFromInt(w * 2)))));
        const mono = self.theme.depth == .mono;
        const track = pen.on(self.theme.fg(0x3b4261));
        repeat(win, 0, 0, "━", halves / 2, pen.on(style));
        var x = halves / 2;
        if (halves % 2 == 1) {
            repeat(win, x, 0, "╸", 1, pen.on(style));
            x += 1;
        }
        repeat(win, x, 0, if (mono) "·" else "━", w - x, track);
    }

    // ── Details ───────────────────────────────────────────

    fn details(self: *Context, win: Window) void {
        const s = self.state;
        const t = self.theme;
        const focused = s.pane == .details;
        const in = self.box(win, "3", focused);
        var x: usize = 4;
        for (std.enums.values(model.Tab)) |tab| {
            if (x + tab.label().len + 3 >= win.width) break;
            const mine = tab == s.tab;
            const style = if (mine) bold(if (focused) t.accent() else Style{}) else t.dim();
            repeat(win, x - 1, 0, " ", 1, style);
            x += put(win, x, 0, tab.label(), style, 12);
            repeat(win, x, 0, " ", 1, style);
            x += 1;
            if (tab != .peers) {
                repeat(win, x, 0, "─", 1, t.border(focused));
                x += 2;
            }
        }
        if (in.height == 0) return;
        const torrent = s.current() orelse {
            if (s.samples > 0) _ = put(in, 2, 0, "Nothing selected.", t.dim(), in.width -| 2);
            return;
        };
        if (s.tab == .general) return self.general(in, torrent);

        const loaded = switch (s.tab) {
            .general => unreachable,
            .files => s.details.files != null,
            .trackers => s.details.trackers != null,
            .peers => s.details.peers != null,
        };
        const count: usize = switch (s.tab) {
            .general => unreachable,
            .files => if (s.details.files) |d| d.data.len else 0,
            .trackers => if (s.details.trackers) |d| d.data.len else 0,
            .peers => if (s.details.peers) |d| d.data.len else 0,
        };
        if (count == 0) {
            const what = switch (s.tab) {
                .files => "No files. The metadata may still be on its way.",
                .trackers => "No trackers.",
                else => "No connected peers.",
            };
            _ = put(in, 2, 0, if (loaded) what else "Loading…", t.dim(), in.width -| 3);
            return;
        }
        const titles: usize = if (in.height >= 3) 1 else 0;
        const list = sub(in, 0, titles, in.width, in.height);
        if (focused) s.page = @max(1, list.height);
        follow(&s.detail_top, s.detail_cursor, count, list.height);
        const table: Table = .{ .context = self, .head = if (titles > 0) row(in, 0) else null, .list = list, .top = s.detail_top, .cursor = s.detail_cursor, .focused = focused };
        switch (s.tab) {
            .general => unreachable,
            .files => table.draw(api.File, s.details.files.?.data, &.{ "File", "Priority", "Done", "Size" }, &.{ 0, 8, 6, 9 }, fileCell),
            .trackers => table.draw(api.Tracker, s.details.trackers.?.data, &.{ "Tracker", "Status", "Seeds", "Peers", "Message" }, &.{ 0, 14, 6, 6, 24 }, trackerCell),
            .peers => table.draw(api.Peer, s.details.peers.?.data, &.{ "Address", "Client", "Flags", "Done", "Down", "Up" }, &.{ 0, 22, 8, 6, 11, 11 }, peerCell),
        }
        self.scrollbar(win, 1 + titles, list.height, s.detail_top, count, focused);
    }

    const Cell = struct { text: []const u8, style: Style = .{}, right: bool = false };

    const Table = struct {
        context: *Context,
        head: ?Window,
        list: Window,
        top: usize,
        cursor: usize,
        focused: bool,

        /// Columns of width 0 share what the others leave. Columns drop out from
        /// the right when there is no room.
        fn draw(self: Table, comptime T: type, data: []const T, titles: []const []const u8, widths: []const usize, cellOf: *const fn (*Context, T, usize) Cell) void {
            const t = self.context.theme;
            var flexible: usize = self.list.width -| 3;
            var n: usize = 1;
            while (n < widths.len) : (n += 1) {
                if (flexible < widths[n] + 2 + 22) break;
                flexible -= widths[n] + 2;
            }
            if (self.head) |h| {
                var x: usize = 2;
                for (titles[0..n], widths[0..n], 0..) |title, w_, i| {
                    const w = if (w_ == 0) flexible else w_;
                    if (cellOf(self.context, data[0], i).right) putRight(h, x + w, 0, title, t.dim(), w) else _ = put(h, x, 0, title, t.dim(), w);
                    x += w + 2;
                }
            }
            for (0..self.list.height) |y| {
                const i = self.top + y;
                if (i >= data.len) break;
                const pen: Pen = .{ .theme = t, .selected = self.focused and i == self.cursor, .focused = true };
                const line = row(self.list, y);
                pen.start(line);
                var x: usize = 2;
                for (widths[0..n], 0..) |w_, column| {
                    const w = if (w_ == 0) flexible else w_;
                    const c = cellOf(self.context, data[i], column);
                    if (c.right) putRight(line, x + w, 0, c.text, pen.on(c.style), w) else _ = put(line, x, 0, c.text, pen.on(c.style), w);
                    x += w + 2;
                }
            }
        }
    };

    fn fileCell(self: *Context, f: api.File, column: usize) Cell {
        const t = self.theme;
        const skipped = f.priority == 0;
        return switch (column) {
            0 => .{ .text = f.name, .style = if (skipped) t.dim() else .{} },
            1 => .{ .text = model.priorityLabel(f.priority), .style = switch (f.priority) {
                0 => t.dim(),
                1 => .{},
                else => t.warn(),
            } },
            2 => .{ .text = self.with(text.percent, f.progress), .right = true, .style = if (f.progress >= 1) t.up() else t.dim() },
            else => .{ .text = self.with(text.size, f.size), .right = true, .style = t.dim() },
        };
    }

    fn trackerCell(self: *Context, x: api.Tracker, column: usize) Cell {
        const t = self.theme;
        return switch (column) {
            0 => .{ .text = x.url },
            1 => switch (x.status) {
                0 => .{ .text = "disabled", .style = t.dim() },
                1 => .{ .text = "not contacted", .style = t.dim() },
                2 => .{ .text = "working", .style = t.up() },
                3 => .{ .text = "updating", .style = t.warn() },
                4 => .{ .text = "not working", .style = t.bad() },
                else => .{ .text = self.fmt("status {d}", .{x.status}), .style = t.bad() },
            },
            2 => .{ .text = if (x.num_seeds < 0) "–" else self.fmt("{d}", .{x.num_seeds}), .right = true },
            3 => .{ .text = if (x.num_peers < 0) "–" else self.fmt("{d}", .{x.num_peers}), .right = true },
            else => .{ .text = x.msg, .style = t.dim() },
        };
    }

    fn peerCell(self: *Context, p: api.Peer, column: usize) Cell {
        const t = self.theme;
        return switch (column) {
            0 => .{ .text = if (std.mem.indexOfScalar(u8, p.ip, ':') != null) self.fmt("[{s}]:{d}", .{ p.ip, p.port }) else self.fmt("{s}:{d}", .{ p.ip, p.port }) },
            1 => .{ .text = p.client },
            2 => .{ .text = p.flags, .style = t.dim() },
            3 => .{ .text = self.with(text.percent, p.progress), .right = true, .style = t.dim() },
            4 => .{ .text = self.with(text.rate, p.dl_speed), .right = true, .style = t.down() },
            else => .{ .text = self.with(text.rate, p.up_speed), .right = true, .style = t.up() },
        };
    }

    const Fact = struct { label: []const u8, value: []const u8, style: Style = .{} };

    fn limit(self: *Context, value: i64) []const u8 {
        return if (value > 0) self.fmt("limit {s}", .{self.with(text.rate, value)}) else "no limit";
    }

    /// Breaks `str` into at most `max` lines, after a space where there is one
    /// near the end of the line. Text that does not fit loses its middle: an
    /// error starts with what happened and ends with the cause.
    fn wrap(self: *Context, str: []const u8, w: usize, max: usize) []const []const text.Grapheme {
        if (str.len == 0 or w < 2 or max == 0) return &.{};
        return self.wrapOrFail(str, w, max) catch &.{};
    }

    fn wrapOrFail(self: *Context, str: []const u8, w: usize, max: usize) ![]const []const text.Grapheme {
        var all: std.ArrayList(text.Grapheme) = .empty;
        var it: text.Graphemes = .init(str, self.method);
        while (it.next()) |g| try all.append(self.arena, g);
        const lines = try self.arena.alloc([]const text.Grapheme, max);
        if (breakLines(all.items, w, lines)) |n| return lines[0..n];
        var keep = @min(all.items.len, w * max) - 1;
        const buffer = try self.arena.alloc(text.Grapheme, keep + 1);
        while (keep > 0) : (keep -= 1) {
            const cut = buffer[0 .. keep + 1];
            const tail = keep / 2;
            @memcpy(cut[0 .. keep - tail], all.items[0 .. keep - tail]);
            cut[keep - tail] = .{ .bytes = "…", .width = 1 };
            @memcpy(cut[keep - tail + 1 ..], all.items[all.items.len - tail ..]);
            if (breakLines(cut, w, lines)) |n| return lines[0..n];
        }
        return &.{};
    }

    /// Returns the number of lines, or null when they are not enough.
    fn breakLines(all: []const text.Grapheme, w: usize, lines: [][]const text.Grapheme) ?usize {
        var rest = all;
        for (lines, 1..) |*line, n| {
            var used: usize = 0;
            var end: usize = 0;
            while (end < rest.len and used + rest[end].width <= w) : (end += 1) used += rest[end].width;
            var next = end;
            if (end < rest.len) {
                // The space itself may hang over the edge.
                var i = end;
                while (i > end * 2 / 3) : (i -= 1) if (rest[i].bytes[0] == ' ') {
                    end = i;
                    next = i + 1;
                    break;
                };
            }
            line.* = rest[0..end];
            rest = rest[next..];
            if (rest.len == 0) return n;
        }
        return null;
    }

    fn general(self: *Context, win: Window, x: *const store.Torrent) void {
        const s = self.state;
        const t = self.theme;
        const p: api.Properties = if (s.details.general) |d| d.data else .{};
        const loaded = s.details.general != null;
        const w: usize = win.width;

        _ = put(win, 1, 0, if (x.name.len > 0) x.name else &x.hash, bold(.{}), w -| 2);
        const label = x.state.label();
        var at: usize = 1 + put(win, 1, 1, label, bold(t.state(x.state)), 14) + 2;
        const tail = self.fmt("  {s}  {s} of {s}", .{
            self.with(text.percent, x.progress), self.with(text.size, x.size -| x.amount_left), self.with(text.size, x.size),
        });
        if (w > at + tail.len + 12) {
            const width = @min(w - at - tail.len - 1, 60);
            self.bar(sub(win, at, 1, width, 1), x.progress, t.state(x.state), .{ .theme = t });
            at += width;
        } else at -= 2;
        _ = put(win, at, 1, tail, .{}, w -| at);

        const facts = [_]Fact{
            .{ .label = "Down", .value = self.fmt("{s}   {s}, {s}", .{ orZero(self.with(text.rate, x.dlspeed)), self.with(text.size, x.downloaded), self.limit(x.dl_limit) }), .style = t.down() },
            .{ .label = "Up", .value = self.fmt("{s}   {s}, {s}", .{ orZero(self.with(text.rate, x.upspeed)), self.with(text.size, x.uploaded), self.limit(x.up_limit) }), .style = t.up() },
            .{ .label = "Ratio", .value = self.with(text.ratio, x.ratio) },
            .{ .label = "Time left", .value = if (x.progress >= 1) "done" else self.with(text.duration, x.eta) },
            .{ .label = "Swarm", .value = self.fmt("{d} connected, {d} seeds, {d} peers", .{ p.nb_connections, p.seeds_total, p.peers_total }) },
            .{ .label = "Category", .value = if (x.category.len > 0) x.category else "–" },
            .{ .label = "Tags", .value = if (x.tags.len > 0) x.tags else "–" },
            .{ .label = "Save path", .value = x.save_path },
            .{ .label = "Added", .value = self.with(text.date, x.added_on) },
            .{ .label = "Finished", .value = self.with(text.date, p.completion_date) },
            .{ .label = "Pieces", .value = if (loaded) self.fmt("{d} of {d}, {s} each", .{ p.pieces_have, p.pieces_num, self.with(text.size, p.piece_size) }) else "…" },
            .{ .label = "Tracker", .value = if (x.tracker.len > 0) x.tracker else "–" },
            .{ .label = "Info hash", .value = &x.hash },
            .{ .label = "Wasted", .value = self.with(text.size, p.total_wasted) },
            .{ .label = "Created by", .value = p.created_by },
            .{ .label = "Comment", .value = p.comment },
        };
        // Fill the first column, then the second.
        const columns: usize = if (w >= 76) 2 else 1;
        const roomy = win.height >= 11;
        const reason = self.wrap(x.failure(), w -| 2, if (roomy) 3 else (@as(usize, win.height) -| 1) / 2);
        for (reason, 2..) |line, y| {
            var at_x: usize = 1;
            for (line) |g| {
                cell(win, at_x, y, g, t.bad());
                at_x += g.width;
            }
        }
        const first: usize = @as(usize, if (roomy) 3 else 2) + reason.len;
        const rows = @as(usize, win.height) -| first;
        if (rows == 0) return;
        const per_column = if (columns == 2) (facts.len + 1) / 2 else facts.len;
        const column_width = w / columns;
        for (facts, 0..) |f, i| {
            const y = i % per_column;
            if (y >= rows) continue;
            const x0 = 1 + (i / per_column) * column_width;
            _ = put(win, x0, first + y, f.label, t.dim(), 10);
            _ = put(win, x0 + 11, first + y, f.value, f.style, column_width -| 13);
        }
    }

    // ── Dialogs ───────────────────────────────────────────

    /// Clears a centred area and draws a frame around it.
    fn dialog(self: *Context, win: Window, title: []const u8, want_w: usize, want_h: usize, danger: bool) Window {
        const w = @min(want_w, win.width);
        const h = @min(want_h, win.height);
        const area = sub(win, (win.width - w) / 2, (win.height - h) / 2, w, h);
        // A wide character that starts just left of the dialog would cover its
        // border.
        if (area.x_off > 0) for (0..h) |y| {
            const cx = (win.width - w) / 2 - 1;
            const cy = (win.height - h) / 2 + y;
            if (win.readCell(@intCast(cx), @intCast(cy))) |old| {
                if (old.char.width == 2) cell(win, cx, cy, .{ .bytes = " ", .width = 1 }, old.style);
            }
        };
        area.clear();
        const in = self.box(area, title, true);
        if (danger) {
            // Repaint the frame in red.
            for (0..h) |y| for (0..w) |x| {
                if (x > 0 and x < w - 1 and y > 0 and y < h - 1) continue;
                var old = area.readCell(@intCast(x), @intCast(y)) orelse continue;
                old.style.fg = self.theme.bad().fg;
                area.writeCell(@intCast(x), @intCast(y), old);
            };
        }
        return in;
    }

    /// A field scrolls sideways to keep the cursor in view. Returns the columns
    /// used.
    fn field(self: *Context, win: Window, f: anytype, active: bool, placeholder: []const u8) usize {
        const w: usize = win.width;
        if (w == 0) return 0;
        const method = win.screen.width_method;
        // Keep the background that `labelled` drew.
        const plain: Style = .{ .bg = if (win.readCell(0, 0)) |c| c.style.bg else .default };
        if (f.len == 0 and placeholder.len > 0) {
            var faint = self.theme.dim();
            faint.bg = plain.bg;
            _ = put(win, 0, 0, placeholder, faint, w);
            if (active) win.showCursor(0, 0);
            return 0;
        }
        // Drop whole characters from the left until the cursor fits.
        var start: usize = 0;
        while (text.width(f.text()[start..f.cursor], method) >= w) {
            start += 1;
            while (start < f.cursor and f.buf[start] & 0xc0 == 0x80) start += 1;
        }
        const used = put(win, 0, 0, f.text()[start..], plain, w);
        if (active) win.showCursor(@intCast(text.width(f.text()[start..f.cursor], method)), 0);
        return used;
    }

    fn labelled(self: *Context, in: Window, y: usize, label: []const u8, active: bool) Window {
        const t = self.theme;
        _ = put(in, 1, y, if (active) "›" else " ", bold(t.accent()), 1);
        _ = put(in, 3, y, label, if (active) bold(t.accent()) else t.dim(), 20);
        const line = sub(in, 24, y, in.width -| 26, 1);
        line.fill(.{ .style = .{ .bg = t.color(0x1f2335) } });
        return line;
    }

    fn keys(self: *Context, in: Window, y: usize, hints: []const Hint) void {
        var x: usize = 3;
        for (hints) |h| {
            x += put(in, x, y, h[0], bold(self.theme.accent()), in.width);
            x += 1 + put(in, x + 1, y, h[1], self.theme.dim(), in.width);
            x += 3;
        }
    }

    fn modal(self: *Context, win: Window) void {
        const s = self.state;
        const t = self.theme;
        switch (s.modal) {
            .none => {},
            .settings => unreachable,
            .manage => |*m| self.manage(win, m),
            .queue => |*m| self.queue_controls(win, m),
            .tracker => |*m| self.tracker_dialog(win, m),
            .help => |*m| self.help(win, &m.scroll),
            .warnings => |*m| self.warningsDialog(win, &m.scroll),
            .login => |*m| {
                const in = self.dialog(win, "Sign in", 64, 10, false);
                _ = put(in, 3, 0, self.fmt("The daemon at {s} asks for a login.", .{s.address}), t.dim(), in.width -| 4);
                _ = self.field(self.labelled(in, 2, "User name", m.focus == 0), &m.fields[0], m.focus == 0, "");
                const line = self.labelled(in, 3, "Password", m.focus == 1);
                const hidden = self.arena.create(model.Field) catch return;
                hidden.* = .{};
                const n = std.unicode.utf8CountCodepoints(m.fields[1].text()) catch m.fields[1].len;
                for (0..@min(n, 200)) |_| hidden.insert("•");
                _ = self.field(line, hidden, m.focus == 1, "");
                if (s.connection == .signing_in)
                    _ = put(in, 3, 5, "Signing in…", t.warn(), in.width -| 4)
                else if (m.problem.len > 0) _ = put(in, 3, 5, m.problem, t.bad(), in.width -| 4);
                self.keys(in, 7, &.{ .{ "enter", "sign in" }, .{ "tab", "next field" }, .{ "esc", "quit" } });
            },
            .add => |*m| {
                const in = self.dialog(win, "Add a torrent", 84, 10, false);
                const hints = [_][]const u8{ "magnet:?xt=…  or  ~/file.torrent", "the daemon's default", "none", "separated by commas" };
                for (&m.fields, 0..) |*f, i| _ = self.field(self.labelled(in, 1 + i, @TypeOf(m.*).labels[i], m.focus == i), f, m.focus == i, hints[i]);
                const active = m.focus == 4;
                _ = put(in, 1, 5, if (active) "›" else " ", bold(t.accent()), 1);
                _ = put(in, 3, 5, "Start", if (active) bold(t.accent()) else t.dim(), 20);
                _ = put(in, 24, 5, if (m.paused) "[ ] later: add it paused" else "[x] at once", .{}, in.width);
                self.keys(in, 7, &.{ .{ "enter", "add" }, .{ "tab", "next field" }, .{ "space", "toggle" }, .{ "esc", "cancel" } });
            },
            .remove => |m| {
                const rich = m.with_data and (m.preview != null or m.preview_pending);
                const extra = m.with_data and m.preview != null and (m.preview.?.blocked.len > 0 or m.preview.?.will_keep.len > 0);
                const in = self.dialog(win, if (m.targets.count == 1) "Remove a torrent" else self.fmt("Remove {d} torrents", .{m.targets.count}), 76, if (extra) 13 else 10, m.with_data);
                self.targetName(in, m.targets);
                const choices = [_][]const u8{ "Remove from the list, keep the files", "Remove from the list and delete the files" };
                for (choices, 0..) |choice, i| {
                    const on = m.with_data == (i == 1);
                    _ = put(in, 3, 2 + i, if (on) "(•)" else "( )", if (on) bold(t.accent()) else t.dim(), 3);
                    _ = put(in, 7, 2 + i, choice, if (on) bold(.{}) else .{}, in.width);
                }
                if (m.with_data)
                    _ = put(in, 3, 5, self.fmt("Up to {s} on disk WILL BE DELETED. This cannot be undone.", .{self.with(text.size, m.targets.size)}), bold(t.bad()), in.width -| 4)
                else
                    _ = put(in, 3, 5, "No data will be deleted.", t.up(), in.width -| 4);
                if (rich) {
                    if (m.preview) |p| {
                        _ = put(in, 3, 6, self.fmt("Will delete {d} exclusive {s} ({s}); will keep {d} shared ({s}).", .{
                            p.will_delete_count,
                            if (p.will_delete_count == 1) "file" else "files",
                            self.with(text.size, p.will_delete_bytes),
                            p.will_keep_count,
                            self.with(text.size, p.will_keep_bytes),
                        }), bold(t.bad()), in.width -| 4);
                        if (extra) {
                            var y: usize = 7;
                            if (p.blocked.len > 0 and y <= 8) {
                                _ = put(in, 3, y, self.fmt("Blocked: {s} ({s})", .{ p.blocked[0].name, p.blocked[0].reason }), t.bad(), in.width -| 4);
                                y += 1;
                            }
                            if (p.will_keep.len > 0 and y <= 8) {
                                const keep = p.will_keep[0];
                                _ = put(in, 3, y, self.fmt("Kept: {s}", .{keep.path}), .{}, in.width -| 4);
                                y += 1;
                                if (y <= 8) {
                                    const owners = self.ownersText(keep.other_owners);
                                    _ = put(in, 3, y, if (owners.len > 0)
                                        self.fmt("  used by: {s}", .{owners})
                                    else
                                        self.fmt("  {s}", .{keep.reason}), t.dim(), in.width -| 4);
                                }
                            }
                        }
                    } else if (m.preview_pending) {
                        _ = put(in, 3, 6, "Checking which files will be deleted…", t.dim(), in.width -| 4);
                    }
                }
                self.keys(in, in.height -| 1, &.{ .{ "enter", if (m.with_data) "remove and delete files" else "remove, keep files" }, .{ "↑↓", "choose" }, .{ "esc", "cancel" } });
            },
            .recheck => |m| {
                const in = self.dialog(win, "Recheck", 76, 7, false);
                self.targetName(in, m.targets);
                _ = put(in, 3, 2, self.fmt("Read up to {s} from disk and compare it with the hashes?", .{self.with(text.size, m.targets.size)}), .{}, in.width -| 4);
                self.keys(in, 4, &.{ .{ "enter", "recheck" }, .{ "esc", "cancel" } });
            },
            .limits => |*m| {
                const in = self.dialog(win, if (m.targets == null) "Speed limits of the daemon" else "Speed limits of the torrent", 70, 9, false);
                if (m.targets) |x| self.targetName(in, x) else _ = put(in, 3, 0, "All torrents together. 0 means unlimited.", t.dim(), in.width -| 4);
                for ([_][]const u8{ "Download, KiB/s", "Upload, KiB/s" }, &m.fields, 0..) |label, *f, i|
                    _ = self.field(self.labelled(in, 2 + i, label, m.focus == i), f, m.focus == i, "0 (unlimited)");
                if (m.problem.len > 0) _ = put(in, 3, 5, m.problem, t.bad(), in.width -| 4);
                self.keys(in, 6, &.{ .{ "enter", "set" }, .{ "tab", "next field" }, .{ "esc", "cancel" } });
            },
            .pick => |*m| self.pick(win, m),
        }
    }

    fn tracker_dialog(self: *Context, win: Window, m: *const model.TrackerDialog) void {
        const t = self.theme;
        const title = switch (m.action) {
            .add => "Add tracker",
            .edit => "Edit tracker",
            .remove => "Remove tracker",
        };
        const in = self.dialog(win, title, 84, 9, m.action == .remove);
        _ = put(in, 3, 0, m.name, bold(.{}), in.width -| 5);
        if (m.action == .remove) {
            _ = put(in, 3, 2, "Remove this tracker from the torrent?", t.dim(), in.width -| 5);
            _ = put(in, 3, 3, m.original_url, .{}, in.width -| 5);
        } else {
            _ = put(in, 3, 2, "Tracker URL", bold(t.accent()), in.width -| 5);
            const line = sub(in, 3, 3, in.width -| 6, 1);
            line.fill(.{ .style = .{ .bg = t.color(0x1f2335) } });
            _ = self.field(line, &m.field, true, "https://tracker.example/announce");
        }
        if (m.problem.len > 0) _ = put(in, 3, 4, m.problem, t.bad(), in.width -| 5);
        const verb = switch (m.action) {
            .add => "add",
            .edit => "save",
            .remove => "remove",
        };
        self.keys(in, 6, &.{ .{ "enter", verb }, .{ "esc", "cancel" } });
    }

    fn manage(self: *Context, win: Window, m: *model.Manage) void {
        const t = self.theme;
        if (m.editing) {
            const has_preview = m.action == .move and (m.preview != null or m.preview_pending);
            const in = self.dialog(win, m.action.label(), 84, if (has_preview) 12 else 9, false);
            _ = put(in, 3, 0, m.name, bold(.{}), in.width -| 5);
            const detail = switch (m.action) {
                .rename => "Display name",
                .move => "Server directory",
                .export_torrent => "Local file path",
                .copy_magnet => unreachable,
            };
            _ = put(in, 3, 2, detail, bold(t.accent()), in.width -| 5);
            const line = sub(in, 3, 3, in.width -| 6, 1);
            line.fill(.{ .style = .{ .bg = t.color(0x1f2335) } });
            _ = self.field(line, &m.field, true, "");
            if (m.problem.len != 0) _ = put(in, 3, 4, m.problem, t.bad(), in.width -| 5);
            if (has_preview) {
                if (m.preview) |loaded| {
                    const p = loaded.data;
                    var y: usize = 5;
                    if (!p.can_move and y <= 8) {
                        _ = put(in, 3, y, self.fmt("Cannot move: {s}", .{moveReason(p.reason)}), t.bad(), in.width -| 5);
                        y += 1;
                    }
                    if (p.conflicts.len > 0 and y <= 8) {
                        const issue = p.conflicts[0];
                        _ = put(in, 3, y, self.fmt("Conflict: {s}", .{issue.path}), t.bad(), in.width -| 5);
                        y += 1;
                        if (y <= 8) {
                            const owners = self.ownersText(issue.other_owners);
                            _ = put(in, 3, y, if (owners.len > 0)
                                self.fmt("  used by: {s}", .{owners})
                            else
                                self.fmt("  {s}", .{issue.reason}), t.dim(), in.width -| 5);
                            y += 1;
                        }
                    }
                    if (p.shared_sources.len > 0 and y <= 8) {
                        const issue = p.shared_sources[0];
                        _ = put(in, 3, y, self.fmt("Shared source: {s}", .{issue.path}), t.warn(), in.width -| 5);
                        y += 1;
                        if (y <= 8) {
                            const owners = self.ownersText(issue.other_owners);
                            _ = put(in, 3, y, if (owners.len > 0)
                                self.fmt("  used by: {s}", .{owners})
                            else
                                self.fmt("  {s}", .{issue.reason}), t.dim(), in.width -| 5);
                        }
                    }
                } else if (m.preview_pending) {
                    _ = put(in, 3, 5, "Checking destination…", t.dim(), in.width -| 5);
                }
            }
            const verb = switch (m.action) {
                .rename => "rename",
                .move => "request move",
                .export_torrent => "save",
                .copy_magnet => unreachable,
            };
            self.keys(in, in.height -| 1, &.{ .{ "enter", verb }, .{ "esc", "back" } });
            return;
        }

        const in = self.dialog(win, "Torrent actions", 66, 10, false);
        _ = put(in, 3, 0, m.name, bold(.{}), in.width -| 5);
        const list = sub(in, 0, 2, in.width, in.height -| 4);
        const actions = std.enums.values(model.Manage.Action);
        const selected: usize = @backingInt(m.action);
        var top: usize = 0;
        follow(&top, selected, actions.len, list.height);
        for (actions[top..][0..@min(list.height, actions.len - top)], top..) |action_, i| {
            const line = row(list, i - top);
            const pen: Pen = .{ .theme = t, .selected = i == selected, .focused = true };
            pen.start(line);
            _ = put(line, 3, 0, self.fmt("{c}", .{action_.shortcut()}), pen.on(bold(t.accent())), 1);
            _ = put(line, 7, 0, action_.label(), pen.on(.{}), in.width -| 9);
        }
        self.keys(in, in.height -| 1, &.{ .{ "enter", "choose" }, .{ "esc", "back" } });
    }

    fn queue_controls(self: *Context, win: Window, m: *model.QueueControls) void {
        const t = self.theme;
        if (m.share) |*share| {
            const in = self.dialog(win, "Share limits", 76, 13, false);
            self.targetName(in, m.targets);
            _ = put(in, 3, 1, "-2 uses the server default. -1 means unlimited.", t.dim(), in.width -| 5);
            for ([_][]const u8{ "Ratio", "Seeding time (min)", "Inactive time (min)" }, &share.fields, 0..) |label, *field_, i|
                _ = self.field(self.labelled(in, 3 + i, label, share.focus == i), field_, share.focus == i, "Mixed or unavailable");
            const action_label = if (share.action_mixed) "Mixed (choose with ←/→)" else share.action.webapiName();
            const action_style = if (share.focus == share.fields.len) bold(t.accent()) else t.dim();
            _ = put(in, 3, 6, "Action", if (share.focus == share.fields.len) t.accent() else t.dim(), 18);
            _ = put(in, 24, 6, action_label, action_style, in.width -| 28);
            if (m.problem.len != 0) _ = put(in, 3, 8, m.problem, t.bad(), in.width -| 5);
            self.keys(in, 10, &.{ .{ "enter", "set" }, .{ "tab", "next field" }, .{ "←/→", "choose action" }, .{ "esc", "back" } });
            return;
        }

        const actions = std.enums.values(model.QueueControls.Action);
        const in = self.dialog(win, "Queue and seeding", 76, actions.len + 8, false);
        self.targetName(in, m.targets);
        const position = if (m.targets.count == 1)
            if (self.state.store.get(m.targets.hashes[0..40].*)) |torrent| torrent.priority else 0
        else
            0;
        const queue_status = if (self.state.store.queueing == false)
            "Queueing is off"
        else if (position > 0)
            self.fmt("Queue position {d}", .{position})
        else
            "Queue";
        const force = if (m.common.force_start) |on| (if (on) "on" else "off") else "mixed or unavailable";
        _ = put(in, 3, 1, self.fmt("{s}  ·  Force start {s}", .{ queue_status, force }), t.dim(), in.width -| 5);
        const limits = self.fmt("Ratio limit {s}  ·  Seeding time {s}", .{
            self.share_limit(m.common.ratio_limit, ""), self.share_limit(m.common.seeding_time_limit, " min"),
        });
        _ = put(in, 3, 2, limits, t.dim(), in.width -| 5);
        const list = sub(in, 0, 4, in.width, in.height -| 6);
        const selected: usize = @backingInt(m.action);
        var top: usize = 0;
        follow(&top, selected, actions.len, list.height);
        for (actions[top..][0..@min(list.height, actions.len - top)], top..) |action_, i| {
            const line = row(list, i - top);
            const pen: Pen = .{ .theme = t, .selected = i == selected, .focused = true };
            pen.start(line);
            _ = put(line, 3, 0, self.fmt("{c}", .{action_.shortcut()}), pen.on(bold(t.accent())), 1);
            _ = put(line, 7, 0, action_.label(m.common.super_seeding == true), pen.on(.{}), in.width -| 9);
        }
        if (m.problem.len != 0) _ = put(in, 3, in.height -| 2, m.problem, t.bad(), in.width -| 5);
        self.keys(in, in.height -| 1, &.{ .{ "enter", "choose" }, .{ "esc", "back" } });
    }

    fn share_limit(self: *Context, value: anytype, suffix: []const u8) []const u8 {
        const n = value orelse return "mixed or unavailable";
        if (n == -2) return "server default";
        if (n == -1) return "unlimited";
        return self.fmt("{d}{s}", .{ n, suffix });
    }

    fn preferences(self: *Context, win: Window, m: *settings.Screen) void {
        const t = self.theme;
        const in = self.box(win, "Server preferences", true);
        if (in.height < 5) {
            _ = put(in, 1, 0, "Enlarge terminal · esc back", t.dim(), in.width -| 2);
            return;
        }
        if (in.width >= 60) {
            var x: usize = 2;
            for (std.enums.values(settings.Group)) |group| {
                const active = group == m.group;
                x += put(in, x, 0, group.label(), if (active) bold(t.accent()) else t.dim(), in.width -| x) + 3;
            }
        } else {
            _ = put(in, 1, 0, m.group.label(), bold(t.accent()), in.width -| 2);
        }

        const list = sub(in, 0, 2, in.width, in.height -| 5);
        const items = m.group.items();
        const value_x: usize = @min(30, in.width / 2);
        const value_width = in.width -| (value_x + 2);
        if (m.values != null) {
            follow(&m.top, m.cursor, items.len, list.height);
            for (items[m.top..][0..@min(list.height, items.len - m.top)], m.top..) |item, i| {
                const line = row(list, i - m.top);
                const pen: Pen = .{ .theme = t, .selected = i == m.cursor, .focused = true };
                pen.start(line);
                if (m.changed(item)) _ = put(line, 1, 0, "*", pen.on(bold(t.warn())), 1);
                _ = put(line, 3, 0, item.label, pen.on(if (item.target == .view) t.dim() else .{}), value_x -| 4);
                if (i == m.cursor and m.editing) {
                    _ = self.field(sub(line, value_x, 0, value_width, 1), &m.editor, true, "");
                } else {
                    _ = put(line, value_x, 0, m.display(self.arena, item), pen.on(.{}), value_width);
                }
            }
        }

        const hint_y = in.height - 3;
        const status_y = in.height - 2;
        const keys_y = in.height - 1;
        const room = in.width -| 4;
        if (m.values != null) _ = put(in, 2, hint_y, m.selected().hint, t.dim(), room);
        const status = if (m.confirm_discard)
            "Press Esc again to discard unsaved changes."
        else switch (m.phase) {
            .loading => "Reading server preferences…",
            .saving => "Applying preferences…",
            .signing_in => "Signing in again…",
            .ready, .unavailable => if (m.message_len != 0)
                m.message_buf[0..m.message_len]
            else if (m.count() != 0)
                self.fmt("{d} unsaved {s}", .{ m.count(), if (m.count() == 1) "change" else "changes" })
            else
                "",
        };
        _ = put(in, 2, status_y, status, if (m.confirm_discard or m.message_bad) t.warn() else t.accent(), room);
        if (m.editing)
            self.keys(in, keys_y, &.{ .{ "enter", "stage edit" }, .{ "esc", "cancel" } })
        else if (m.phase == .ready)
            self.keys(in, keys_y, &.{ .{ "[ ]", "group" }, .{ "enter", "edit" }, .{ "w", "apply" }, .{ "esc", "back" }, .{ "r", "reload" } })
        else if (m.phase == .unavailable)
            self.keys(in, keys_y, &.{ .{ "r", "retry" }, .{ "esc", "back" } })
        else if (m.phase != .saving)
            self.keys(in, keys_y, &.{.{ "esc", "back" }});
    }

    fn ownersText(self: *Context, owners: []const api.NamedOwner) []const u8 {
        if (owners.len == 0) return "";
        var out: std.ArrayList(u8) = .empty;
        const a = self.arena;
        for (owners[0..@min(owners.len, 3)], 0..) |owner, i| {
            if (i > 0) out.appendSlice(a, ", ") catch break;
            out.appendSlice(a, owner.name) catch break;
        }
        if (owners.len > 3) out.appendSlice(a, ", …") catch {};
        return out.items;
    }

    fn targetName(self: *Context, in: Window, x: model.Targets) void {
        const w = in.width -| 4;
        if (x.count == 1) {
            _ = put(in, 3, 0, x.name, bold(.{}), w);
        } else {
            const more = self.fmt(" and {d} more", .{x.count - 1});
            const used = put(in, 3, 0, x.name, bold(.{}), w -| more.len);
            _ = put(in, 3 + used, 0, more, self.theme.dim(), more.len);
        }
    }

    fn pick(self: *Context, win: Window, m: anytype) void {
        const s = self.state;
        const t = self.theme;
        const names = s.pickNames();
        const is_category = m.what == .category;
        const first: usize = @intFromBool(is_category);
        const total = names.len + first + 1;
        const in = self.dialog(win, if (is_category) "Category" else "Tags", 60, @min(total + 6, @max(9, win.height -| 4)), false);
        self.targetName(in, m.targets);
        const list = sub(in, 0, 2, in.width, in.height -| 4);
        var top: usize = 0;
        follow(&top, if (m.typing) total - 1 else m.cursor, total, list.height);
        for (0..list.height) |y| {
            const i = top + y;
            if (i >= total) break;
            const line = row(list, y);
            if (i == total - 1) {
                if (m.typing) {
                    _ = put(line, 1, 0, "›", bold(t.accent()), 1);
                    _ = self.field(sub(line, 3, 0, in.width -| 5, 1), &m.new, true, if (is_category) "name of a new category" else "name of a new tag");
                } else _ = put(line, 3, 0, "+ new", t.dim(), 20);
                continue;
            }
            const pen: Pen = .{ .theme = t, .selected = !m.typing and i == m.cursor, .focused = true };
            pen.start(line);
            if (is_category) {
                _ = put(line, 3, 0, if (i == 0) "none" else names[i - 1], pen.on(if (i == 0) t.dim() else .{}), in.width -| 4);
            } else {
                const on = s.targetsHaveTag(names[i]);
                _ = put(line, 3, 0, if (on) "[x]" else "[ ]", pen.on(if (on) t.up() else t.dim()), 3);
                _ = put(line, 7, 0, names[i], pen.on(.{}), in.width -| 8);
            }
        }
        const y = in.height -| 1;
        if (m.typing)
            self.keys(in, y, &.{ .{ "enter", "create and set" }, .{ "↑", "list" }, .{ "esc", "cancel" } })
        else if (is_category)
            self.keys(in, y, &.{ .{ "enter", "set" }, .{ "n", "new" }, .{ "esc", "cancel" } })
        else
            self.keys(in, y, &.{ .{ "space", "toggle" }, .{ "n", "new" }, .{ "esc", "close" } });
    }

    fn wrapOverlay(self: *Context, lines: *std.ArrayList(OverlayLine), input_text: []const u8, style: Style) void {
        const width = 88;
        var current: std.ArrayList(u8) = .empty;
        var words = std.mem.tokenizeAny(u8, input_text, " \t");
        var any = false;
        while (words.next()) |word| {
            const word_width = text.width(word, .unicode);
            const separated = current.items.len > 0;
            if (separated and current.items.len + 1 + word_width > width) {
                lines.append(self.arena, .{ .text = current.items, .style = style }) catch return;
                current = .empty;
            }
            if (current.items.len > 0) current.append(self.arena, ' ') catch return;
            current.appendSlice(self.arena, word) catch return;
            any = true;
        }
        if (any) lines.append(self.arena, .{ .text = current.items, .style = style }) catch {};
    }

    fn warningsDialog(self: *Context, win: Window, scroll: *usize) void {
        const s = self.state;
        const t = self.theme;
        var lines: std.ArrayList(OverlayLine) = .empty;
        const push = struct {
            fn add(self_: *Context, list: *std.ArrayList(OverlayLine), line_text: []const u8, style: Style) void {
                list.append(self_.arena, .{ .text = line_text, .style = style }) catch {};
            }
        }.add;
        if (s.warnings) |loaded| {
            const data = loaded.data;
            const dns = data.dns;
            var dns_line = self.fmt("DNS: {s} · binding {s}", .{
                if (dns.backend.len > 0) dns.backend else "unknown",
                if (dns.binding_enforced) "enforced" else "NOT enforced",
            });
            if (dns.bind_device.len > 0) dns_line = self.fmt("{s} · device {s}", .{ dns_line, dns.bind_device });
            if (dns.bind_address.len > 0) dns_line = self.fmt("{s} · address {s}", .{ dns_line, dns.bind_address });
            push(self, &lines, dns_line, if (dns.binding_enforced) Style{} else t.warn());
            const pool = data.file_pool;
            push(self, &lines, self.fmt("File pool: {d} open of {d} · {d} waiting", .{ pool.open, pool.limit, pool.waiting }), if (pool.waiting > 0) t.warn() else t.dim());
            push(self, &lines, "", .{});
            if (data.warnings.len == 0) {
                push(self, &lines, "No active warnings.", t.good());
            } else {
                push(self, &lines, self.fmt("Active warnings ({d}):", .{data.warnings.len}), bold(t.warn()));
                const shown = @min(data.warnings.len, 32);
                for (data.warnings[0..shown]) |warning| {
                    const critical = std.mem.eql(u8, warning.severity, "critical");
                    push(self, &lines, self.fmt("[{s}] {s}", .{
                        if (warning.severity.len > 0) warning.severity else "warning",
                        if (warning.code.len > 0) warning.code else "warning",
                    }), bold(if (critical) t.bad() else t.warn()));
                    if (warning.message.len > 0) self.wrapOverlay(&lines, self.fmt("  {s}", .{warning.message}), .{});
                    if (warning.action.len > 0) self.wrapOverlay(&lines, self.fmt("  Action: {s}", .{warning.action}), t.dim());
                    push(self, &lines, "", .{});
                }
                if (data.warnings.len > shown) push(self, &lines, self.fmt("… and {d} more", .{data.warnings.len - shown}), t.dim());
            }
        } else if (s.warnings_unsupported) {
            push(self, &lines, "This daemon does not provide runtime health.", t.dim());
            push(self, &lines, "No active warnings.", t.good());
        } else {
            push(self, &lines, "Loading runtime health…", t.dim());
        }
        const in = self.dialog(win, "Warnings and runtime health", 96, @max(4, @min(lines.items.len + 3, @as(usize, win.height))), false);
        const rows = in.height -| 1;
        scroll.* = @min(scroll.*, lines.items.len -| rows);
        for (0..rows) |y| {
            const i = scroll.* + y;
            if (i >= lines.items.len) break;
            _ = put(in, 2, y, lines.items[i].text, lines.items[i].style, in.width -| 4);
        }
        self.keys(in, in.height -| 1, &.{ .{ "esc", "close" }, .{ "j/k", "scroll" } });
    }

    fn help(self: *Context, win: Window, scroll: *usize) void {
        const t = self.theme;
        const lines = [_]Hint{
            .{ "", "Move" },
            .{ "j k ↑ ↓", "one row" },
            .{ "g G home end", "first, last row" },
            .{ "ctrl-d ctrl-u", "half a page" },
            .{ "tab h l 1 2 3", "change the pane" },
            .{ "[ ]", "change the details tab" },
            .{ "", "List" },
            .{ "/", "search in name, category, tags, tracker, state" },
            .{ "s S", "next sort order, reverse" },
            .{ "m M", "mark, mark all shown" },
            .{ "esc", "drop the marks, then the filter" },
            .{ "x", "actions for the selected torrent" },
            .{ "", "Torrent, or all marked ones" },
            .{ "space", "pause or resume, or try again after an error" },
            .{ "d", "remove, with or without the files" },
            .{ "r", "recheck the data" },
            .{ "R", "ask the trackers for peers" },
            .{ "c t", "category, tags" },
            .{ "b", "speed limits" },
            .{ "Q", "queue and seeding controls" },
            .{ "", "Files tab" },
            .{ "space", "skip the file, or want it again" },
            .{ "+ -", "priority: skip, normal, high, max" },
            .{ "", "Trackers tab" },
            .{ "a e del", "add, edit or remove a tracker" },
            .{ "", "General" },
            .{ "a", "add a magnet link, URL or file (or paste one)" },
            .{ "B", "speed limits of the daemon" },
            .{ "P", "server preferences" },
            .{ "W", "active warnings and runtime health" },
            .{ "ctrl-r ctrl-l", "refresh now, repaint" },
            .{ "q", "quit" },
        };
        const in = self.dialog(win, "Keys", 68, @min(lines.len + 2, win.height -| 2), false);
        scroll.* = @min(scroll.*, lines.len -| in.height);
        for (0..in.height) |y| {
            const i = scroll.* + y;
            if (i >= lines.len) break;
            const l = lines[i];
            if (l[0].len == 0) {
                _ = put(in, 1, y, l[1], bold(t.accent()), in.width);
            } else {
                _ = put(in, 3, y, l[0], bold(.{}), 15);
                _ = put(in, 19, y, l[1], t.dim(), in.width -| 20);
            }
        }
        const outer = win.child(.{ .x_off = in.x_off - win.x_off - 1, .y_off = in.y_off - win.y_off - 1, .width = in.width + 2, .height = in.height + 2 });
        self.scrollbar(outer, 1, in.height, scroll.*, lines.len, true);
    }
};

fn moveReason(reason: []const u8) []const u8 {
    if (std.mem.eql(u8, reason, "destination_conflict")) return "destination is used by another torrent";
    if (std.mem.eql(u8, reason, "shared_source")) return "source files are shared with another torrent";
    if (std.mem.eql(u8, reason, "already_moving")) return "the torrent is already moving";
    if (std.mem.eql(u8, reason, "checking")) return "the torrent is checking its files";
    if (std.mem.eql(u8, reason, "unloadable")) return "the torrent cannot be loaded";
    if (std.mem.eql(u8, reason, "move_unfinished")) return "the last move did not finish";
    if (std.mem.eql(u8, reason, "source_not_absolute")) return "the source path is not absolute";
    if (std.mem.eql(u8, reason, "ownership_unknown")) return "file ownership cannot be determined";
    if (std.mem.eql(u8, reason, "metadata_unavailable")) return "the torrent metadata is unavailable";
    return reason;
}

fn bold(s: Style) Style {
    var out = s;
    out.bold = true;
    return out;
}

fn orZero(s: []const u8) []const u8 {
    return if (s.len == 0) "0 B/s" else s;
}
