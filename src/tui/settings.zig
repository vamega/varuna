//! The preferences editor and the WebAPI fields it exposes.
const std = @import("std");
const varuna = @import("varuna");
const input = @import("input.zig");
const Key = @import("key.zig").Key;
const preferences = varuna.daemon.preferences;
const Transport = varuna.config.TransportDisposition;
const BanList = varuna.net.ban_list.BanList;

const Allocator = std.mem.Allocator;
pub const Patch = preferences.Update;
const Field = preferences.Field;
const ReadOnly = struct {
    current_interface_address: ?[]const u8 = null,
    max_connec_per_torrent: ?u32 = null,
    bittorrent_protocol: ?u8 = null,
    piece_cache_enabled: ?u8 = null,
};

pub const Values = struct {
    writable: Patch,
    read_only: ReadOnly,

    pub fn parse(arena: Allocator, body: []const u8) !Values {
        const raw = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{
            .allocate = .alloc_always,
            .parse_numbers = false,
        });
        const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        return .{
            .writable = try std.json.parseFromValueLeaky(Patch, arena, raw, opts),
            .read_only = try std.json.parseFromValueLeaky(ReadOnly, arena, raw, opts),
        };
    }
};

pub const Item = struct {
    label: []const u8,
    target: union(enum) { edit: Field, view: std.meta.FieldEnum(ReadOnly) },
    hint: []const u8 = "",
};

fn edit(field: Field, label: []const u8, hint: []const u8) Item {
    return .{ .label = label, .target = .{ .edit = field }, .hint = hint };
}

fn view(field: std.meta.FieldEnum(ReadOnly), label: []const u8) Item {
    return .{ .label = label, .target = .{ .view = field }, .hint = "Reported by the daemon. Read only." };
}

pub const Group = enum {
    storage,
    speed,
    queue,
    seeding,
    network,
    transport,

    pub fn label(self: Group) []const u8 {
        return switch (self) {
            .storage => "Storage",
            .speed => "Speed",
            .queue => "Queue",
            .seeding => "Seeding",
            .network => "Network",
            .transport => "Transport",
        };
    }

    pub fn items(self: Group) []const Item {
        return switch (self) {
            .storage => comptime &.{
                edit(.save_path, "Default save path", "Absolute path on the server for new torrents."),
                edit(.temp_path, "Incomplete downloads path", "Absolute path on the server. Required when using a temporary path."),
                edit(.temp_path_enabled, "Use incomplete path", "Stage incomplete downloads in the temporary directory."),
                edit(.auto_tmm_enabled, "Automatic management", "Place new torrents by category when no manual path is supplied."),
                edit(.torrent_changed_tmm_enabled, "Follow category changes", "Move managed torrents when reassigned. Off switches them to manual management."),
                edit(.category_changed_tmm_enabled, "Follow category paths", "Move affected torrents when editing or removing a category. Off switches them to manual management."),
                edit(.save_path_changed_tmm_enabled, "Follow default paths", "Move affected torrents when storage defaults change. Off switches them to manual management."),
                view(.piece_cache_enabled, "Piece cache"),
            },
            .speed => comptime &.{
                edit(.dl_limit, "Download limit", "Bytes per second across all torrents. 0 is unlimited."),
                edit(.up_limit, "Upload limit", "Bytes per second across all torrents. 0 is unlimited."),
                edit(.web_seed_max_request_bytes, "Web seed request size", "Maximum bytes requested from a web seed at once."),
            },
            .queue => comptime &.{
                edit(.queueing_enabled, "Enable queueing", "Enforce the active torrent limits."),
                edit(.max_active_downloads, "Active downloads", "Maximum active downloads. -1 is unlimited."),
                edit(.max_active_uploads, "Active uploads", "Maximum active uploads. -1 is unlimited."),
                edit(.max_active_torrents, "Active torrents", "Maximum active torrents overall. -1 is unlimited."),
            },
            .seeding => comptime &.{
                edit(.max_ratio_enabled, "Limit share ratio", "Apply the selected action when a torrent reaches the ratio."),
                edit(.max_ratio, "Maximum ratio", "Upload-to-download ratio, for example 2.5."),
                edit(.max_seeding_time_enabled, "Limit seeding time", "Apply the selected action when a torrent reaches the time limit."),
                edit(.max_seeding_time, "Maximum seeding time", "Minutes spent seeding. -1 is unlimited."),
                edit(.max_inactive_seeding_time_enabled, "Limit inactive seeding", "Apply the selected action when a torrent has seeded without uploads for the limit."),
                edit(.max_inactive_seeding_time, "Maximum inactive seeding time", "Minutes spent seeding without uploads. -1 is unlimited."),
                edit(.max_ratio_act, "Action at any limit", "0 = Stop, 1 = Remove torrent, 2 = Enable super-seeding, 3 = Remove torrent and its files."),
            },
            .network => comptime &.{
                edit(.listen_port, "Peer listen port", "TCP and UDP peer port on the server (1–65535)."),
                edit(.current_network_interface, "Network interface", "Interface name on the server. Clear the field to remove the binding."),
                view(.current_interface_address, "Bound address"),
                edit(.max_connec, "Global peer limit", "Maximum peer connections across all torrents. -1 is unlimited."),
                view(.max_connec_per_torrent, "Peer limit per torrent"),
                edit(.dht, "Enable DHT", "Peer discovery via DHT. The daemon needs DHT enabled at startup."),
                edit(.pex, "Enable peer exchange", "Exchange peer addresses with connected peers."),
                edit(.banned_IPs, "Manual IP bans", "IP, CIDR or first-last range. Separate entries with semicolons or paste lines."),
            },
            .transport => comptime &.{
                edit(.encryption, "Peer encryption", "0 = Prefer, 1 = Require, 2 = Disable."),
                edit(.outgoing_tcp, "Outgoing TCP", ""),
                edit(.outgoing_utp, "Outgoing uTP", ""),
                edit(.incoming_tcp, "Incoming TCP", ""),
                edit(.incoming_utp, "Incoming uTP", ""),
                edit(.enable_utp, "TCP/uTP preset", "Toggles between TCP only and TCP plus uTP in both directions."),
                edit(.transport_disposition, "Transport bitmask", "Add 1 for outgoing TCP, 2 for outgoing uTP, 4 for incoming TCP, 8 for incoming uTP."),
                view(.bittorrent_protocol, "Protocol summary"),
            },
        };
    }
};

