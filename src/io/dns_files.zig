//! One local resolver configuration shared by the HTTP and UDP channels.
//! Results and search suffixes borrow the file buffers until the next tick.
//! Never pass these buffers to an asynchronous operation.
const std = @import("std");
const linux = std.os.linux;
const posix = @import("posix_compat");
const net = @import("net_compat");
const Source = @import("bound_socket.zig").Source;
const ifc = @import("io_interface.zig");
const resolv = @import("dns_resolv_conf.zig");
const Allocator = std.mem.Allocator;
const log = @import("../logging.zig").scoped(.dns);

pub const Snapshot = struct {
    hosts: Hosts = .{},
    settings: Settings = .{},
    ready: bool = false,
    generation: u64 = 0,
};

/// Case-insensitive aliases. The first address wins, unless the binding
/// requires the other family. A hosts entry never falls through to DNS.
pub const Hosts = struct {
    const max_bytes = 4 * 1024 * 1024;
    const Entry = struct {
        first: net.Address,
        other: ?net.Address = null,
    };
    names: std.StringHashMapUnmanaged(Entry) = .empty,

    pub fn deinit(self: *Hosts, a: Allocator) void {
        self.names.deinit(a);
    }

    /// The table borrows its keys from the buffer, which we lowercase in place.
    pub fn addLines(self: *Hosts, a: Allocator, bytes: []u8) !void {
        _ = std.ascii.lowerString(bytes, bytes);
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            const text = line[0 .. std.mem.indexOfScalar(u8, line, '#') orelse line.len];
            var words = std.mem.tokenizeAny(u8, text, " \t\r");
            const ip = words.next() orelse continue;
            const address = net.Address.parseIp(ip, 0) catch continue;
            while (words.next()) |alias| {
                const key = std.mem.cutSuffix(u8, alias, ".") orelse alias;
                if (key.len == 0 or key.len > 253 or std.mem.indexOfScalar(u8, key, 0) != null) continue;
                const entry = try self.names.getOrPut(a, key);
                if (!entry.found_existing) {
                    entry.value_ptr.* = .{ .first = address };
                    if (self.names.count() > 65536) return error.TooManyHostNames;
                } else if (address.any.family != entry.value_ptr.first.any.family and entry.value_ptr.other == null) {
                    entry.value_ptr.other = address;
                }
            }
        }
    }

    pub fn lookup(self: *const Hosts, host: []const u8, port: u16, source: ?*const Source) ?net.Address {
        const name = std.mem.cutSuffix(u8, host, ".") orelse host;
        var lower: [253]u8 = undefined;
        if (name.len > lower.len) return null;
        const entry = self.names.get(std.ascii.lowerString(&lower, name)) orelse return null;
        var addr = entry.first;
        if (source) |from| {
            if (!from.mayReach(addr)) addr = entry.other orelse entry.first;
        }
        addr.setPort(port);
        return addr;
    }
};

