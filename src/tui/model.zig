//! What the client knows and how it reacts. No I/O and no drawing: events go
//! in through `key`, `paste`, `tick` and `receive`, and requests for the daemon
//! come out in `outbox`.
const std = @import("std");
const api = @import("api.zig");
const settings = @import("settings.zig");
const queue_actions = @import("queue_actions.zig");
const preferences = @import("varuna").daemon.preferences;
const input = @import("input.zig");
const store = @import("store.zig");
const Key = @import("key.zig").Key;

const Allocator = std.mem.Allocator;
const Torrent = store.Torrent;
pub const Hash = api.Hash;

pub const Pane = enum { sidebar, torrents, details };
pub const Tab = enum {
    general,
    files,
    trackers,
    peers,

    pub fn label(self: Tab) []const u8 {
        return switch (self) {
            .general => "General",
            .files => "Files",
            .trackers => "Trackers",
            .peers => "Peers",
        };
    }
};

pub const Status = enum {
    all,
    downloading,
    seeding,
    completed,
    active,
    stalled,
    paused,
    checking,
    failed,

    pub fn label(self: Status) []const u8 {
        return switch (self) {
            .all => "All",
            .downloading => "Downloading",
            .seeding => "Seeding",
            .completed => "Completed",
            .active => "Active",
            .stalled => "Stalled",
            .paused => "Paused",
            .checking => "Checking",
            .failed => "Errored",
        };
    }

    pub fn matches(self: Status, t: *const Torrent) bool {
        return switch (self) {
            .all => true,
            .downloading => switch (t.state) {
                .downloading, .stalled_down, .metadata => true,
                .queued, .checking => t.progress < 1,
                else => false,
            },
            .seeding => t.state == .seeding or t.state == .stalled_up,
            .completed => t.progress >= 1,
            .active => t.dlspeed > 0 or t.upspeed > 0,
            .stalled => t.state == .stalled_down or t.state == .stalled_up,
            .paused => t.state == .paused or t.state == .finished,
            .checking => t.state == .checking or t.state == .moving,
            .failed => t.state == .failed,
        };
    }
};

pub const Sort = enum {
    name,
    added,
    progress,
    size,
    down,
    up,
    eta,
    ratio,
    state,
    queue,

    pub fn label(self: Sort) []const u8 {
        return @tagName(self);
    }
};

pub const FilterKind = enum { status, category, tag, tracker };

/// A row of the filter pane.
pub const FilterItem = union(enum) {
    heading: []const u8,
    choice: Choice,

    pub const Choice = struct {
        kind: FilterKind,
        /// The empty name stands for "none".
        value: []const u8 = "",
        status: Status = .all,
        count: usize = 0,
    };
};

pub const Field = input.Line([2048]u8);

fn Loaded(comptime T: type) type {
    return struct {
        arena: std.heap.ArenaAllocator.State = .{},
        data: T,
        const Self = @This();
        fn deinit(self: Self, gpa: Allocator) void {
            self.arena.promote(gpa).deinit();
        }
    };
}

pub const Modal = union(enum) {
    none,
    help: struct { scroll: usize = 0 },
    warnings: struct { scroll: usize = 0 },
    settings: *settings.Screen,
    manage: Manage,
    queue: QueueControls,
    tracker: TrackerDialog,
    login: struct {
        fields: [2]Field = .{ .{}, .{} },
        focus: usize = 0,
        problem: []const u8 = "",
    },
    add: struct {
        /// Source, save path, category, tags.
        fields: [4]Field = @splat(.{}),
        focus: usize = 0,
        paused: bool = false,

        pub const labels = [_][]const u8{ "Magnet, URL or file", "Save path", "Category", "Tags" };
    },
    remove: struct {
        targets: Targets,
        with_data: bool = false,
        preview: ?api.DeletePreview = null,
        preview_arena: std.heap.ArenaAllocator.State = .{},
        preview_tag: u64 = 0,
        preview_pending: bool = false,
        preview_unavailable: bool = false,
    },
    recheck: struct { targets: Targets },
    limits: struct {
        /// Null for the limits of the whole daemon.
        targets: ?Targets,
        /// Download and upload, in KiB/s.
        fields: [2]Field = .{ .{}, .{} },
        focus: usize = 0,
        problem: []const u8 = "",
    },
    pick: struct {
        what: enum { category, tags },
        targets: Targets,
        cursor: usize = 0,
        new: Field = .{},
        typing: bool = false,
    },
};

pub const Manage = struct {
    hash: Hash,
    name: []const u8,
    action: Action = .rename,
    editing: bool = false,
    field: input.Line([std.Io.Dir.max_path_bytes]u8) = .{},
    problem: []const u8 = "",
    preview: ?Loaded(api.MovePreview) = null,
    preview_tag: u64 = 0,
    preview_pending: bool = false,
    preview_unavailable: bool = false,

    pub const Action = enum {
        rename,
        move,
        export_torrent,
        copy_magnet,

        pub fn label(self: Action) []const u8 {
            return switch (self) {
                .rename => "Rename torrent",
                .move => "Move data",
                .export_torrent => "Export .torrent",
                .copy_magnet => "Copy magnet link",
            };
        }

        pub fn shortcut(self: Action) u8 {
            return switch (self) {
                .rename => 'n',
                .move => 'm',
                .export_torrent => 'e',
                .copy_magnet => 'y',
            };
        }
    };
};

pub const QueueControls = struct {
    targets: Targets,
    common: queue_actions.Common,
    action: Action = .up,
    share: ?ShareLimits = null,
    problem: []const u8 = "",

    pub const Action = queue_actions.Action;

    pub const ShareLimits = struct {
        fields: [3]Field = @splat(.{}),
        focus: usize = 0,
        action: queue_actions.ShareLimitAction = .default,
        action_mixed: bool = false,
    };
};

pub const TrackerDialog = struct {
    action: Action,
    hash: Hash,
    name: []const u8,
    original_url: []const u8,
    field: Field = .{},
    problem: []const u8 = "",

    pub const Action = enum { add, edit, remove };
};

/// The torrents that an open dialog will act on. They are fixed when the dialog
/// opens, so a list that changes underneath cannot redirect the action.
pub const Targets = struct {
    /// Joined with "|", as the API wants them.
    hashes: []const u8,
    count: usize,
    /// Name of the first one.
    name: []const u8,
    size: i64,

    fn deinit(self: Targets, gpa: Allocator) void {
        gpa.free(self.hashes);
        gpa.free(self.name);
    }
};

pub const Connection = enum { connecting, online, offline, signing_in, needs_login };

/// Details of the selected torrent. Null means "not loaded yet".
pub const Details = struct {
    general: ?Loaded(api.Properties) = null,
    files: ?Loaded([]const api.File) = null,
    trackers: ?Loaded([]const api.Tracker) = null,
    peers: ?Loaded([]const api.Peer) = null,

    fn clear(self: *Details, gpa: Allocator) void {
        inline for (@typeInfo(Details).@"struct".field_names) |f| {
            if (@field(self, f)) |x| x.deinit(gpa);
            @field(self, f) = null;
        }
    }

    fn rows(self: *const Details, tab: Tab) usize {
        return switch (tab) {
            .general => 0,
            .files => if (self.files) |x| x.data.len else 0,
            .trackers => if (self.trackers) |x| x.data.len else 0,
            .peers => if (self.peers) |x| x.data.len else 0,
        };
    }
};

pub const poll_ms = 1000;
const detail_poll_ms = 2000;
const toast_ms = 5000;
pub const history_len = 128;