comptime {
    var fields: preferences.Fields = .empty;
    for (std.enums.values(Group)) |group| {
        for (group.items()) |item| if (item.target == .edit) {
            if (fields.contains(item.target.edit)) @compileError("Duplicate editable preference");
            fields.insert(item.target.edit);
        };
    }
    if (fields.count() != preferences.field_count) @compileError("The settings screen must cover every editable preference");
}

pub const Editor = input.Line([]u8);

pub const Screen = struct {
    id: u64,
    group: Group = .storage,
    cursor: usize = 0,
    top: usize = 0,
    phase: enum { loading, ready, saving, unavailable, signing_in } = .loading,
    values: ?Values = null,
    values_arena: std.heap.ArenaAllocator.State = .{},
    draft: Patch = .{},
    draft_arena: std.heap.ArenaAllocator,
    editor: Editor = .{},
    editing: bool = false,
    confirm_discard: bool = false,
    message_buf: [400]u8 = undefined,
    message_len: usize = 0,
    message_bad: bool = false,

    pub fn init(gpa: Allocator, id: u64) Screen {
        return .{ .id = id, .draft_arena = .init(gpa) };
    }

    pub fn deinit(self: *Screen, gpa: Allocator) void {
        self.values_arena.promote(gpa).deinit();
        self.draft_arena.deinit();
        gpa.free(self.editor.buf);
    }

    pub fn notice(self: *Screen, bad: bool, comptime fmt: []const u8, args: anytype) void {
        var writer: std.Io.Writer = .fixed(&self.message_buf);
        writer.print(fmt, args) catch {};
        self.message_len = writer.end;
        self.message_bad = bad;
    }

    pub fn refresh(self: *Screen, gpa: Allocator, values: Values, arena: std.heap.ArenaAllocator.State) void {
        self.values_arena.promote(gpa).deinit();
        self.values = values;
        self.values_arena = arena;
        inline for (std.enums.values(Field)) |field| {
            const name = @tagName(field);
            if (equal(@field(self.draft, name), @field(values.writable, name))) @field(self.draft, name) = null;
        }
        self.phase = .ready;
    }

    pub fn clearDraft(self: *Screen) void {
        self.draft = .{};
        _ = self.draft_arena.reset(.free_all);
    }

    pub fn count(self: *const Screen) usize {
        return self.draft.fields().count();
    }

    pub fn selected(self: *const Screen) Item {
        return self.group.items()[self.cursor];
    }

    pub fn changeGroup(self: *Screen, delta: isize) void {
        const group: isize = @backingInt(self.group);
        self.group = @fromBackingInt(@intCast(@mod(group + delta, std.enums.values(Group).len)));
        self.cursor = 0;
        self.top = 0;
    }

    fn transport(self: *const Screen) ?Transport {
        const current = (self.values orelse return null).writable;
        var result = Transport.fromBitfield(self.draft.transport_disposition orelse current.transport_disposition orelse return null);
        inline for (directions) |field| {
            const name = @tagName(field);
            if (@field(self.draft, name)) |v| @field(result, name) = v;
        }
        return result;
    }

    pub fn value(self: *const Screen, comptime field: Field) @FieldType(Patch, @tagName(field)) {
        const name = @tagName(field);
        const current = (self.values orelse return null).writable;
        // An older server can omit individual preferences.
        const original = @field(current, name) orelse return null;
        if (comptime preferences.transport_fields.contains(field)) {
            if (self.transport()) |t| return switch (field) {
                .enable_utp => t.toEnableUtp(),
                .transport_disposition => t.toBitfield(),
                else => @field(t, name),
            };
        }
        return @field(self.draft, name) orelse original;
    }

    pub fn changed(self: *const Screen, item: Item) bool {
        const current = (self.values orelse return false).writable;
        return switch (item.target) {
            .view => false,
            .edit => |field| switch (field) {
                inline else => |f| !equal(self.value(f), @field(current, @tagName(f))),
            },
        };
    }

    pub fn display(self: *const Screen, arena: Allocator, item: Item) []const u8 {
        const values = self.values orelse return "—";
        return switch (item.target) {
            .view => |key| switch (key) {
                .bittorrent_protocol => if (values.read_only.bittorrent_protocol) |mode| choice(&.{ "TCP / uTP", "TCP", "uTP" }, mode) else "—",
                .piece_cache_enabled => if (values.read_only.piece_cache_enabled) |enabled| onOff(enabled != 0) else "—",
                .current_interface_address => if (values.read_only.current_interface_address) |s| textOrUnset(s) else "—",
                .max_connec_per_torrent => if (values.read_only.max_connec_per_torrent) |n| format(arena, "{d}", .{n}) else "—",
            },
            .edit => |field| switch (field) {
                inline else => |f| if (self.value(f)) |v| switch (f) {
                    .banned_IPs => if (v.len == 0) "None" else format(arena, "{d} entries", .{1 + std.mem.countScalar(u8, v, '\n')}),
                    .max_ratio_act => choice(&.{ "Stop", "Remove torrent", "Enable super-seeding", "Remove with content" }, v),
                    .encryption => choice(&.{ "Prefer", "Require", "Disable" }, v),
                    .enable_utp => if (v) "uTP active" else "uTP off",
                    .dl_limit, .up_limit => if (v == 0) "Unlimited" else format(arena, "{d} B/s", .{v}),
                    .web_seed_max_request_bytes => format(arena, "{d} B", .{v}),
                    .max_seeding_time, .max_inactive_seeding_time => if (v < 0) "Unlimited" else format(arena, "{d} min", .{v}),
                    .max_active_downloads, .max_active_uploads, .max_active_torrents, .max_connec => if (v < 0) "Unlimited" else format(arena, "{d}", .{v}),
                    else => switch (@TypeOf(v)) {
                        bool => onOff(v),
                        []const u8 => textOrUnset(v),
                        else => format(arena, "{d}", .{v}),
                    },
                } else "—",
            },
        };
    }

    pub fn beginEdit(self: *Screen, gpa: Allocator) Allocator.Error!void {
        if (self.selected().target != .edit) return;
        switch (self.selected().target.edit) {
            inline else => |field| {
                const value_ = self.value(field) orelse {
                    self.notice(true, "This preference is unavailable on the server.", .{});
                    return;
                };
                if (@TypeOf(value_) == bool) {
                    self.stage(field, !value_);
                    self.message_len = 0;
                    return;
                }
                var buf: [400]u8 = undefined;
                const original = if (@TypeOf(value_) == []const u8) value_ else std.fmt.bufPrint(&buf, "{d}", .{value_}) catch unreachable;
                try self.reserveEditor(gpa, original.len);
                self.editor.set(original);
                if (field == .banned_IPs) std.mem.replaceScalar(u8, self.editor.buf[0..self.editor.len], '\n', ';');
                self.editing = true;
                self.message_len = 0;
            },
        }
    }

    fn reserveEditor(self: *Screen, gpa: Allocator, needed: usize) Allocator.Error!void {
        if (needed <= self.editor.buf.len) return;
        const capacity = @max(needed, self.editor.buf.len * 2 + 64);
        self.editor.buf = try gpa.realloc(self.editor.buf, capacity);
    }

    pub fn editKey(self: *Screen, gpa: Allocator, key: Key) Allocator.Error!void {
        if (key == .char) try self.reserveEditor(gpa, self.editor.len + 4);
        if (self.editor.key(key)) self.message_len = 0;
    }

    pub fn paste(self: *Screen, gpa: Allocator, bytes: []const u8) Allocator.Error!void {
        const banned = self.selected().target.edit == .banned_IPs;
        if (!banned and std.mem.indexOfAny(u8, bytes, "\r\n") != null) {
            self.notice(true, "Enter a single line for this preference.", .{});
            return;
        }
        try self.reserveEditor(gpa, self.editor.len + bytes.len);
        const start = self.editor.cursor;
        self.editor.insert(bytes);
        if (banned) {
            const pasted = self.editor.buf[start..self.editor.cursor];
            std.mem.replaceScalar(u8, pasted, '\r', ';');
            std.mem.replaceScalar(u8, pasted, '\n', ';');
        }
        self.message_len = 0;
    }

    pub fn finishEdit(self: *Screen) Allocator.Error!void {
        switch (self.selected().target.edit) {
            inline else => |field| {
                const T = Value(field);
                if (comptime T == bool) unreachable;
                const input_text = self.editor.text();
                const new = parseInput(field, input_text, self.draft_arena.allocator()) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        self.notice(true, "Invalid value. {s}", .{self.selected().hint});
                        return;
                    },
                };
                self.stage(field, new);
            },
        }
        self.editing = false;
        self.message_len = 0;
    }

    fn stage(self: *Screen, comptime field: Field, new: Value(field)) void {
        const current = self.values.?.writable;
        const name = @tagName(field);
        if (comptime preferences.transport_fields.contains(field)) {
            if (field == .enable_utp or field == .transport_disposition or self.draft.transport_disposition != null) {
                const updated = switch (field) {
                    .enable_utp => Transport.fromEnableUtp(new),
                    .transport_disposition => Transport.fromBitfield(new),
                    else => blk: {
                        var t = self.transport().?;
                        @field(t, name) = new;
                        break :blk t;
                    },
                };
                inline for (directions) |direction| @field(self.draft, @tagName(direction)) = null;
                const bits = updated.toBitfield();
                self.draft.transport_disposition = if (current.transport_disposition == bits) null else bits;
                return;
            }
        }
        @field(self.draft, name) = if (equal(@as(?@TypeOf(new), new), @field(current, name))) null else new;
    }
};