/// c-ares exposes a runtime server setter but no runtime search-list setter.
/// Submit fully qualified candidates to the library in resolver order.
pub const Settings = struct {
    const max_bytes = 64 * 1024;
    servers: resolv.ResolvConf = .{},
    domains: [32][]const u8 = undefined,
    count: usize = 0,
    ndots: u8 = 1,

    fn deinit(_: *Settings, _: Allocator) void {}

    const loopback = [_]net.Address{net.Address.initIp4(.{ 127, 0, 0, 1 }, 53)};

    /// Match c-ares' loopback default when there are no configured servers.
    pub fn nameservers(self: *const Settings) []const net.Address {
        if (!self.servers.empty()) return self.servers.slice();
        return &loopback;
    }

    pub fn parse(bytes: []const u8) Settings {
        var self: Settings = .{ .servers = resolv.parse(bytes) };
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            const text = line[0 .. std.mem.indexOfAny(u8, line, "#;") orelse line.len];
            var words = std.mem.tokenizeAny(u8, text, " \t\r");
            const key = words.next() orelse continue;
            const single = std.ascii.eqlIgnoreCase(key, "domain");
            if (single or std.ascii.eqlIgnoreCase(key, "search")) {
                self.count = 0;
                while (words.next()) |word| {
                    const suffix = std.mem.cutSuffix(u8, word, ".") orelse word;
                    if (suffix.len == 0 or suffix.len > 253 or std.mem.indexOfScalar(u8, suffix, 0) != null) continue;
                    self.domains[self.count] = suffix;
                    self.count += 1;
                    if (single or self.count == self.domains.len) break;
                }
            } else if (std.ascii.eqlIgnoreCase(key, "options")) {
                while (words.next()) |opt| {
                    if (!std.mem.startsWith(u8, opt, "ndots:")) continue;
                    const n = std.fmt.parseInt(u32, opt[6..], 10) catch continue;
                    self.ndots = @intCast(@min(15, n));
                }
            }
        }
        return self;
    }

    /// A trailing dot suppresses all suffixes. An overlong candidate must
    /// not prevent the caller from trying the remaining names.
    pub fn nextName(self: *const Settings, host: []const u8, cursor: *usize, out: *[257]u8) ?[:0]const u8 {
        const rooted = std.mem.endsWith(u8, host, ".");
        const n = if (rooted) 0 else self.count;
        const bare: usize = if (std.mem.countScalar(u8, host, '.') >= self.ndots) 0 else n;
        while (cursor.* <= n) {
            const i = cursor.*;
            cursor.* += 1;
            if (i == bare) {
                const dot = if (rooted) @as([]const u8, "") else ".";
                return std.fmt.bufPrintSentinel(out, "{s}{s}", .{ host, dot }, 0) catch null;
            }
            const suffix = self.domains[if (i < bare) i else i - 1];
            if (host.len + 1 + suffix.len > 253) continue;
            return std.fmt.bufPrintSentinel(out, "{s}.{s}.", .{ host, suffix }, 0) catch continue;
        }
        return null;
    }
};