pub const State = struct {
    gpa: Allocator,
    store: store.Store,
    /// Holds `items` and `visible`. Rebuilt by `refresh`.
    derived: std.heap.ArenaAllocator,
    items: []const FilterItem = &.{},
    /// Indexes into `store.torrents`, filtered and sorted.
    visible: []const u32 = &.{},

    pane: Pane = .torrents,
    tab: Tab = .general,
    filter: FilterKind = .status,
    filter_status: Status = .all,
    filter_value: Field = .{},
    sort: Sort = .name,
    descending: bool = false,
    search: Field = .{},
    searching: bool = false,
    selected: ?Hash = null,
    cursor: usize = 0,
    detail_cursor: usize = 0,
    // Scroll positions and page sizes, maintained by the renderer.
    top: usize = 0,
    detail_top: usize = 0,
    sidebar_top: usize = 0,
    page: usize = 10,
    marked: usize = 0,

    modal: Modal = .none,
    settings_id: u64 = 0,
    details: Details = .{},

    /// Shown in the header.
    address: []const u8 = "",
    connection: Connection = .connecting,
    /// Why the connection is `offline`.
    problem_buf: [160]u8 = undefined,
    problem_len: usize = 0,
    user: Field = .{},
    password: Field = .{},
    /// `user` and `password` hold something worth trying.
    has_login: bool = false,
    login_tried: bool = false,
    /// Signed in, but no list yet.
    login_unproven: bool = false,
    /// Unanswered polls in a row.
    failures: u32 = 0,

    now: i64 = 0,
    next_sync: i64 = 0,
    sync_since: ?i64 = null,
    next_details: i64 = 0,
    details_busy: bool = false,
    warnings: ?Loaded(api.Warnings) = null,
    warnings_pending: bool = false,
    warnings_unsupported: bool = false,
    next_warnings: i64 = 0,
    preview_seq: u64 = 0,

    toast_buf: [200]u8 = undefined,
    toast_len: usize = 0,
    toast_bad: bool = false,
    toast_until: i64 = 0,

    down_history: [history_len]i64 = @splat(0),
    up_history: [history_len]i64 = @splat(0),
    samples: usize = 0,

    outbox: std.ArrayList(api.Request) = .empty,
    clipboard: ?[]const u8 = null,
    quit: bool = false,
    /// The user asked for a full repaint.
    repaint: bool = false,

    pub fn init(gpa: Allocator) State {
        return .{ .gpa = gpa, .store = .init(gpa), .derived = .init(gpa) };
    }

    pub fn deinit(self: *State) void {
        self.closeModal();
        self.clearWarnings();
        self.details.clear(self.gpa);
        if (self.clipboard) |link| self.gpa.free(link);
        for (self.outbox.items) |r| r.deinit(self.gpa);
        self.outbox.deinit(self.gpa);
        self.derived.deinit();
        self.store.deinit();
    }

    pub fn setLogin(self: *State, user: []const u8, password: []const u8) void {
        self.user.set(user);
        self.password.set(password);
        self.has_login = true;
    }

    pub fn problem(self: *const State) []const u8 {
        return self.problem_buf[0..self.problem_len];
    }

    pub fn toast(self: *const State) ?[]const u8 {
        return if (self.toast_len > 0) self.toast_buf[0..self.toast_len] else null;
    }

    fn say(self: *State, bad: bool, comptime fmt: []const u8, args: anytype) void {
        self.toast_len = printCut(&self.toast_buf, fmt, args).len;
        self.toast_bad = bad;
        self.toast_until = self.now + toast_ms;
    }

    pub fn clipboard_finished(self: *State, sent: bool) void {
        self.gpa.free(self.clipboard orelse return);
        self.clipboard = null;
        self.say(!sent, "{s}", .{if (sent) "Magnet link sent to clipboard." else "Could not send the magnet link to the terminal."});
    }

    pub fn current(self: *const State) ?*Torrent {
        return self.store.get(self.selected orelse return null);
    }

    pub fn warningCount(self: *const State) usize {
        const loaded = self.warnings orelse return 0;
        return loaded.data.warnings.len;
    }

    pub fn hasCriticalWarning(self: *const State) bool {
        const loaded = self.warnings orelse return false;
        for (loaded.data.warnings) |warning| {
            if (std.mem.eql(u8, warning.severity, "critical")) return true;
        }
        return false;
    }

    fn clearWarnings(self: *State) void {
        if (self.warnings) |loaded| {
            var old = loaded;
            old.deinit(self.gpa);
            self.warnings = null;
        }
    }

    pub fn at(self: *const State, row: usize) *Torrent {
        return &self.store.torrents.items[self.visible[row]];
    }

    pub fn isFiltered(self: *const State) bool {
        return self.search.len > 0 or self.filter != .status or self.filter_status != .all;
    }

    // ── Time and answers ──────────────────────────────────

    /// `now` is in milliseconds and never goes back.
    pub fn tick(self: *State, now: i64) Allocator.Error!void {
        self.now = now;
        if (self.toast_len > 0 and now >= self.toast_until) self.toast_len = 0;
        switch (self.connection) {
            .signing_in, .needs_login => return,
            .connecting => if (self.has_login and !self.login_tried) return self.signIn(),
            .online, .offline => {},
        }
        if (self.connection == .online and self.modal == .settings and self.modal.settings.phase == .signing_in)
            try self.loadSettings();
        if (self.sync_since == null and now >= self.next_sync) {
            self.sync_since = now;
            var r = try self.request(.sync);
            errdefer r.arena.deinit();
            try self.send(&r, .{ .path = try r.fmt("/api/v2/sync/maindata?rid={d}", .{self.store.rid}) });
        }
        if (self.connection == .online and !self.warnings_unsupported and !self.warnings_pending and now >= self.next_warnings) {
            self.warnings_pending = true;
            self.next_warnings = now + poll_ms;
            var r = try self.request(.warnings);
            errdefer r.arena.deinit();
            try self.send(&r, .{ .path = "/api/v2/varuna/warnings" });
        }
        if (self.connection == .online and !self.details_busy and now >= self.next_details) {
            const hash = self.selected orelse return;
            self.details_busy = true;
            var r = try self.request(switch (self.tab) {
                inline else => |t| @field(api.Kind, @tagName(t)),
            });
            errdefer r.arena.deinit();
            try self.send(&r, .{ .hash = hash, .path = switch (self.tab) {
                .general => try r.fmt("/api/v2/torrents/properties?hash={s}", .{hash}),
                .files => try r.fmt("/api/v2/torrents/files?hash={s}", .{hash}),
                .trackers => try r.fmt("/api/v2/torrents/trackers?hash={s}", .{hash}),
                .peers => try r.fmt("/api/v2/sync/torrentPeers?hash={s}&rid=0", .{hash}),
            } });
        }
    }

    /// Takes ownership of `response`.
    pub fn receive(self: *State, response_: api.Response) Allocator.Error!void {
        var response = response_;
        defer response.deinit(self.gpa);
        const kind = response.request.kind;
        switch (kind) {
            .sync => self.sync_since = null,
            .general, .files, .trackers, .peers => {
                self.details_busy = false;
                self.next_details = self.now + detail_poll_ms;
            },
            .warnings => self.warnings_pending = false,
            .login, .action, .export_torrent, .magnet, .delete_preview, .move_preview => {},
            .preferences, .set_preferences => if (try self.receiveSettings(&response)) return,
        }
        if (try self.receiveExtension(&response)) return;
        switch (response.result) {
            .login_ok => {
                self.login_unproven = true;
                self.has_login = true;
                self.connection = .connecting;
                self.failures = 0;
                self.store.rid = 0;
                self.next_sync = 0;
                self.next_details = 0;
                self.warnings_pending = false;
                self.warnings_unsupported = false;
                self.next_warnings = 0;
                self.clearWarnings();
                if (self.modal == .login) self.closeModal();
            },
            .login_failed => |why| {
                self.login_unproven = false;
                self.has_login = false;
                self.askLogin(why);
            },
            .denied => {
                self.warnings_pending = false;
                if (self.connection == .signing_in or self.connection == .needs_login) return;
                if (self.login_unproven) return self.askLogin("The daemon accepted the login but not the session.");
                if (self.has_login) {
                    if (kind.is_user_action()) self.say(true, "The session had ended. Signing in again; please repeat the action.", .{});
                    return self.signIn();
                }
                self.askLogin("");
            },
            .offline => |why| {
                if (kind.is_user_action()) self.say(true, "Not done: {s}", .{why});
                if (kind == .login and self.modal == .login) {
                    self.askLogin(why);
                    return;
                }
                if (kind == .sync or kind == .login) {
                    self.connection = .offline;
                    // A restarted daemon has forgotten the session, so start over.
                    self.failures +|= 1;
                    self.store.rid = 0;
                    self.problem_len = printCut(&self.problem_buf, "{s}", .{why}).len;
                    self.next_sync = self.now + retryDelay(self.failures);
                    self.store.dl_speed = 0;
                    self.store.up_speed = 0;
                    self.warnings_pending = false;
                    self.clearWarnings();
                }
            },
            .refused => |why| {
                if (kind.is_user_action()) self.say(true, "Not done: {s}", .{why});
                if (kind == .sync) {
                    self.failures +|= 1;
                    self.next_sync = self.now + retryDelay(self.failures);
                    self.store.rid = 0;
                    self.connection = .offline;
                    self.problem_len = printCut(&self.problem_buf, "{s}", .{why}).len;
                    self.clearWarnings();
                }
            },
            .sync => |data| {
                self.login_unproven = false;
                self.connection = .online;
                self.failures = 0;
                self.next_sync = self.now + poll_ms;
                try self.store.apply(data);
                if (self.modal == .queue and self.modal.queue.share == null) {
                    const m = &self.modal.queue;
                    m.common = queue_actions.Common.read(&self.store, m.targets.hashes);
                }
                self.down_history[self.samples % history_len] = self.store.dl_speed;
                self.up_history[self.samples % history_len] = self.store.up_speed;
                self.samples += 1;
                try self.refresh();
            },
            .preferences => unreachable,
            .warnings, .delete_preview, .move_preview, .unsupported => unreachable,
            .magnet => |magnet| {
                if (!std.ascii.eqlIgnoreCase(magnet.hash, &response.request.hash)) {
                    self.say(true, "Not done: the daemon did not return the selected torrent.", .{});
                    return;
                }
                const link = try self.gpa.dupe(u8, magnet.magnet_uri);
                if (self.clipboard) |old| self.gpa.free(old);
                self.clipboard = link;
            },
            .done => {
                if (response.request.note.len > 0) self.say(false, "{s}", .{response.request.note});
                self.next_sync = 0;
                self.next_details = 0;
            },
            inline .general, .files, .trackers, .peers => |data, tag| {
                const same = if (self.selected) |h| std.mem.eql(u8, &h, &response.request.hash) else false;
                if (!same) {
                    self.next_details = 0;
                    return;
                }
                const slot = &@field(self.details, @tagName(tag));
                if (slot.*) |old| {
                    if (tag == .trackers and self.tab == .trackers and self.detail_cursor < old.data.len) {
                        const url = old.data[self.detail_cursor].url;
                        for (data, 0..) |tracker, i| {
                            if (!std.mem.eql(u8, tracker.url, url)) continue;
                            self.detail_cursor = i;
                            break;
                        }
                    }
                    old.deinit(self.gpa);
                }
                slot.* = .{ .arena = response.arena, .data = data };
                response.arena = .{};
                self.detail_cursor = @min(self.detail_cursor, self.details.rows(self.tab) -| 1);
            },
        }
    }

    fn receiveExtension(self: *State, response: *api.Response) Allocator.Error!bool {
        const kind = response.request.kind;
        switch (kind) {
            .warnings => {
                if (response.result == .denied) {
                    self.warnings_pending = false;
                    return false;
                }
                switch (response.result) {
                    .warnings => |data| {
                        self.clearWarnings();
                        self.warnings = .{ .arena = response.arena, .data = data };
                        response.arena = .{};
                        self.warnings_unsupported = false;
                        self.next_warnings = self.now + poll_ms;
                    },
                    .unsupported => {
                        self.clearWarnings();
                        self.warnings_unsupported = true;
                    },
                    .offline, .refused => {
                        self.next_warnings = self.now + retryDelay(1);
                    },
                    else => {},
                }
                self.warnings_pending = false;
                return true;
            },
            .delete_preview => {
                if (self.modal == .remove and self.modal.remove.preview_tag == response.request.tag) {
                    const m = &self.modal.remove;
                    m.preview_pending = false;
                    if (response.result == .denied) return false;
                    switch (response.result) {
                        .delete_preview => |data| {
                            if (m.preview != null) {
                                var old = m.preview_arena;
                                old.promote(self.gpa).deinit();
                            }
                            m.preview = data;
                            m.preview_arena = response.arena;
                            response.arena = .{};
                            m.preview_unavailable = false;
                        },
                        .unsupported => {
                            self.clearRemovePreview(m);
                            m.preview_unavailable = true;
                        },
                        .refused, .offline => {
                            self.clearRemovePreview(m);
                            m.preview_unavailable = true;
                        },
                        else => {},
                    }
                }
                return response.result != .denied;
            },
            .move_preview => {
                const same_request = self.modal == .manage and self.modal.manage.action == .move and
                    self.modal.manage.preview_tag == response.request.tag;
                if (same_request) {
                    const m = &self.modal.manage;
                    m.preview_pending = false;
                    if (response.result == .denied) return false;
                    switch (response.result) {
                        .move_preview => |data| {
                            if (m.preview) |old| old.deinit(self.gpa);
                            m.preview = .{ .arena = response.arena, .data = data };
                            response.arena = .{};
                            m.preview_unavailable = false;
                            if (data.same_destination) {
                                m.problem = "The torrent is already at that location.";
                            } else if (data.can_move and data.conflicts.len == 0 and data.shared_sources.len == 0) {
                                try self.sendMoveAction();
                            } else {
                                m.problem = "";
                            }
                        },
                        .unsupported => try self.sendMoveAction(),
                        .refused, .offline => |why| {
                            self.say(true, "Not done: {s}", .{why});
                            m.problem = "";
                        },
                        else => {},
                    }
                }
                return response.result != .denied;
            },
            else => return false,
        }
    }

    fn askLogin(self: *State, why: []const u8) void {
        self.connection = .needs_login;
        if (self.modal != .login) {
            self.closeModal();
            self.modal = .{ .login = .{} };
            self.modal.login.fields[0].set(if (self.user.len > 0) self.user.text() else "admin");
            self.modal.login.focus = 1;
        }
        self.problem_len = printCut(&self.problem_buf, "{s}", .{why}).len;
        self.modal.login.problem = self.problem();
    }

    fn signIn(self: *State) Allocator.Error!void {
        self.connection = .signing_in;
        self.login_tried = true;
        self.sync_since = null;
        var r = try self.request(.login);
        errdefer r.arena.deinit();
        try self.send(&r, .{
            .method = .POST,
            .path = "/api/v2/auth/login",
            .body = try api.form(r.arena.allocator(), &.{
                .{ .name = "username", .value = self.user.text() },
                .{ .name = "password", .value = self.password.text() },
            }),
        });
    }

    // ── Requests ──────────────────────────────────────────

    const Draft = struct {
        kind: api.Kind,
        arena: std.heap.ArenaAllocator,

        fn fmt(self: *Draft, comptime f: []const u8, args: anytype) Allocator.Error![]const u8 {
            return std.fmt.allocPrint(self.arena.allocator(), f, args);
        }
    };

    const Rest = struct {
        method: @FieldType(api.Request, "method") = .GET,
        path: []const u8,
        old_path: ?[]const u8 = null,
        body: []const u8 = "",
        file: ?[]const u8 = null,
        export_path: ?[]const u8 = null,
        fields: []const api.Field = &.{},
        hash: Hash = @splat('0'),
        settings_id: u64 = 0,
        tag: u64 = 0,
        note: []const u8 = "",
    };

    fn request(self: *State, kind: api.Kind) Allocator.Error!Draft {
        return .{ .kind = kind, .arena = .init(self.gpa) };
    }

    fn send(self: *State, draft: *Draft, rest: Rest) Allocator.Error!void {
        try self.outbox.ensureUnusedCapacity(self.gpa, 1);
        self.outbox.appendAssumeCapacity(.{
            .kind = draft.kind,
            .arena = draft.arena.state,
            .method = rest.method,
            .path = rest.path,
            .old_path = rest.old_path,
            .body = rest.body,
            .file = rest.file,
            .export_path = rest.export_path,
            .fields = rest.fields,
            .hash = rest.hash,
            .settings_id = rest.settings_id,
            .tag = rest.tag,
            .note = rest.note,
        });
    }

    /// A POST to /api/v2/`path`. `fields` may point to temporary memory.
    fn action(self: *State, path: []const u8, old_path: ?[]const u8, note: []const u8, fields: []const api.Field) Allocator.Error!void {
        var r = try self.request(.action);
        errdefer r.arena.deinit();
        const a = r.arena.allocator();
        try self.send(&r, .{
            .method = .POST,
            .path = try r.fmt("/api/v2/{s}", .{path}),
            .old_path = if (old_path) |p| try r.fmt("/api/v2/{s}", .{p}) else null,
            .body = try api.form(a, fields),
            .note = try a.dupe(u8, note),
        });
    }

    /// The marked torrents, or else the selected one.
    fn targets(self: *State) Allocator.Error!?Targets {
        var hashes: std.ArrayList(u8) = .empty;
        errdefer hashes.deinit(self.gpa);
        var count: usize = 0;
        var bytes: i64 = 0;
        var name: []const u8 = "";
        if (self.marked > 0) {
            for (self.store.torrents.items) |*t| {
                if (!t.marked) continue;
                if (count > 0) try hashes.append(self.gpa, '|');
                try hashes.appendSlice(self.gpa, &t.hash);
                if (count == 0) name = t.name;
                bytes +|= t.size;
                count += 1;
            }
        } else if (self.current()) |t| {
            try hashes.appendSlice(self.gpa, &t.hash);
            count = 1;
            bytes = t.size;
            name = t.name;
        }
        if (count == 0) return null;
        const list = try hashes.toOwnedSlice(self.gpa);
        errdefer self.gpa.free(list);
        return .{ .hashes = list, .count = count, .size = bytes, .name = try self.gpa.dupe(u8, name) };
    }

    fn describe(buf: []u8, verb: []const u8, t: Targets) []const u8 {
        if (t.count == 1) return printCut(buf, "{s}: {s}", .{ verb, t.name });
        return printCut(buf, "{s}: {d} torrents", .{ verb, t.count });
    }

    /// Runs an action on the targets without a dialog.
    fn direct(self: *State, path: []const u8, old_path: ?[]const u8, verb: []const u8) Allocator.Error!void {
        const t = try self.targets() orelse return;
        defer t.deinit(self.gpa);
        var b: [200]u8 = undefined;
        try self.action(path, old_path, describe(&b, verb, t), &.{.{ .name = "hashes", .value = t.hashes }});
    }

    fn togglePause(self: *State) Allocator.Error!void {
        // One running torrent among the targets means "pause them all".
        var running = false;
        if (self.marked > 0) {
            for (self.store.torrents.items) |*t| {
                if (t.marked and !t.state.isStopped()) running = true;
            }
        } else if (self.current()) |t| running = !t.state.isStopped();
        if (running)
            try self.direct("torrents/stop", "torrents/pause", "Paused")
        else
            try self.direct("torrents/start", "torrents/resume", "Resumed");
    }

    // ── Derived lists ─────────────────────────────────────

    /// Rebuilds the filter pane and the visible rows. Call it after every change
    /// to the torrents, the filter, the search text or the sort order.
    pub fn refresh(self: *State) Allocator.Error!void {
        _ = self.derived.reset(.retain_capacity);
        const a = self.derived.allocator();
        const torrents = self.store.torrents.items;

        var by_status: [@typeInfo(Status).@"enum".field_names.len]usize = @splat(0);
        var categories: std.StringArrayHashMapUnmanaged(usize) = .empty;
        var tags: std.StringArrayHashMapUnmanaged(usize) = .empty;
        var trackers: std.StringArrayHashMapUnmanaged(usize) = .empty;
        for (self.store.categories.keys()) |k| try categories.put(a, k, 0);
        for (self.store.tags.keys()) |k| try tags.put(a, k, 0);
        self.marked = 0;
        for (torrents) |*t| {
            if (t.marked) self.marked += 1;
            for (&by_status, 0..) |*n, i| {
                if (@as(Status, @fromBackingInt(@intCast(i))).matches(t)) n.* += 1;
            }
            try bump(a, &categories, t.category);
            var it: TagIterator = .init(t.tags);
            var any = false;
            while (it.next()) |tag| {
                any = true;
                try bump(a, &tags, tag);
            }
            if (!any) try bump(a, &tags, "");
            try bump(a, &trackers, t.trackerHost());
        }

        var items: std.ArrayList(FilterItem) = .empty;
        try items.append(a, .{ .heading = "STATUS" });
        for (std.enums.values(Status)) |s|
            try items.append(a, .{ .choice = .{ .kind = .status, .status = s, .count = by_status[@backingInt(s)] } });
        try section(a, &items, "CATEGORIES", .category, &categories);
        try section(a, &items, "TAGS", .tag, &tags);
        try section(a, &items, "TRACKERS", .tracker, &trackers);
        self.items = items.items;
        if (self.filterRow() == null) {
            self.filter = .status;
            self.filter_status = .all;
        }

        var visible: std.ArrayList(u32) = .empty;
        for (torrents, 0..) |*t, i| {
            if (self.matches(t)) try visible.append(a, @intCast(i));
        }
        std.mem.sort(u32, visible.items, self, lessThan);
        self.visible = visible.items;

        // Follow the selected torrent. If it is gone, stay on the same row.
        var found = false;
        if (self.selected) |h| {
            for (self.visible, 0..) |i, row| if (std.mem.eql(u8, &torrents[i].hash, &h)) {
                self.cursor = row;
                found = true;
                break;
            };
        }
        if (!found) self.select(self.cursor);
    }

    fn bump(a: Allocator, map: *std.StringArrayHashMapUnmanaged(usize), name: []const u8) Allocator.Error!void {
        const e = try map.getOrPutValue(a, name, 0);
        e.value_ptr.* += 1;
    }

    fn section(a: Allocator, items: *std.ArrayList(FilterItem), heading: []const u8, kind: FilterKind, map: *std.StringArrayHashMapUnmanaged(usize)) Allocator.Error!void {
        // Nothing but "none" is no choice.
        if (map.count() == 0 or (map.count() == 1 and map.contains(""))) return;
        const Ctx = struct {
            keys: []const []const u8,
            pub fn lessThan(c: @This(), x: usize, y: usize) bool {
                return std.ascii.lessThanIgnoreCase(c.keys[x], c.keys[y]);
            }
        };
        map.sort(Ctx{ .keys = map.keys() });
        try items.append(a, .{ .heading = heading });
        for (map.keys(), map.values()) |k, n|
            try items.append(a, .{ .choice = .{ .kind = kind, .value = try a.dupe(u8, k), .count = n } });
    }

    pub fn isChosen(self: *const State, c: FilterItem.Choice) bool {
        if (c.kind != self.filter) return false;
        return if (c.kind == .status) c.status == self.filter_status else std.mem.eql(u8, c.value, self.filter_value.text());
    }

    pub fn filterRow(self: *const State) ?usize {
        for (self.items, 0..) |item, i| if (item == .choice and self.isChosen(item.choice)) return i;
        return null;
    }

    fn matches(self: *const State, t: *const Torrent) bool {
        const value = self.filter_value.text();
        const chosen = switch (self.filter) {
            .status => self.filter_status.matches(t),
            .category => std.mem.eql(u8, t.category, value),
            .tracker => std.mem.eql(u8, t.trackerHost(), value),
            .tag => hasTag(t.tags, value),
        };
        if (!chosen) return false;
        // Every word must occur somewhere.
        var words = std.mem.tokenizeScalar(u8, self.search.text(), ' ');
        while (words.next()) |w| {
            const hit = for ([_][]const u8{ t.name, t.category, t.tags, t.trackerHost(), t.state.label() }) |hay| {
                if (std.ascii.findIgnoreCase(hay, w) != null) break true;
            } else false;
            if (!hit) return false;
        }
        return true;
    }

    fn lessThan(self: *const State, x: u32, y: u32) bool {
        const a = &self.store.torrents.items[x];
        const b = &self.store.torrents.items[y];
        const o: std.math.Order = switch (self.sort) {
            .name => std.ascii.orderIgnoreCase(a.name, b.name),
            .added => std.math.order(a.added_on, b.added_on),
            .progress => orderFractions(a.progress, b.progress),
            .size => std.math.order(a.size, b.size),
            .down => std.math.order(a.dlspeed, b.dlspeed),
            .up => std.math.order(a.upspeed, b.upspeed),
            // "Unknown" is later than any time.
            .eta => std.math.order(if (a.eta < 0) std.math.maxInt(i64) else a.eta, if (b.eta < 0) std.math.maxInt(i64) else b.eta),
            .ratio => orderFractions(a.ratio, b.ratio),
            .state => std.math.order(@backingInt(a.state), @backingInt(b.state)),
            .queue => std.math.order(a.priority, b.priority),
        };
        if (o != .eq) return (o == .lt) != self.descending;
        const n = std.ascii.orderIgnoreCase(a.name, b.name);
        if (n != .eq) return n == .lt;
        return std.mem.lessThan(u8, &a.hash, &b.hash);
    }

    /// `std.math.order` has no answer for NaN. Here it is before every number.
    fn orderFractions(a: f64, b: f64) std.math.Order {
        if (a < b) return .lt;
        if (a > b) return .gt;
        return std.math.order(@intFromBool(!std.math.isNan(a)), @intFromBool(!std.math.isNan(b)));
    }

    pub fn select(self: *State, row: usize) void {
        const old = self.selected;
        self.cursor = @min(row, self.visible.len -| 1);
        self.selected = if (self.visible.len > 0) self.at(self.cursor).hash else null;
        const same = if (old) |o| if (self.selected) |n| std.mem.eql(u8, &o, &n) else false else self.selected == null;
        if (!same) {
            self.details.clear(self.gpa);
            self.detail_cursor = 0;
            self.detail_top = 0;
            self.next_details = 0;
        }
    }

    // ── Input ─────────────────────────────────────────────

    pub fn paste(self: *State, bytes: []const u8) Allocator.Error!void {
        if (self.modal == .settings and self.modal.settings.editing)
            return self.modal.settings.paste(self.gpa, bytes);
        const text = std.mem.trim(u8, bytes, " \t\r\n");
        if (self.modal == .tracker and self.modal.tracker.action != .remove) {
            const m = &self.modal.tracker;
            if (std.mem.indexOfAny(u8, text, "\r\n\x00") != null or !std.unicode.utf8ValidateSlice(text)) {
                m.problem = "Paste one tracker URL.";
            } else if (text.len > m.field.buf.len - m.field.len) {
                m.problem = "The tracker URL is too long.";
            } else {
                m.field.insert(text);
                m.problem = "";
            }
            return;
        }
        if (self.modal == .manage and self.modal.manage.editing) {
            const m = &self.modal.manage;
            if (std.mem.indexOfAny(u8, text, "\r\n\x00") != null or !std.unicode.utf8ValidateSlice(text)) {
                m.problem = "Paste a single line of text.";
            } else if (text.len > m.field.buf.len - m.field.len) {
                m.problem = "The text is too long.";
            } else {
                m.field.insert(text);
                m.problem = "";
            }
            return;
        }
        if (self.activeField()) |f| {
            // One line. Magnet links and paths have no line breaks.
            f.insert(text[0 .. std.mem.indexOfAny(u8, text, "\r\n") orelse text.len]);
            if (self.searching) try self.refresh();
            return;
        }
        if (self.modal != .none) return;
        const looks_right = std.ascii.startsWithIgnoreCase(text, "magnet:") or std.ascii.endsWithIgnoreCase(text, ".torrent");
        if (looks_right and std.mem.indexOfAny(u8, text, "\r\n") == null) {
            self.openAdd();
            self.modal.add.fields[0].insert(text);
        }
    }

    pub fn activeField(self: *State) ?*Field {
        return switch (self.modal) {
            .none => if (self.searching) &self.search else null,
            .login => |*m| &m.fields[m.focus],
            .add => |*m| if (m.focus < m.fields.len) &m.fields[m.focus] else null,
            .limits => |*m| &m.fields[m.focus],
            .pick => |*m| if (m.typing) &m.new else null,
            .queue => |*m| if (m.share) |*share| &share.fields[share.focus] else null,
            .help, .warnings, .remove, .recheck, .settings, .manage, .tracker => null,
        };
    }

    pub fn key(self: *State, k: Key) Allocator.Error!void {
        if (k == .ctrl) switch (k.ctrl) {
            'c' => {
                self.quit = true;
                return;
            },
            'l' => {
                self.repaint = true;
                return;
            },
            else => {},
        };
        if (self.modal != .none) return self.modalKey(k);
        if (self.searching) return self.searchKey(k);
        if (self.pane == .details and self.tab == .trackers) {
            if (k.is('a')) return self.open_tracker(.add);
            if (k == .enter or k.is('e')) return self.open_tracker(.edit);
            if (k == .delete) return self.open_tracker(.remove);
        }

        const rows = self.visible.len;
        switch (k) {
            .tab => self.cyclePane(1),
            .backtab => self.cyclePane(-1),
            .left => self.movePane(-1),
            .right => self.movePane(1),
            .up => try self.move(-1),
            .down => try self.move(1),
            .pgup => try self.move(-@as(isize, @intCast(self.page))),
            .pgdn => try self.move(@intCast(self.page)),
            .home => try self.move(-@as(isize, @intCast(rows + 1000000))),
            .end => try self.move(@intCast(rows + 1000000)),
            .enter => switch (self.pane) {
                .sidebar => self.pane = .torrents,
                .torrents => if (self.selected != null) {
                    self.pane = .details;
                },
                .details => if (self.tab == .files) try self.togglePriority(),
            },
            .esc => {
                if (self.pane != .torrents) {
                    self.pane = .torrents;
                } else if (self.marked > 0) {
                    for (self.store.torrents.items) |*t| t.marked = false;
                    self.marked = 0;
                } else if (self.isFiltered()) {
                    self.search.set("");
                    self.filter = .status;
                    self.filter_status = .all;
                    try self.refresh();
                }
            },
            .ctrl => |c| switch (c) {
                'd' => try self.move(@intCast(self.page / 2 + 1)),
                'u' => try self.move(-@as(isize, @intCast(self.page / 2 + 1))),
                'r' => {
                    self.next_sync = 0;
                    self.next_details = 0;
                },
                else => {},
            },
            .char => |c| switch (c) {
                'q' => self.quit = true,
                '?' => self.modal = .{ .help = .{} },
                'W' => self.modal = .{ .warnings = .{} },
                'P' => try self.openSettings(),
                'x' => try self.open_manage(),
                'Q' => try self.open_queue(),
                'j' => try self.move(1),
                'k' => try self.move(-1),
                'g' => try self.move(-@as(isize, @intCast(rows + 1000000))),
                'G' => try self.move(@intCast(rows + 1000000)),
                'h' => self.movePane(-1),
                'l' => self.movePane(1),
                '1' => self.pane = .sidebar,
                '2' => self.pane = .torrents,
                '3' => self.pane = .details,
                '[' => self.moveTab(-1),
                ']' => self.moveTab(1),
                '/' => {
                    self.searching = true;
                    self.pane = .torrents;
                },
                's', 'S' => {
                    if (c == 'S') {
                        self.descending = !self.descending;
                    } else {
                        const n = @typeInfo(Sort).@"enum".field_names.len;
                        self.sort = @fromBackingInt(@intCast((@backingInt(self.sort) + 1) % n));
                        // Start with the interesting end.
                        self.descending = switch (self.sort) {
                            .added, .size, .down, .up, .ratio => true,
                            else => false,
                        };
                    }
                    try self.refresh();
                },
                'm' => {
                    const t = self.current() orelse return;
                    t.marked = !t.marked;
                    self.marked = if (t.marked) self.marked + 1 else self.marked - 1;
                    self.pane = .torrents;
                    self.select(self.cursor + 1);
                },
                'M' => {
                    for (self.visible) |i| self.store.torrents.items[i].marked = true;
                    self.marked = 0;
                    for (self.store.torrents.items) |*t| self.marked += @intFromBool(t.marked);
                },
                'a' => self.openAdd(),
                ' ' => if (self.pane == .details and self.tab == .files) try self.togglePriority() else try self.togglePause(),
                '+', '=' => try self.stepPriority(1),
                '-' => try self.stepPriority(-1),
                'd' => if (try self.targets()) |t| {
                    self.modal = .{ .remove = .{ .targets = t } };
                },
                'r' => if (try self.targets()) |t| {
                    self.modal = .{ .recheck = .{ .targets = t } };
                },
                'R' => try self.direct("torrents/reannounce", "torrents/forceReannounce", "Asked trackers for peers"),
                'c' => if (try self.targets()) |t| {
                    self.modal = .{ .pick = .{ .what = .category, .targets = t } };
                    for (self.store.categories.keys(), 1..) |name, i| {
                        if (self.current()) |x| if (std.mem.eql(u8, name, x.category)) {
                            self.modal.pick.cursor = i;
                        };
                    }
                },
                't' => if (try self.targets()) |t| {
                    self.modal = .{ .pick = .{ .what = .tags, .targets = t, .typing = self.store.tags.count() == 0 } };
                },
                'b' => if (try self.targets()) |t| {
                    self.modal = .{ .limits = .{ .targets = t } };
                    if (self.current()) |x| self.setLimits(x.dl_limit, x.up_limit);
                },
                'B' => {
                    self.modal = .{ .limits = .{ .targets = null } };
                    self.setLimits(self.store.dl_limit, self.store.up_limit);
                },
                else => {},
            },
            else => {},
        }
    }

    fn setLimits(self: *State, down: i64, up: i64) void {
        for (&self.modal.limits.fields, [_]i64{ down, up }) |*f, v| {
            var b: [24]u8 = undefined;
            f.set(std.fmt.bufPrint(&b, "{d}", .{@divTrunc(@max(0, v), 1024)}) catch unreachable);
        }
    }

    fn openAdd(self: *State) void {
        self.modal = .{ .add = .{} };
        if (self.filter == .category) self.modal.add.fields[2].set(self.filter_value.text());
    }

    fn movePane(self: *State, by: i8) void {
        const i = @as(i8, @backingInt(self.pane)) + by;
        if (i >= 0 and i < 3) self.pane = @fromBackingInt(@intCast(i));
    }

    fn cyclePane(self: *State, by: i8) void {
        self.pane = @fromBackingInt(@intCast(@mod(@as(i8, @backingInt(self.pane)) + by, 3)));
    }

    fn moveTab(self: *State, by: i8) void {
        self.tab = @fromBackingInt(@intCast(@mod(@as(i8, @backingInt(self.tab)) + by, 4)));
        self.detail_cursor = 0;
        self.detail_top = 0;
        self.next_details = 0;
    }

    fn move(self: *State, by: isize) Allocator.Error!void {
        switch (self.pane) {
            .torrents => self.select(shift(self.cursor, by, self.visible.len)),
            .details => self.detail_cursor = shift(self.detail_cursor, by, self.details.rows(self.tab)),
            .sidebar => {
                const n = self.items.len;
                var row = shift(self.filterRow() orelse 1, by, n);
                // Headings are not choices. The first and last rows never are:
                // the list starts with one and ends without one.
                if (n > 0 and self.items[row] == .heading) row = if (by < 0 and row > 0) row - 1 else row + 1;
                if (row >= n or self.items[row] != .choice) return;
                const c = self.items[row].choice;
                self.filter = c.kind;
                self.filter_status = c.status;
                self.filter_value.set(c.value);
                self.top = 0;
                try self.refresh();
            },
        }
    }

    fn searchKey(self: *State, k: Key) Allocator.Error!void {
        switch (k) {
            .enter => self.searching = false,
            .esc => {
                self.searching = false;
                self.search.set("");
                try self.refresh();
            },
            .up => try self.move(-1),
            .down => try self.move(1),
            else => if (self.search.key(k)) try self.refresh(),
        }
    }

    // ── File priority ─────────────────────────────────────

    const priorities = [_]i64{ 0, 1, 6, 7 };

    fn togglePriority(self: *State) Allocator.Error!void {
        const f = self.currentFile() orelse return;
        try self.setPriority(f, if (f.priority == 0) 1 else 0);
    }

    fn stepPriority(self: *State, by: i8) Allocator.Error!void {
        const f = self.currentFile() orelse return;
        const at_ = std.mem.indexOfScalar(i64, &priorities, f.priority) orelse 1;
        try self.setPriority(f, priorities[shift(at_, by, priorities.len)]);
    }

    fn currentFile(self: *State) ?api.File {
        if (self.pane != .details or self.tab != .files) return null;
        const files = (self.details.files orelse return null).data;
        return if (self.detail_cursor < files.len) files[self.detail_cursor] else null;
    }

    fn setPriority(self: *State, f: api.File, priority: i64) Allocator.Error!void {
        if (priority == f.priority) return;
        var b: [3][64]u8 = undefined;
        try self.action("torrents/filePrio", null, printCut(&b[0], "File priority: {s}", .{priorityLabel(priority)}), &.{
            .{ .name = "hash", .value = &self.selected.? },
            .{ .name = "id", .value = printCut(&b[1], "{d}", .{f.index}) },
            .{ .name = "priority", .value = printCut(&b[2], "{d}", .{priority}) },
        });
    }

    // ── Dialogs ───────────────────────────────────────────

    fn closeModal(self: *State) void {
        switch (self.modal) {
            .remove => |m| {
                m.targets.deinit(self.gpa);
                if (m.preview != null) {
                    var old = m.preview_arena;
                    old.promote(self.gpa).deinit();
                }
            },
            .recheck => |m| m.targets.deinit(self.gpa),
            .limits => |m| if (m.targets) |t| t.deinit(self.gpa),
            .pick => |m| m.targets.deinit(self.gpa),
            .manage => |m| {
                self.gpa.free(m.name);
                if (m.preview) |old| old.deinit(self.gpa);
            },
            .queue => |m| m.targets.deinit(self.gpa),
            .tracker => |m| {
                self.gpa.free(m.name);
                self.gpa.free(m.original_url);
            },
            .settings => |m| {
                m.deinit(self.gpa);
                self.gpa.destroy(m);
            },
            .none, .help, .warnings, .login, .add => {},
        }
        self.modal = .none;
    }

    fn modalKey(self: *State, k: Key) Allocator.Error!void {
        var b: [200]u8 = undefined;
        switch (self.modal) {
            .none => unreachable,
            .help => |*m| switch (k) {
                .down => m.scroll += 1,
                .up => m.scroll -|= 1,
                .pgdn => m.scroll += self.page,
                .pgup => m.scroll -|= self.page,
                else => if (k.is('j')) {
                    m.scroll += 1;
                } else if (k.is('k')) {
                    m.scroll -|= 1;
                } else self.closeModal(),
            },
            .warnings => |*m| switch (k) {
                .down => m.scroll += 1,
                .up => m.scroll -|= 1,
                .pgdn => m.scroll += self.page,
                .pgup => m.scroll -|= self.page,
                else => if (k.is('j')) {
                    m.scroll += 1;
                } else if (k.is('k')) {
                    m.scroll -|= 1;
                } else self.closeModal(),
            },
            .login => |*m| switch (k) {
                .tab, .down, .backtab, .up => m.focus = 1 - m.focus,
                .enter => if (m.focus == 0) {
                    m.focus = 1;
                } else if (self.connection == .needs_login) {
                    self.user.set(m.fields[0].text());
                    self.password.set(m.fields[1].text());
                    m.problem = "";
                    try self.signIn();
                },
                .esc => self.quit = true,
                else => _ = m.fields[m.focus].key(k),
            },
            .add => |*m| switch (k) {
                .tab, .down => m.focus = (m.focus + 1) % 5,
                .backtab, .up => m.focus = (m.focus + 4) % 5,
                .esc => self.closeModal(),
                .enter => if (m.fields[0].len > 0) try self.submitAdd(),
                else => if (m.focus < 4) {
                    _ = m.fields[m.focus].key(k);
                } else if (k.is(' ')) {
                    m.paused = !m.paused;
                },
            },
            .remove => |*m| switch (k) {
                .up, .down, .tab, .backtab => try self.toggleRemoveData(),
                .enter => {
                    try self.action("torrents/delete", null, describe(&b, if (m.with_data) "Removed with its data" else "Removed, files kept", m.targets), &.{
                        .{ .name = "hashes", .value = m.targets.hashes },
                        .{ .name = "deleteFiles", .value = if (m.with_data) "true" else "false" },
                    });
                    self.closeModal();
                },
                .esc => self.closeModal(),
                else => if (k.is('j') or k.is('k') or k.is(' ')) {
                    try self.toggleRemoveData();
                } else if (k.is('n') or k.is('q')) self.closeModal(),
            },
            .recheck => |m| if (k == .enter or k.is('y')) {
                try self.action("torrents/recheck", null, describe(&b, "Rechecking", m.targets), &.{.{ .name = "hashes", .value = m.targets.hashes }});
                self.closeModal();
            } else if (k == .esc or k.is('n') or k.is('q')) self.closeModal(),
            .limits => |*m| switch (k) {
                .tab, .down, .backtab, .up => m.focus = 1 - m.focus,
                .esc => self.closeModal(),
                .enter => try self.submitLimits(),
                .char => |c| if (c >= '0' and c <= '9') {
                    _ = m.fields[m.focus].key(k);
                },
                else => _ = m.fields[m.focus].key(k),
            },
            .pick => try self.pickKey(k),
            .settings => try self.settingsKey(k),
            .manage => try self.manage_key(k),
            .queue => try self.queue_key(k),
            .tracker => try self.tracker_key(k),
        }
    }

    fn toggleRemoveData(self: *State) Allocator.Error!void {
        self.modal.remove.with_data = !self.modal.remove.with_data;
        if (self.modal.remove.with_data) try self.requestDeletePreview();
    }

    fn requestDeletePreview(self: *State) Allocator.Error!void {
        const m = &self.modal.remove;
        if (m.preview != null or m.preview_pending or m.preview_unavailable) return;
        self.preview_seq += 1;
        m.preview_tag = self.preview_seq;
        m.preview_pending = true;
        var r = try self.request(.delete_preview);
        errdefer r.arena.deinit();
        try self.send(&r, .{
            .method = .POST,
            .path = "/api/v2/varuna/torrents/delete/preview",
            .body = try api.form(r.arena.allocator(), &.{.{ .name = "hashes", .value = m.targets.hashes }}),
            .tag = m.preview_tag,
        });
    }

    fn open_tracker(self: *State, operation: TrackerDialog.Action) Allocator.Error!void {
        const torrent = self.current() orelse return;
        var url: []const u8 = "";
        if (operation != .add) {
            const loaded = self.details.trackers orelse return;
            if (self.detail_cursor >= loaded.data.len) return;
            const tracker = loaded.data[self.detail_cursor];
            if (tracker.tier < 0 or tracker.url.len == 0) {
                self.say(true, "Select a tracker URL to edit or remove.", .{});
                return;
            }
            url = tracker.url;
        }
        const name = try self.gpa.dupe(u8, torrent.name);
        errdefer self.gpa.free(name);
        self.modal = .{ .tracker = .{
            .action = operation,
            .hash = torrent.hash,
            .name = name,
            .original_url = try self.gpa.dupe(u8, url),
        } };
        const m = &self.modal.tracker;
        if (operation == .edit) {
            if (url.len <= m.field.buf.len) {
                m.field.set(url);
            } else {
                m.problem = "The current URL is too long to prefill. Enter a replacement.";
            }
        }
    }

    fn tracker_key(self: *State, k: Key) Allocator.Error!void {
        const m = &self.modal.tracker;
        switch (k) {
            .esc => self.closeModal(),
            .enter => {
                const hash: api.Field = .{ .name = "hash", .value = &m.hash };
                if (m.action == .remove) {
                    if (std.mem.indexOfAny(u8, m.original_url, "|\r\n\t") != null or
                        !std.mem.eql(u8, m.original_url, std.mem.trim(u8, m.original_url, " ")))
                    {
                        m.problem = "Edit the malformed URL before removing it.";
                        return;
                    }
                    try self.action("torrents/removeTrackers", null, "Tracker removed.", &.{
                        hash, .{ .name = "urls", .value = m.original_url },
                    });
                } else {
                    const url = std.mem.trim(u8, m.field.text(), " \t");
                    if (!valid_tracker_url(url)) {
                        m.problem = "Enter a tracker URL with a scheme and host.";
                        return;
                    }
                    if (m.action == .add) {
                        try self.action("torrents/addTrackers", null, "Tracker added.", &.{
                            hash, .{ .name = "urls", .value = url },
                        });
                    } else {
                        try self.action("torrents/editTracker", null, "Tracker updated.", &.{
                            hash, .{ .name = "origUrl", .value = m.original_url }, .{ .name = "newUrl", .value = url },
                        });
                    }
                }
                self.closeModal();
            },
            else => if (m.action != .remove and m.field.key(k)) {
                m.problem = "";
            },
        }
    }

    fn open_queue(self: *State) Allocator.Error!void {
        const selection = try self.targets() orelse return;
        self.modal = .{ .queue = .{
            .targets = selection,
            .common = queue_actions.Common.read(&self.store, selection.hashes),
        } };
    }

    fn queue_key(self: *State, key_: Key) Allocator.Error!void {
        const m = &self.modal.queue;
        if (m.share) |*share| {
            switch (key_) {
                .esc => {
                    m.share = null;
                    m.problem = "";
                },
                .tab, .down => share.focus = (share.focus + 1) % (share.fields.len + 1),
                .backtab, .up => share.focus = (share.focus + share.fields.len) % (share.fields.len + 1),
                .enter => try self.save_share_limits(),
                .left, .right => {
                    if (share.focus == share.fields.len) {
                        const actions = std.enums.values(queue_actions.ShareLimitAction);
                        const index: usize = @backingInt(share.action);
                        share.action = actions[
                            if (key_ == .right)
                                (index + 1) % actions.len
                            else
                                (index + actions.len - 1) % actions.len
                        ];
                        share.action_mixed = false;
                        m.problem = "";
                    } else if (share.fields[share.focus].key(key_)) {
                        m.problem = "";
                    }
                },
                else => if (share.focus < share.fields.len and share.fields[share.focus].key(key_)) {
                    m.problem = "";
                },
            }
            return;
        }
        const actions = std.enums.values(QueueControls.Action);
        const row: usize = @backingInt(m.action);
        m.problem = "";
        if (key_ == .esc) return self.closeModal();
        if (key_ == .up or key_.is('k')) {
            m.action = actions[row -| 1];
        } else if (key_ == .down or key_.is('j')) {
            m.action = actions[@min(row + 1, actions.len - 1)];
        } else if (key_ == .enter) {
            try self.choose_queue();
        } else if (key_ == .char) {
            for (actions) |action_| {
                if (key_.char != action_.shortcut()) continue;
                m.action = action_;
                return self.choose_queue();
            }
        }
    }

    fn choose_queue(self: *State) Allocator.Error!void {
        const m = &self.modal.queue;
        if (m.action.reorder_path()) |path| {
            if (self.store.queueing == false) {
                m.problem = "Enable queueing in server preferences (P) to change the order.";
                return;
            }
            const hashes = try queue_actions.ordered_hashes(self.gpa, &self.store, m.targets.hashes, m.action);
            defer self.gpa.free(hashes);
            if (hashes.len == 0) {
                m.problem = "No selected torrent can move in that direction.";
                return;
            }
            try self.action(path, null, "Queue order updated.", &.{.{ .name = "hashes", .value = hashes }});
        } else switch (m.action) {
            .force_start, .normal_start => {
                const forced = m.action == .force_start;
                try self.action("torrents/setForceStart", null, if (forced) "Force start requested." else "Normal start requested.", &.{
                    .{ .name = "hashes", .value = m.targets.hashes }, .{ .name = "value", .value = if (forced) "true" else "false" },
                });
            },
            .super_seeding => {
                const enabled = m.common.super_seeding != true;
                try self.action("torrents/setSuperSeeding", null, if (enabled) "Super-seeding enabled." else "Super-seeding disabled.", &.{
                    .{ .name = "hashes", .value = m.targets.hashes }, .{ .name = "value", .value = if (enabled) "true" else "false" },
                });
            },
            .share_limits => {
                m.share = .{};
                m.share.?.action = m.common.share_limit_action orelse .default;
                m.share.?.action_mixed = m.common.share_limit_action == null;
                var buf: [64]u8 = undefined;
                if (m.common.ratio_limit) |v| {
                    const value = std.fmt.bufPrint(&buf, "{d}", .{v}) catch
                        std.fmt.bufPrint(&buf, "{e}", .{v}) catch unreachable;
                    m.share.?.fields[0].set(value);
                }
                if (m.common.seeding_time_limit) |v|
                    m.share.?.fields[1].set(std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable);
                if (m.common.inactive_seeding_time_limit) |v|
                    m.share.?.fields[2].set(std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable);
                return;
            },
            .up, .down, .top, .bottom => unreachable,
        }
        self.closeModal();
    }

    fn save_share_limits(self: *State) Allocator.Error!void {
        const m = &self.modal.queue;
        const share = &m.share.?;
        if (share.action_mixed) {
            m.problem = "Choose an action for the selected torrents.";
            share.focus = share.fields.len;
            return;
        }
        const ratio_text = std.mem.trim(u8, share.fields[0].text(), " \t");
        const time_text = std.mem.trim(u8, share.fields[1].text(), " \t");
        const inactive_text = std.mem.trim(u8, share.fields[2].text(), " \t");
        const ratio = std.fmt.parseFloat(f64, ratio_text) catch std.math.nan(f64);
        if (!std.math.isFinite(ratio) or (ratio < 0 and ratio != -1 and ratio != -2)) {
            m.problem = "Ratio must be -2, -1, or a non-negative number.";
            share.focus = 0;
            return;
        }
        const minutes = std.fmt.parseInt(i64, time_text, 10) catch -3;
        if (minutes < -2) {
            m.problem = "Seeding time must be -2, -1, or whole minutes.";
            share.focus = 1;
            return;
        }
        const inactive_minutes = std.fmt.parseInt(i64, inactive_text, 10) catch -3;
        if (inactive_minutes < -2) {
            m.problem = "Inactive seeding time must be -2, -1, or whole minutes.";
            share.focus = 2;
            return;
        }
        try self.action("torrents/setShareLimits", null, "Share limits updated.", &.{
            .{ .name = "hashes", .value = m.targets.hashes },
            .{ .name = "ratioLimit", .value = ratio_text },
            .{ .name = "seedingTimeLimit", .value = time_text },
            .{ .name = "inactiveSeedingTimeLimit", .value = inactive_text },
            .{ .name = "shareLimitAction", .value = share.action.webapiName() },
        });
        self.closeModal();
    }

    fn open_manage(self: *State) Allocator.Error!void {
        const torrent = self.current() orelse return;
        // The hash goes in a query string and in the suggested local filename.
        for (torrent.hash) |c| {
            if (!std.ascii.isHex(c)) {
                self.say(true, "The selected torrent has an invalid hash.", .{});
                return;
            }
        }
        const name = if (torrent.name.len == 0) &torrent.hash else torrent.name;
        self.modal = .{ .manage = .{ .hash = torrent.hash, .name = try self.gpa.dupe(u8, name) } };
    }

    fn clearManagePreview(self: *State, m: anytype) void {
        if (m.preview) |old| old.deinit(self.gpa);
        m.preview = null;
        m.preview_tag = 0;
        m.preview_pending = false;
    }

    fn clearRemovePreview(self: *State, m: anytype) void {
        if (m.preview != null) {
            var old = m.preview_arena;
            old.promote(self.gpa).deinit();
        }
        m.preview = null;
        m.preview_arena = .{};
        m.preview_tag = 0;
        m.preview_pending = false;
    }

    fn manage_key(self: *State, k: Key) Allocator.Error!void {
        const m = &self.modal.manage;
        if (m.editing) {
            switch (k) {
                .esc => m.editing = false,
                .enter => try self.submit_manage(),
                else => if (m.field.key(k)) {
                    m.problem = "";
                    self.clearManagePreview(m);
                },
            }
            return;
        }
        const actions = std.enums.values(Manage.Action);
        const row: usize = @backingInt(m.action);
        switch (k) {
            .esc => self.closeModal(),
            .up => m.action = actions[row -| 1],
            .down => m.action = actions[@min(row + 1, actions.len - 1)],
            .enter => try self.choose_manage(),
            .char => |c| {
                if (c == 'j') {
                    m.action = actions[@min(row + 1, actions.len - 1)];
                } else if (c == 'k') {
                    m.action = actions[row -| 1];
                } else {
                    for (actions) |action_| {
                        if (c != action_.shortcut()) continue;
                        m.action = action_;
                        return self.choose_manage();
                    }
                }
            },
            else => {},
        }
    }

    fn choose_manage(self: *State) Allocator.Error!void {
        const m = &self.modal.manage;
        if (m.action == .copy_magnet) {
            var r = try self.request(.magnet);
            errdefer r.arena.deinit();
            try self.send(&r, .{ .path = try r.fmt("/api/v2/torrents/info?hashes={s}", .{m.hash}), .hash = m.hash });
            self.closeModal();
            return;
        }
        const torrent = self.store.get(m.hash);
        var filename: [48]u8 = undefined;
        const initial = switch (m.action) {
            .rename => if (torrent) |t| t.name else m.name,
            .move => if (torrent) |t| t.save_path else "",
            .export_torrent => std.fmt.bufPrint(&filename, "{s}.torrent", .{m.hash}) catch unreachable,
            .copy_magnet => unreachable,
        };
        self.clearManagePreview(m);
        m.preview_unavailable = false;
        m.field.set(initial);
        m.problem = "";
        m.editing = true;
    }

    fn submit_manage(self: *State) Allocator.Error!void {
        const m = &self.modal.manage;
        const value = m.field.text();
        if (std.mem.trim(u8, value, " \t").len == 0 or std.mem.indexOfAny(u8, value, "\r\n\x00") != null) {
            m.problem = "Enter a value on one line.";
            return;
        }
        switch (m.action) {
            .rename => try self.action("torrents/rename", null, "Torrent renamed.", &.{
                .{ .name = "hash", .value = &m.hash }, .{ .name = "name", .value = value },
            }),
            .move => {
                const location = std.mem.trim(u8, value, " \t");
                if (!preferences.validPath(location)) {
                    m.problem = "Enter an absolute directory on the server.";
                    return;
                }
                try self.requestMovePreview(location);
                return;
            },
            .export_torrent => {
                if (std.mem.endsWith(u8, value, "/") or value.len >= std.Io.Dir.max_path_bytes) {
                    m.problem = "Enter a local file path.";
                    return;
                }
                var r = try self.request(.export_torrent);
                errdefer r.arena.deinit();
                try self.send(&r, .{
                    .path = try r.fmt("/api/v2/torrents/export?hash={s}", .{m.hash}),
                    .export_path = try r.arena.allocator().dupe(u8, value),
                    .note = try r.fmt("Saved .torrent to {s}", .{value}),
                });
            },
            .copy_magnet => unreachable,
        }
        self.closeModal();
    }

    fn requestMovePreview(self: *State, location: []const u8) Allocator.Error!void {
        const m = &self.modal.manage;
        if (m.preview_unavailable) return self.sendMoveAction();
        if (m.preview) |old| old.deinit(self.gpa);
        m.preview = null;
        self.preview_seq += 1;
        m.preview_tag = self.preview_seq;
        m.preview_pending = true;
        m.problem = "";
        var r = try self.request(.move_preview);
        errdefer r.arena.deinit();
        try self.send(&r, .{
            .method = .POST,
            .path = "/api/v2/varuna/torrents/move/preview",
            .body = try api.form(r.arena.allocator(), &.{
                .{ .name = "hashes", .value = &m.hash },
                .{ .name = "location", .value = location },
            }),
            .tag = m.preview_tag,
        });
    }

    fn sendMoveAction(self: *State) Allocator.Error!void {
        const m = &self.modal.manage;
        const location = std.mem.trim(u8, m.field.text(), " \t");
        try self.action("torrents/setLocation", null, "Move requested. Check the torrent status.", &.{
            .{ .name = "hashes", .value = &m.hash }, .{ .name = "location", .value = location },
        });
        self.closeModal();
    }

    fn openSettings(self: *State) Allocator.Error!void {
        const screen = try self.gpa.create(settings.Screen);
        self.settings_id +%= 1;
        screen.* = .init(self.gpa, self.settings_id);
        self.modal = .{ .settings = screen };
        try self.loadSettings();
    }

    fn loadSettings(self: *State) Allocator.Error!void {
        const screen = self.modal.settings;
        var r = try self.request(.preferences);
        errdefer r.arena.deinit();
        try self.send(&r, .{ .path = "/api/v2/app/preferences", .settings_id = screen.id });
        screen.phase = .loading;
    }

    fn saveSettings(self: *State) Allocator.Error!void {
        const screen = self.modal.settings;
        if (screen.count() == 0) return;
        var r = try self.request(.set_preferences);
        errdefer r.arena.deinit();
        const a = r.arena.allocator();
        const json = try std.json.Stringify.valueAlloc(a, screen.draft, .{ .emit_null_optional_fields = false });
        try self.send(&r, .{
            .method = .POST,
            .path = "/api/v2/app/setPreferences",
            .body = try api.form(a, &.{.{ .name = "json", .value = json }}),
            .settings_id = screen.id,
        });
        screen.phase = .saving;
        screen.message_len = 0;
    }

    /// A reply to an earlier opening of the settings screen has no effect.
    /// Return false for auth failures so the usual sign-in flow handles them.
    fn receiveSettings(self: *State, response: *api.Response) Allocator.Error!bool {
        if (self.modal != .settings or self.modal.settings.id != response.request.settings_id) return true;
        const screen = self.modal.settings;
        switch (response.result) {
            .preferences => |values| {
                screen.refresh(self.gpa, values, response.arena);
                response.arena = .{};
            },
            .done => {
                screen.clearDraft();
                screen.notice(false, "Preferences applied.", .{});
                self.next_sync = 0;
                try self.loadSettings();
            },
            .denied => {
                screen.phase = .signing_in;
                screen.notice(true, "Session expired. Review your changes before applying again.", .{});
                return false;
            },
            .refused, .offline => |why| {
                if (response.request.kind == .set_preferences) {
                    screen.notice(true, "{s}", .{why});
                    // Persistence errors and lost answers can follow a live update.
                    try self.loadSettings();
                } else {
                    screen.phase = .unavailable;
                    if (screen.message_len == 0 or !screen.message_bad)
                        screen.notice(true, "Could not read preferences: {s}", .{why});
                }
            },
            else => unreachable,
        }
        return true;
    }

    fn settingsKey(self: *State, k: Key) Allocator.Error!void {
        const screen = self.modal.settings;
        if (screen.phase == .saving) return;
        if (screen.editing) {
            switch (k) {
                .esc => {
                    screen.editing = false;
                    screen.message_len = 0;
                },
                .enter => try screen.finishEdit(),
                else => try screen.editKey(self.gpa, k),
            }
            return;
        }
        if (k == .esc) {
            if (screen.count() == 0 or screen.confirm_discard) {
                self.closeModal();
            } else {
                screen.confirm_discard = true;
            }
            return;
        }
        screen.confirm_discard = false;
        if (screen.phase == .loading or screen.phase == .signing_in) return;
        if (k.is('r')) {
            screen.message_len = 0;
            return self.loadSettings();
        }
        if (screen.phase != .ready) return;
        const last = screen.group.items().len - 1;
        switch (k) {
            .tab, .right => screen.changeGroup(1),
            .backtab, .left => screen.changeGroup(-1),
            .up => screen.cursor -|= 1,
            .down => screen.cursor = @min(last, screen.cursor + 1),
            .home => screen.cursor = 0,
            .end => screen.cursor = last,
            .enter => try screen.beginEdit(self.gpa),
            .ctrl => |c| if (c == 's') try self.saveSettings(),
            .char => |c| switch (c) {
                '[' => screen.changeGroup(-1),
                ']' => screen.changeGroup(1),
                'j' => screen.cursor = @min(last, screen.cursor + 1),
                'k' => screen.cursor -|= 1,
                'g' => screen.cursor = 0,
                'G' => screen.cursor = last,
                'w' => try self.saveSettings(),
                else => {},
            },
            else => {},
        }
    }

    fn submitAdd(self: *State) Allocator.Error!void {
        const m = &self.modal.add;
        const source = std.mem.trim(u8, m.fields[0].text(), " '\"");
        const is_hash = (source.len == 40 or source.len == 64) and for (source) |c| {
            if (!std.ascii.isHex(c)) break false;
        } else true;
        const is_url = for ([_][]const u8{ "magnet:", "http://", "https://" }) |p| {
            if (std.ascii.startsWithIgnoreCase(source, p)) break true;
        } else false;

        var r = try self.request(.action);
        errdefer r.arena.deinit();
        const a = r.arena.allocator();
        var fields: std.ArrayList(api.Field) = .empty;
        if (is_url) try fields.append(a, .{ .name = "urls", .value = try a.dupe(u8, source) });
        if (is_hash) try fields.append(a, .{ .name = "urls", .value = try r.fmt("magnet:?xt=urn:{s}{s}", .{ if (source.len == 40) "btih:" else "btmh:1220", source }) });
        for ([_][]const u8{ "savepath", "category", "tags" }, m.fields[1..]) |name, *f| {
            if (f.len > 0) try fields.append(a, .{ .name = name, .value = try a.dupe(u8, f.text()) });
        }
        // The name before and after qBittorrent 5.
        for ([_][]const u8{ "paused", "stopped" }) |name|
            try fields.append(a, .{ .name = name, .value = if (m.paused) "true" else "false" });
        const by_file = !is_url and !is_hash;
        try self.send(&r, .{
            .method = .POST,
            .path = "/api/v2/torrents/add",
            .file = if (by_file) try a.dupe(u8, source) else null,
            .fields = if (by_file) fields.items else &.{},
            .body = if (by_file) "" else try api.form(a, fields.items),
            .note = "Added",
        });
        self.closeModal();
    }

    fn submitLimits(self: *State) Allocator.Error!void {
        const m = &self.modal.limits;
        const names = [_][]const u8{ "setDownloadLimit", "setUploadLimit" };
        var values: [2]i64 = undefined;
        for (&values, &m.fields) |*v, *f| {
            const kib = if (f.len == 0) 0 else std.fmt.parseInt(i64, f.text(), 10) catch -1;
            if (kib < 0 or kib > 1 << 30) {
                m.problem = "Enter whole numbers of KiB/s.";
                return;
            }
            v.* = kib * 1024;
        }
        var b: [3][200]u8 = undefined;
        for (names, values, 0..) |name, v, i| {
            const say_it = if (i == 0) "" else if (m.targets) |t| describe(&b[2], "Limits set", t) else "Limits of the daemon set";
            const path = printCut(&b[0], "{s}/{s}", .{ if (m.targets == null) "transfer" else "torrents", name });
            const n: api.Field = .{ .name = "limit", .value = printCut(&b[1], "{d}", .{v}) };
            if (m.targets) |t|
                try self.action(path, null, say_it, &.{ .{ .name = "hashes", .value = t.hashes }, n })
            else
                try self.action(path, null, say_it, &.{n});
        }
        self.closeModal();
    }

    /// Rows of the category dialog: "none", the categories, "new". Rows of the
    /// tag dialog: the tags, "new".
    pub fn pickNames(self: *const State) []const []const u8 {
        return if (self.modal.pick.what == .category) self.store.categories.keys() else self.store.tags.keys();
    }

    /// Whether every target has this tag.
    pub fn targetsHaveTag(self: *const State, tag: []const u8) bool {
        var it = std.mem.splitScalar(u8, self.modal.pick.targets.hashes, '|');
        while (it.next()) |h| {
            if (h.len != 40) continue;
            const t = self.store.get(h[0..40].*) orelse continue;
            if (!hasTag(t.tags, tag)) return false;
        }
        return true;
    }

    fn pickKey(self: *State, k: Key) Allocator.Error!void {
        const m = &self.modal.pick;
        const names = self.pickNames();
        const first: usize = if (m.what == .category) 1 else 0;
        const last = names.len + first;
        var b: [200]u8 = undefined;
        if (m.typing) switch (k) {
            .esc => return self.closeModal(),
            .up => {
                m.typing = false;
                m.cursor = last -| 1;
                return;
            },
            .enter => {
                const name = std.mem.trim(u8, m.new.text(), " ");
                if (name.len == 0) return;
                switch (m.what) {
                    .category => {
                        // Setting an unknown category fails, so create it first.
                        try self.action("torrents/createCategory", null, "", &.{ .{ .name = "category", .value = name }, .{ .name = "savePath", .value = "" } });
                        try self.setCategory(name);
                    },
                    .tags => try self.action("torrents/addTags", null, describe(&b, "Tagged", m.targets), &.{
                        .{ .name = "hashes", .value = m.targets.hashes }, .{ .name = "tags", .value = name },
                    }),
                }
                return self.closeModal();
            },
            else => {
                _ = m.new.key(k);
                return;
            },
        };
        if (k == .esc or k.is('q')) return self.closeModal();
        if (k == .up or k.is('k')) m.cursor -|= 1;
        if (k == .down or k.is('j')) m.cursor += 1;
        if (k.is('n')) m.cursor = last;
        m.cursor = @min(m.cursor, last);
        if (m.cursor == last) {
            m.typing = true;
            return;
        }
        if (k != .enter and !k.is(' ')) return;
        if (m.what == .category) {
            try self.setCategory(if (m.cursor == 0) "" else names[m.cursor - 1]);
            return self.closeModal();
        }
        const tag = names[m.cursor];
        const had = self.targetsHaveTag(tag);
        try self.action(if (had) "torrents/removeTags" else "torrents/addTags", null, describe(&b, if (had) "Tag removed" else "Tagged", m.targets), &.{
            .{ .name = "hashes", .value = m.targets.hashes }, .{ .name = "tags", .value = tag },
        });
        if (k == .enter) self.closeModal();
    }

    fn setCategory(self: *State, name: []const u8) Allocator.Error!void {
        var b: [200]u8 = undefined;
        const t = self.modal.pick.targets;
        try self.action("torrents/setCategory", null, describe(&b, "Category set", t), &.{
            .{ .name = "hashes", .value = t.hashes }, .{ .name = "category", .value = name },
        });
    }
};