const directions = [_]Field{ .outgoing_tcp, .outgoing_utp, .incoming_tcp, .incoming_utp };

fn equal(lhs: anytype, rhs: @TypeOf(lhs)) bool {
    return if (@TypeOf(lhs) == ?[]const u8)
        if (lhs) |l| if (rhs) |r| std.mem.eql(u8, l, r) else false else rhs == null
    else
        lhs == rhs;
}

fn choice(options: []const []const u8, value: u8) []const u8 {
    return if (value < options.len) options[value] else "Unknown";
}

fn onOff(value: bool) []const u8 {
    return if (value) "On" else "Off";
}

fn textOrUnset(value: []const u8) []const u8 {
    return if (value.len == 0) "Unset" else value;
}

fn format(arena: Allocator, comptime f: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(arena, f, args) catch "";
}

fn Value(comptime field: Field) type {
    return @typeInfo(@FieldType(Patch, @tagName(field))).optional.child;
}

const InputError = Allocator.Error || std.fmt.ParseIntError || std.fmt.ParseFloatError || error{InvalidValue};

fn parseInput(comptime field: Field, text: []const u8, arena: Allocator) InputError!Value(field) {
    const T = Value(field);
    if (T == []const u8) {
        if (std.mem.indexOfScalar(u8, text, 0) != null) return error.InvalidValue;
        if (field == .banned_IPs) {
            var lines = std.mem.tokenizeAny(u8, text, ";\r\n");
            var out: std.ArrayList(u8) = .empty;
            while (lines.next()) |line| {
                const rule = std.mem.trim(u8, line, " \t");
                if (rule.len == 0) continue;
                if (BanList.parseIpStr(rule) == null and BanList.parseCidr(rule) == null and BanList.parseRange(rule) == null)
                    return error.InvalidValue;
                if (out.items.len != 0) try out.append(arena, '\n');
                try out.appendSlice(arena, rule);
            }
            return out.items;
        }
        if (field == .save_path or (field == .temp_path and text.len != 0)) {
            if (!preferences.validPath(text)) return error.InvalidValue;
        }
        return arena.dupe(u8, text);
    }
    const trimmed = std.mem.trim(u8, text, " \t");
    if (T == f64) {
        const number = try std.fmt.parseFloat(T, trimmed);
        if (!std.math.isFinite(number)) return error.InvalidValue;
        return number;
    }
    const number = try std.fmt.parseInt(T, trimmed, 10);
    switch (field) {
        .listen_port => if (number == 0) return error.InvalidValue,
        .max_ratio_act => if (number > 3) return error.InvalidValue,
        .encryption => if (number > 2) return error.InvalidValue,
        .transport_disposition => if (number > 15) return error.InvalidValue,
        .max_connec => {
            if (number >= std.math.maxInt(u32)) return error.InvalidValue;
            return if (number <= 0) -1 else number;
        },
        else => {},
    }
    return number;
}