/// The daemon owns this object at a stable address until both channels drain.
/// A stat of the path (following symlinks) notices both rewrites and renames.
pub fn FilesOf(comptime IO: type) type {
    return struct {
        const Self = @This();
        allocator: Allocator,
        io: *IO,
        snapshot: Snapshot = .{},
        hosts: Watch(Hosts) = .{ .path = "/etc/hosts" },
        settings: Watch(Settings) = .{ .path = "/etc/resolv.conf" },
        check_at_ms: i64 = 0,

        pub fn init(a: Allocator, io: *IO) !Self {
            if (comptime IO == @import("real_io.zig").RealIO) {
                const f = io.feature_support;
                if (!f.supports_statx or !f.supports_openat or !f.supports_close) return error.DnsRingFileOperationUnavailable;
            }
            return .{ .allocator = a, .io = io };
        }

        pub fn tick(self: *Self, now_ms: i64) void {
            const check = now_ms >= self.check_at_ms;
            if (check) self.check_at_ms = now_ms + 1000;
            const changed_hosts = self.hosts.step(self, &self.snapshot.hosts, check);
            const changed_settings = self.settings.step(self, &self.snapshot.settings, check);
            self.snapshot.ready = self.hosts.loaded and self.settings.loaded;
            if (changed_hosts or changed_settings) self.snapshot.generation +%= 1;
        }

        pub fn idle(self: *const Self) bool {
            return !self.hosts.busy() and !self.settings.busy();
        }

        pub fn deinit(self: *Self) void {
            // No more probes. Retire outstanding operations before freeing
            // their completion storage or any buffer owned by the kernel.
            while (!self.idle()) {
                if (self.hosts.pending or self.settings.pending) self.io.tick(1) catch continue;
                _ = self.hosts.step(self, &self.snapshot.hosts, false);
                _ = self.settings.step(self, &self.snapshot.settings, false);
            }
            self.snapshot.hosts.deinit(self.allocator);
            self.allocator.free(self.hosts.contents);
            self.allocator.free(self.settings.contents);
        }

        fn Watch(comptime Table: type) type {
            return struct {
                const File = @This();
                path: [:0]const u8,
                loaded: bool = false,
                warned: bool = false,
                contents: []u8 = &.{},
                last: ?linux.Statx = null,
                info: linux.Statx = undefined,
                before: linux.Statx = undefined,
                bytes: []u8 = &.{},
                offset: usize = 0,
                next: Table = .{},
                fd: posix.fd_t = -1,
                completion: ifc.Completion = .{},
                pending: bool = false,
                result: ?ifc.Result = null,
                phase: enum { idle, probe, open, read, verify, close, parse, discard } = .idle,

                fn busy(file: *const File) bool {
                    return file.phase != .idle;
                }

                fn done(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
                    const file: *File = @ptrCast(@alignCast(ud.?));
                    file.pending = false;
                    file.result = result;
                    return .disarm;
                }

                fn same(a: linux.Statx, b: linux.Statx) bool {
                    return a.ino == b.ino and a.dev_major == b.dev_major and a.dev_minor == b.dev_minor and
                        a.size == b.size and std.meta.eql(a.mtime, b.mtime) and std.meta.eql(a.ctime, b.ctime);
                }

                fn publish(file: *File, a: Allocator, table: *Table, stamp: ?linux.Statx) bool {
                    const changed = !file.loaded or !std.mem.eql(u8, file.contents, file.bytes);
                    table.deinit(a);
                    a.free(file.contents);
                    file.contents = file.bytes;
                    file.bytes = &.{};
                    table.* = file.next;
                    file.next = .{};
                    file.loaded = true;
                    file.last = stamp;
                    file.warned = false;
                    file.phase = .idle;
                    return changed;
                }

                fn step(file: *File, owner: *Self, table: *Table, check: bool) bool {
                    if (file.pending) return false;
                    if (!file.busy()) {
                        if (!check) return false;
                        file.phase = .probe;
                    }
                    return file.advance(owner, table) catch |err| {
                        if (!file.warned) log.warn("cannot refresh resolver file", .{ .path = file.path, .reason = err });
                        file.warned = true;
                        file.next.deinit(owner.allocator);
                        file.next = .{};
                        owner.allocator.free(file.bytes);
                        file.bytes = &.{};
                        // A full submission queue can delay a close. Keep
                        // ownership until a subsequent tick can submit it.
                        file.phase = if (file.fd >= 0) .discard else .idle;
                        return false;
                    };
                }

                fn advance(file: *File, owner: *Self, table: *Table) !bool {
                    const a = owner.allocator;
                    if (file.result) |result| {
                        file.result = null;
                        switch (file.phase) {
                            .probe => {
                                result.statx catch |err| {
                                    if (err == error.FileNotFound) return file.publish(a, table, null);
                                    return err;
                                };
                                if (file.last) |last| if (same(last, file.info)) {
                                    file.phase = .idle;
                                    return false;
                                };
                                if (file.info.mode & linux.S.IFMT != linux.S.IFREG) return error.NotRegularFile;
                                if (file.info.size > Table.max_bytes) return error.FileTooBig;
                                file.before = file.info;
                                file.bytes = try a.alloc(u8, @intCast(file.info.size));
                                file.offset = 0;
                                file.phase = .open;
                            },
                            .open => {
                                file.fd = try result.openat;
                                file.phase = if (file.bytes.len == 0) .verify else .read;
                            },
                            .read => {
                                const n = try result.read;
                                if (n == 0) return error.UnexpectedEndOfFile;
                                file.offset += n;
                                if (file.offset == file.bytes.len) file.phase = .verify;
                            },
                            .verify => {
                                try result.statx;
                                if (!same(file.before, file.info)) return error.FileChanged;
                                file.phase = .close;
                            },
                            .close, .discard => {
                                file.fd = -1;
                                try result.close;
                                if (file.phase == .discard) {
                                    file.phase = .idle;
                                    return false;
                                }
                                file.offset = 0;
                                file.phase = .parse;
                            },
                            else => unreachable,
                        }
                    }

                    if (file.phase == .parse) {
                        if (Table == Hosts) {
                            // Keep large block lists from monopolizing a tick.
                            const start = file.offset;
                            const limit = @min(start + 32768, file.bytes.len);
                            const end = if (limit == file.bytes.len) limit else (std.mem.lastIndexOfScalar(u8, file.bytes[start..limit], '\n') orelse return error.HostsLineTooLong) + start + 1;
                            try file.next.addLines(a, file.bytes[start..end]);
                            file.offset = end;
                            if (end < file.bytes.len) return false;
                        } else {
                            file.next = Settings.parse(file.bytes);
                        }
                        return file.publish(a, table, file.before);
                    }
                    const io = owner.io;
                    const c = &file.completion;
                    file.pending = true;
                    errdefer file.pending = false;
                    switch (file.phase) {
                        .probe, .verify => try io.statx(.{ .dir_fd = posix.AT.FDCWD, .path = file.path, .buf = &file.info }, c, file, done),
                        .open => try io.openat(.{ .dir_fd = posix.AT.FDCWD, .path = file.path, .flags = .{ .CLOEXEC = true, .NONBLOCK = true } }, c, file, done),
                        .read => try io.read(.{ .fd = file.fd, .buf = file.bytes[file.offset..], .offset = file.offset }, c, file, done),
                        .close, .discard => try io.close(.{ .fd = file.fd }, c, file, done),
                        else => unreachable,
                    }
                    return false;
                }
            };
        }
    };
}