fn valid_tracker_url(url: []const u8) bool {
    for (url) |c| if (std.ascii.isControl(c) or std.ascii.isWhitespace(c) or c == '|') return false;
    const uri = std.Uri.parse(url) catch return false;
    return uri.host != null;
}

pub fn priorityLabel(p: i64) []const u8 {
    return switch (p) {
        0 => "skip",
        1 => "normal",
        6 => "high",
        7 => "max",
        else => "mixed",
    };
}

pub const TagIterator = struct {
    it: std.mem.SplitIterator(u8, .scalar),

    pub fn init(tags: []const u8) TagIterator {
        return .{ .it = std.mem.splitScalar(u8, tags, ',') };
    }

    pub fn next(self: *TagIterator) ?[]const u8 {
        while (self.it.next()) |raw| {
            const tag = std.mem.trim(u8, raw, " ");
            if (tag.len > 0) return tag;
        }
        return null;
    }
};

/// The empty tag means "has no tags".
fn hasTag(tags: []const u8, wanted: []const u8) bool {
    var it: TagIterator = .init(tags);
    if (wanted.len == 0) return it.next() == null;
    while (it.next()) |t| if (std.mem.eql(u8, t, wanted)) return true;
    return false;
}

fn shift(value: usize, by: isize, len: usize) usize {
    if (len == 0) return 0;
    const v = if (by < 0) value -| @abs(by) else value +| @abs(by);
    return @min(v, len - 1);
}

fn retryDelay(failures: u32) i64 {
    return @min(@as(i64, 10_000), @as(i64, 500) << @intCast(@min(failures, 5)));
}

/// Formats into `buf` and cuts what does not fit, at a character boundary.
fn printCut(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.print(fmt, args) catch {
        var end = w.end;
        while (end > 0 and buf[end - 1] & 0xc0 == 0x80) end -= 1;
        if (end > 0 and buf[end - 1] >= 0xc0) end -= 1;
        return buf[0..end];
    };
    return w.buffered();
}