test "c-ares hosts aliases honor the bound family and preserve first entries" {
    var hosts: Hosts = .{};
    defer hosts.deinit(std.testing.allocator);
    var bytes = "not-ip alias\n# comment\n::1\tTracker Alias #hidden\n127.0.0.2 ALIAS.\n127.0.0.3 alias\n".*;
    try hosts.addLines(std.testing.allocator, &bytes);
    var source = try Source.init(null, "127.0.0.1");
    try std.testing.expect(hosts.lookup("Alias.", 53, &source).?.eql(.initIp4(.{ 127, 0, 0, 2 }, 53)));
    try std.testing.expect(hosts.lookup("ALIAS", 999, null).?.eql(try net.Address.parseIp6("::1", 999)));
    try std.testing.expect(hosts.lookup("hidden", 0, null) == null);
    try std.testing.expect(hosts.lookup("notalias", 0, null) == null);
}

test "c-ares search, domain and ndots are replaced together" {
    const s = Settings.parse("domain old\nsearch one.test two.test. # comment\noptions ndots:2\nnameserver 127.0.0.3\n");
    try std.testing.expectEqual(1, s.servers.servers_len);
    var cursor: usize = 0;
    var out: [257]u8 = undefined;
    for ([_][]const u8{ "a.b.one.test.", "a.b.two.test.", "a.b." }) |name| {
        try std.testing.expectEqualStrings(name, s.nextName("a.b", &cursor, &out).?);
    }
    try std.testing.expect(s.nextName("a.b", &cursor, &out) == null);
    cursor = 0;
    try std.testing.expectEqualStrings("a.b.", s.nextName("a.b.", &cursor, &out).?);
    try std.testing.expect(s.nextName("a.b.", &cursor, &out) == null);
    const replaced = Settings.parse("search one two\ndomain local.test\noptions ndots:0\n");
    cursor = 0;
    try std.testing.expectEqualStrings("a.", replaced.nextName("a", &cursor, &out).?);
    try std.testing.expectEqualStrings("a.local.test.", replaced.nextName("a", &cursor, &out).?);
    try std.testing.expect(replaced.nextName("a", &cursor, &out) == null);
}

test "c-ares file snapshots follow replaced symlinks, rewrites and deletion on io_uring" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const RealIO = @import("real_io.zig").RealIO;
    const fs = @import("fs_compat");
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "hosts", .data = "127.0.0.2 host\n" });
    try tmp.dir.writeFile(.{ .sub_path = "first", .data = "nameserver 127.0.0.2\nsearch first\n" });
    try tmp.dir.writeFile(.{ .sub_path = "other", .data = "nameserver 127.0.0.3\nsearch other\n" });
    try tmp.dir.symLink("first", "resolv.conf", .{});
    var io = RealIO.init(.{ .entries = 16 }) catch return error.SkipZigTest;
    defer io.deinit();
    var host_buf: [128]u8 = undefined;
    var conf_buf: [128]u8 = undefined;
    var files = try FilesOf(RealIO).init(std.testing.allocator, &io);
    defer files.deinit();
    files.hosts.path = try std.fmt.bufPrintSentinel(&host_buf, ".zig-cache/tmp/{s}/hosts", .{tmp.sub_path}, 0);
    files.settings.path = try std.fmt.bufPrintSentinel(&conf_buf, ".zig-cache/tmp/{s}/resolv.conf", .{tmp.sub_path}, 0);
    const read = struct {
        fn run(f: *FilesOf(RealIO), now_ms: i64) !void {
            f.tick(now_ms);
            for (0..32) |_| {
                if (f.idle()) return;
                if (f.hosts.pending or f.settings.pending) try f.io.tick(1);
                f.tick(now_ms);
            }
            return error.LoaderDidNotFinish;
        }
    }.run;
    try read(&files, 0);
    const snap = &files.snapshot;
    try std.testing.expect(snap.ready);
    const first = snap.generation;
    try std.testing.expect(snap.hosts.lookup("host", 7, null).?.eql(.initIp4(.{ 127, 0, 0, 2 }, 7)));
    try std.testing.expectEqualStrings("first", snap.settings.domains[0]);
    try read(&files, 1000);
    try std.testing.expectEqual(first, snap.generation);
    try tmp.dir.symLink("other", "next", .{});
    try posix.renameat(tmp.dir.fd, "next", tmp.dir.fd, "resolv.conf");
    try tmp.dir.writeFile(.{ .sub_path = "hosts", .data = "127.0.0.3 host\n" });
    try read(&files, 1999);
    try std.testing.expectEqual(first, snap.generation);
    try read(&files, 2000);
    try std.testing.expect(snap.generation > first);
    try std.testing.expect(snap.hosts.lookup("host", 7, null).?.eql(.initIp4(.{ 127, 0, 0, 3 }, 7)));
    try std.testing.expect(snap.settings.servers.servers[0].eql(.initIp4(.{ 127, 0, 0, 3 }, 53)));
    try std.testing.expectEqualStrings("other", snap.settings.domains[0]);
    // A failed refresh keeps the last usable data. A missing path
    // deliberately removes it on the next probe.
    const working = snap.generation;
    try tmp.dir.symLink(".", "invalid", .{});
    try posix.renameat(tmp.dir.fd, "invalid", tmp.dir.fd, "hosts");
    try read(&files, 3000);
    try std.testing.expectEqual(working, snap.generation);
    try std.testing.expect(snap.hosts.lookup("host", 7, null).?.eql(.initIp4(.{ 127, 0, 0, 3 }, 7)));

    try tmp.dir.deleteFile("hosts");
    try tmp.dir.deleteFile("resolv.conf");
    try read(&files, 4000);
    try std.testing.expect(snap.hosts.lookup("host", 7, null) == null);
    try std.testing.expect(snap.settings.servers.empty());
    try tmp.dir.writeFile(.{ .sub_path = "hosts", .data = "127.0.0.4 host\n" });
    files.tick(5000);
    try std.testing.expect(!files.idle());
    // The deferred shutdown has to drain the outstanding metadata probes.
}

test "c-ares missing DNS configuration can only use loopback" {
    for ([_][]const u8{ "", "nameserver invalid" }) |text| {
        const settings = Settings.parse(text);
        try std.testing.expectEqual(1, settings.nameservers().len);
        try std.testing.expect(settings.nameservers()[0].eql(.initIp4(.{ 127, 0, 0, 1 }, 53)));
    }
}
