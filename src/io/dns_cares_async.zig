//! Run c-ares' resolver policy over Varuna's IO contract. c-ares sees virtual
//! socket IDs and calls synchronous BSD-style hooks. Those hooks only inspect
//! completed operations or stage requests. The driver submits the real IO and
//! reports socket events back after the corresponding CQEs.
const std = @import("std");
const c = @import("cares_c");
const net = @import("net_compat");
const posix = @import("posix_compat");
const bound_socket = @import("bound_socket.zig");
const ifc = @import("io_interface.zig");
const dns = @import("dns.zig");
const cache = @import("dns_cache.zig");
const Clock = @import("../runtime/clock.zig").Clock;

pub const ResolveResult = dns.ResolveResult;

pub const Config = struct {
    source: ?*bound_socket.Source = null,
    servers: ?[]const net.Address = null,
    ttl_bounds: dns.TtlBounds = .default,
    total_timeout_ms: u32 = 5000,
    attempt_timeout_ms: u31 = 1500,
    clock: Clock = .real,
};

pub fn ResolverOf(comptime IO: type) type {
    return struct {
        const Self = @This();
        const sim_io = IO == @import("sim_io.zig").SimIO;
        const simulated = sim_io or posix.sim != null;

        state: *State,

        pub const ResolveCallback = *const fn (?*anyopaque, *ResolveJob, ResolveResult) void;
        pub const AsyncResult = union(enum) {
            resolved: net.Address,
            nx_domain,
            failed: anyerror,
            pending: *ResolveJob,
        };

        pub const ResolveJob = struct {
            state: *State,
            next: ?*ResolveJob,
            callback: ResolveCallback,
            context: ?*anyopaque,
            host: [256]u8 = undefined,
            host_len: u8,
            port: u16,
            expires_at: i64,
            result: ?ResolveResult = null,
            ttl: u32 = 0,
            cares_pending: bool = false,
            varlink: ?*dns.varlink.Request = null,
            tried_varlink: bool = false,
            candidate: usize = 0,
            local: bool = false,
            abandoned: bool = false,
            notified: bool = false,

            /// Stop delivery immediately. c-ares has no per-query cancel API
            /// for getaddrinfo, so its callback may still hold this job.
            pub fn destroy(job: *ResolveJob) void {
                job.abandoned = true;
                job.state.drive();
            }
        };

        /// Read the OS DNS configuration once. On the daemon path this runs
        /// during startup, before any requests or event-loop work can arrive.
        pub fn init(allocator: std.mem.Allocator, io: *IO, config: Config) !Self {
            if (!@hasDecl(c, "ares_set_socket_functions_ex"))
                @compileError("the c-ares event-loop resolver requires c-ares 1.34 or newer");

            if (c.ares_library_init(c.ARES_LIB_INIT_ALL) != c.ARES_SUCCESS) return error.CaresLibraryInitFailed;
            errdefer c.ares_library_cleanup();
            const state = try allocator.create(State);
            errdefer allocator.destroy(state);
            state.* = .{
                .allocator = allocator,
                .io = io,
                .config = config,
                .source_generation = if (config.source) |source| source.generation else 0,
            };
            // Hosts and HOSTALIASES lookups do native filesystem IO. There is
            // no c-ares API to inject their contents into the channel.
            var lookups = [_:0]u8{'b'};
            var options = std.mem.zeroes(c.struct_ares_options);
            options.lookups = &lookups;
            options.flags = c.ARES_FLAG_NOALIASES | c.ARES_FLAG_EDNS;
            // SimIO shares the real library with loopback tests. Drive its
            // total deadline on virtual time. In the whole-daemon simulator
            // the library itself sees virtual time, including retransmits.
            if (simulated) options.flags |= c.ARES_FLAG_NOSEARCH;
            options.timeout = if (sim_io) std.math.maxInt(i31) else config.attempt_timeout_ms;
            options.tries = 2;
            // The Varuna cache can be invalidated on connect errors and reset
            // on source changes. We need only that one cache.
            options.qcache_max_ttl = 0;
            options.sock_state_cb = Socket.stateChanged;
            options.sock_state_cb_data = state;
            var mask: c_int = c.ARES_OPT_LOOKUPS | c.ARES_OPT_FLAGS | c.ARES_OPT_TIMEOUTMS |
                c.ARES_OPT_TRIES | c.ARES_OPT_QUERY_CACHE | c.ARES_OPT_SOCK_STATE_CB;
            if (simulated) {
                options.resolvconf_path = @constCast("/dev/null");
                mask |= c.ARES_OPT_RESOLVCONF;
            }
            if (c.ares_init_options(&state.channel, &options, mask) != c.ARES_SUCCESS) return error.CaresInitFailed;
            const channel = state.channel orelse return error.CaresInitFailed;
            errdefer c.ares_destroy(channel);
            if (c.ares_set_socket_functions_ex(channel, &Socket.functions, state) != c.ARES_SUCCESS)
                return error.CaresSocketFunctionsFailed;

            if (config.servers) |servers| {
                try setServers(channel, servers);
            } else if (comptime posix.sim) |world| {
                try setServers(channel, &.{.initIp4(world.dns_ip, 53)});
            } else if (sim_io) {
                try setServers(channel, &.{.initIp4(.{ 127, 0, 0, 1 }, 53)});
            }
            return .{ .state = state };
        }

        fn setServers(channel: *c.ares_channel_t, servers: []const net.Address) !void {
            if (servers.len == 0) return error.NoDnsServers;
            var buffer: [2048]u8 = undefined;
            var writer = std.Io.Writer.fixed(&buffer);
            for (servers, 0..) |server, i| {
                if (i != 0) try writer.writeByte(',');
                try writer.print("{f}", .{server});
            }
            try writer.writeByte(0);
            if (c.ares_set_servers_ports_csv(channel, @ptrCast(buffer[0..writer.end].ptr)) != c.ARES_SUCCESS)
                return error.CaresInvalidServers;
        }

        /// The daemon attaches both executors before their first lookup.
        /// The snapshot outlives this resolver. The channel never borrows it.
        pub fn configure(self: *Self, files: *const dns.files.Snapshot, mode: dns.Mode, endpoint: net.Address) void {
            std.debug.assert(self.state.jobs == null and self.state.files == null);
            std.debug.assert(endpoint.any.family == posix.AF.UNIX);
            self.state.files = files;
            self.state.mode = mode;
            self.state.varlink_endpoint = endpoint;
        }

        pub fn deinit(self: *Self, _: std.mem.Allocator) void {
            const state = self.state;
            state.stopping = true;
            var job = state.jobs;
            while (job) |item| : (job = item.next) item.abandoned = true;
            state.destroyChannel();
            c.ares_library_cleanup();
            state.cache.deinit(state.allocator);
            state.drive();
        }

        /// Retain the transport while the daemon shuts down. After deinit,
        /// drain its final CQEs before tearing down the IO backend itself.
        pub fn holdForDrain(self: *Self) Drain {
            self.state.held_for_drain = true;
            return .{ .state = self.state };
        }

        pub const Drain = struct {
            state: *State,

            pub fn wait(self: Drain) void {
                const state = self.state;
                std.debug.assert(state.stopping and !state.delivering);
                while (!state.isDrained()) state.io.tick(1) catch break;
                state.held_for_drain = false;
                state.drive();
            }
        };

        pub fn sourceChanged(self: *Self) void {
            self.state.resetSource();
            self.state.drive();
        }

        /// The resolver that is answering lookups now.
        pub fn activeBackend(self: *const Self) dns.Backend {
            return dns.backendFor(self.state.mode, self.state.config.source, self.state.varlink_failed);
        }

        pub fn invalidate(self: *Self, allocator: std.mem.Allocator, host: []const u8) void {
            self.state.cache.invalidate(allocator, host);
        }

        pub fn resolveAsync(
            self: *Self,
            host: []const u8,
            port: u16,
            context: ?*anyopaque,
            callback: ResolveCallback,
        ) !AsyncResult {
            if (net.Address.parseIp4(host, port)) |addr| return .{ .resolved = addr } else |_| {}
            if (net.Address.parseIp6(host, port)) |addr| return .{ .resolved = addr } else |_| {}

            if (host.len == 0 or host.len > 255 or std.mem.indexOfScalar(u8, host, 0) != null)
                return error.InvalidDnsHostname;
            const state = self.state;
            if (localhostAddress(host, port, state.config.source)) |address| return .{ .resolved = address };
            if (state.hasSourceChanged()) state.resetSource();
            state.syncFiles();
            if (state.files) |files| {
                if (files.ready) {
                    if (files.hosts.lookup(host, port, state.config.source)) |address| return .{ .resolved = address };
                }
            }
            // After a service outage, re-probe even if an old fallback
            // answer is cached. Native answers have no TTL in this API.
            if (!state.shouldProbe()) if (state.cache.get(host, state.clock().now())) |entry| {
                if (entry == .negative) return switch (entry.negative.reason) {
                    .nx_domain => .nx_domain,
                    .server_failure, .no_answer => .{ .failed = error.DnsResolutionFailed },
                };
                var address = entry.positive.address;
                address.setPort(port);
                return .{ .resolved = address };
            };
            if (!state.canUseRingSockets()) return .{ .failed = error.DnsRingSocketOperationUnavailable };
            if (state.jobs_count >= State.max_jobs) return error.DnsBusy;
            if (state.channel == null) return error.DnsResolutionFailed;
            const job = try state.allocator.create(ResolveJob);
            job.* = .{
                .state = state,
                .next = state.jobs,
                .callback = callback,
                .context = context,
                .host_len = @intCast(host.len),
                .port = port,
                .expires_at = state.clock().monotonicMs() + state.config.total_timeout_ms,
            };
            @memcpy(job.host[0..host.len], host);
            job.host[host.len] = 0;
            state.jobs = job;
            state.jobs_count += 1;

            state.drive();
            if (job.result) |result| {
                state.cacheAnswer(job, result);
                job.destroy();
                return switch (result) {
                    .resolved => |addr| .{ .resolved = addr },
                    .nx_domain => .nx_domain,
                    .failed => |err| .{ .failed = err },
                };
            }
            return .{ .pending = job };
        }

        /// Deliver completed jobs outside c-ares calls, after the executor
        /// has stored the pending handle from resolveAsync.
        pub fn tick(self: *Self) void {
            const state = self.state;
            state.delivering = true;
            state.drive();

            var job = state.jobs;
            while (job) |item| : (job = item.next) {
                if (item.abandoned or item.notified) continue;
                const result = item.result orelse continue;
                state.cacheAnswer(item, result);
                item.notified = true;
                item.callback(item.context, item, result);
            }

            state.delivering = false;
            state.drive();
        }

        const State = struct {
            io: *IO,
            allocator: std.mem.Allocator,
            config: Config,
            source_generation: u64,
            files: ?*const dns.files.Snapshot = null,
            generation: ?u64 = null,
            mode: dns.Mode = .c_ares,
            varlink_endpoint: net.Address = dns.varlink.endpoint,
            retry_varlink_at: i64 = 0,
            varlink_failed: bool = false,
            config_error: ?anyerror = null,
            channel: ?*c.ares_channel_t = null,
            cache: cache.Cache = .init(cache.Cache.default_capacity),
            jobs: ?*ResolveJob = null,
            jobs_count: usize = 0,
            sockets: ?*Socket = null,
            socket_count: usize = 0,
            next_socket_id: c.ares_socket_t = 1,
            stopping: bool = false,
            held_for_drain: bool = false,
            driving: bool = false,
            delivering: bool = false,
            timer: ifc.Completion = .{},
            timer_cancel: ifc.Completion = .{},
            timer_pending: bool = false,
            timer_cancel_pending: bool = false,

            const max_jobs = 128;
            const max_sockets = 32;
            const timer_quantum_ms = 100;

            fn clock(state: *const State) Clock {
                return if (sim_io) .simAtNs(state.io.now_ns) else state.config.clock;
            }

            fn canUseRingSockets(state: *const State) bool {
                if (comptime IO != @import("real_io.zig").RealIO) return true;
                const features = state.io.feature_support;
                if (!features.supports_socket or !features.supports_close) return false;
                if (state.config.source) |source| {
                    if (source.address != null and !features.supports_bind) return false;
                    if (source.device != null and !features.supports_setsockopt) return false;
                }
                return true;
            }

            fn cacheAnswer(state: *State, job: *const ResolveJob, result: ResolveResult) void {
                if (result == .resolved and !job.local) {
                    state.cache.putPositive(
                        state.allocator,
                        job.host[0..job.host_len],
                        result.resolved,
                        job.ttl,
                        state.config.ttl_bounds,
                        state.clock().now(),
                    ) catch {};
                }
            }

            fn syncFiles(state: *State) void {
                const files = state.files orelse return;
                if (state.stopping or !files.ready or state.generation == files.generation) return;
                state.generation = files.generation;
                state.retry_varlink_at = 0;
                state.varlink_failed = false;
                state.cache.clearAll(state.allocator);
                // Cancel before updating servers. A late response from the old
                // network must neither reach a caller nor repopulate the cache.
                state.cancelQueries();
                var job = state.jobs;
                while (job) |item| : (job = item.next) {
                    if (item.abandoned or item.notified) continue;
                    item.result = null;
                    item.candidate = 0;
                    item.tried_varlink = false;
                    item.local = false;
                    item.ttl = 0;
                }
                const channel = state.channel orelse return;
                if (state.config.servers == null) {
                    state.config_error = null;
                    setServers(channel, files.settings.nameservers()) catch |err| {
                        state.config_error = err;
                    };
                }
            }

            fn shouldProbe(state: *const State) bool {
                if (state.mode == .c_ares) return false;
                if (state.mode == .varlink) return true;
                // ResolveHostname accepts a link but cannot enforce a source IP.
                if (state.config.source) |source| if (source.address != null) return false;
                return state.clock().monotonicMs() >= state.retry_varlink_at;
            }

            fn wakeVarlink(ctx: *anyopaque) void {
                const state: *State = @ptrCast(@alignCast(ctx));
                state.drive();
            }

            fn pollVarlink(state: *State, job: *ResolveJob) void {
                const req = job.varlink.?;
                const cancel = job.abandoned or job.result != null or !job.tried_varlink;
                const native = req.poll(state.io, state.allocator, state.varlink_endpoint, job.host[0..job.host_len], job.port, cancel) orelse return;
                job.varlink = null;
                state.allocator.destroy(req);
                if (cancel) return;
                if (native != .unavailable) state.varlink_failed = false;
                if (state.retry_varlink_at != 0 and native != .unavailable) {
                    state.retry_varlink_at = 0;
                    state.cache.clearAll(state.allocator);
                }
                switch (native) {
                    .unavailable => {
                        state.varlink_failed = true;
                        if (state.mode == .varlink) {
                            job.result = .{ .failed = error.VarlinkUnavailable };
                            return;
                        }
                        // Reuse the original job, including its deadline and
                        // binding. Future requests periodically retry the service.
                        state.retry_varlink_at = state.clock().monotonicMs() + 5000;
                    },
                    .resolved => |address| {
                        job.local = true;
                        job.result = .{ .resolved = address };
                    },
                    .nx_domain => job.result = .nx_domain,
                    .failed => |err| job.result = .{ .failed = err },
                }
            }

            fn startCandidate(state: *State, job: *ResolveJob) void {
                const host = job.host[0..job.host_len];
                const channel = state.channel orelse {
                    job.result = .{ .failed = error.DnsResolutionFailed };
                    return;
                };
                var name_buf: [257]u8 = undefined;
                var name: [:0]const u8 = job.host[0..job.host_len :0];
                if (state.files) |files| {
                    // Early requests wait for the first file reads. Never
                    // send a private hosts alias to DNS during startup.
                    if (!files.ready) return;
                    if (files.hosts.lookup(host, job.port, state.config.source)) |address| {
                        job.local = true;
                        job.result = .{ .resolved = address };
                        return;
                    }
                    // Preserve c-ares' rejection of special names before
                    // appending any search suffix that could disguise them.
                    const base = std.mem.cutSuffix(u8, host, ".") orelse host;
                    if (std.ascii.endsWithIgnoreCase(base, ".onion")) {
                        job.result = .nx_domain;
                        return;
                    }
                    // Give resolved the original name. It owns per-link
                    // search domains and split DNS routing, including .local.
                    if (!job.tried_varlink) {
                        job.tried_varlink = true;
                        if (state.shouldProbe()) {
                            if (state.config.source) |source| if (source.address != null) {
                                job.result = .{ .failed = error.VarlinkCannotBindAddress };
                                return;
                            };
                            const req = state.allocator.create(dns.varlink.Request) catch |err| {
                                job.result = .{ .failed = err };
                                return;
                            };
                            const device = if (state.config.source) |source| source.device else null;
                            req.init(device, state, wakeVarlink) catch |err| {
                                state.allocator.destroy(req);
                                job.result = .{ .failed = err };
                                return;
                            };
                            job.varlink = req;
                            state.pollVarlink(job);
                            return;
                        }
                    }
                    if (state.config_error) |err| {
                        job.result = .{ .failed = err };
                        return;
                    }
                    name = files.settings.nextName(host, &job.candidate, &name_buf) orelse {
                        job.result = .nx_domain;
                        return;
                    };
                    if (localhostAddress(name, job.port, state.config.source) orelse
                        files.hosts.lookup(name, job.port, state.config.source)) |address|
                    {
                        job.local = true;
                        job.result = .{ .resolved = address };
                        return;
                    }
                }
                var hints = std.mem.zeroes(c.struct_ares_addrinfo_hints);
                hints.ai_family = posix.AF.UNSPEC;
                // Sorting would create route-probe sockets outside our IO.
                hints.ai_flags = c.ARES_AI_NOSORT;
                job.cares_pending = true;
                c.ares_getaddrinfo(channel, name.ptr, null, &hints, State.answer, job);
            }

            fn resetSource(state: *State) void {
                state.retry_varlink_at = 0;
                state.source_generation = if (state.config.source) |source| source.generation else 0;
                state.cache.clearAll(state.allocator);
                var job = state.jobs;
                while (job) |item| : (job = item.next) {
                    if (!item.notified and !item.abandoned) item.result = .{ .failed = error.NetworkInterfaceChanged };
                }
                state.cancelQueries();
            }

            fn hasSourceChanged(state: *const State) bool {
                const source = state.config.source orelse return false;
                return state.source_generation != source.generation;
            }

            fn cancelQueries(state: *State) void {
                const channel = state.channel orelse return;
                // STAYOPEN is off. c-ares closes all idle sockets here too.
                c.ares_cancel(channel);
                if (c.ares_queue_active_queries(channel) != 0) {
                    // c-ares may fail to cancel on allocation failure. Destroy
                    // the channel so no old query can run on a new source.
                    state.destroyChannel();
                }
            }

            fn destroyChannel(state: *State) void {
                const channel = state.channel orelse return;
                state.channel = null;
                c.ares_destroy(channel);
            }

            fn drive(state: *State) void {
                if (state.driving) return;
                state.driving = true;
                state.driveOnce();
                state.driving = false;
                if (state.stopping and !state.held_for_drain and !state.delivering and state.isDrained()) {
                    std.debug.assert(state.jobs == null);
                    state.allocator.destroy(state);
                }
            }

            fn isDrained(state: *const State) bool {
                return state.jobs == null and state.sockets == null and !state.timer_pending and !state.timer_cancel_pending;
            }

            fn driveOnce(state: *State) void {
                state.syncFiles();
                if (!state.stopping and state.hasSourceChanged()) state.resetSource();
                var next_deadline: ?i64 = null;
                const now = state.clock().monotonicMs();
                var job = state.jobs;
                while (job) |item| : (job = item.next) {
                    // A link can disappear while a native request is in flight.
                    // Cancel it before a disconnect can start another lookup.
                    if (state.config.source) |source| {
                        if (source.trouble) |err| item.result = .{ .failed = err };
                    }
                    if (item.result == null and now >= item.expires_at) item.result = .{ .failed = error.DnsTimeout };
                    if (item.varlink != null) state.pollVarlink(item);
                    if (item.abandoned or item.notified) continue;
                    if (item.result == null and !item.cares_pending and item.varlink == null) state.startCandidate(item);
                    if (item.result == null)
                        next_deadline = @min(next_deadline orelse item.expires_at, item.expires_at);
                }
                if (state.channel) |channel| {
                    if (next_deadline) |deadline| {
                        // The next socket can be added by a c-ares callback.
                        // Do not free any socket until that call has returned.
                        var socket = state.sockets;
                        while (socket) |item| : (socket = item.next) item.notify(channel);
                        socket = state.sockets;
                        while (socket) |item| : (socket = item.next) item.submit();
                        state.armTimer(channel, @intCast(@min(timer_quantum_ms, deadline - now)));
                    } else if (state.sockets != null or c.ares_queue_active_queries(channel) != 0) {
                        state.cancelQueries();
                    }
                }

                var socket_link = &state.sockets;
                while (socket_link.*) |item| {
                    // Some IO backends call canceled operations inline. Close
                    // only after returning from c-ares, with drive guarded
                    // against reentry while it owns the list.
                    if (item.phase == .closed and item.fd >= 0) {
                        const fd = item.fd;
                        item.fd = -1;
                        state.io.closeSocket(fd);
                    }
                    if (item.phase == .closed and !item.pending()) {
                        socket_link.* = item.next;
                        item.discardTx();
                        state.allocator.destroy(item);
                        state.socket_count -= 1;
                    } else {
                        socket_link = &item.next;
                    }
                }

                if (!state.delivering) {
                    var job_link = &state.jobs;
                    while (job_link.*) |item| {
                        if (item.abandoned and !item.cares_pending and item.varlink == null) {
                            job_link.* = item.next;
                            state.allocator.destroy(item);
                            state.jobs_count -= 1;
                        } else {
                            job_link = &item.next;
                        }
                    }
                }

                if (!state.stopping) return;
                if (state.timer_pending and !state.timer_cancel_pending) {
                    state.timer_cancel_pending = true;
                    state.io.cancel(.{ .target = &state.timer }, &state.timer_cancel, state, timerCanceled) catch {
                        state.timer_cancel_pending = false;
                    };
                }
            }

            fn armTimer(state: *State, channel: *c.ares_channel_t, max_ms: u32) void {
                if (state.timer_pending) return;
                // New queries may shorten the next c-ares deadline. Limit the
                // interval between checks while queries are pending so no timer
                // replacement is needed on the submission path.
                var maximum = std.mem.zeroes(c.struct_timeval);
                maximum.tv_usec = max_ms * std.time.us_per_ms;
                var duration: c.struct_timeval = undefined;
                const timeout = if (sim_io) null else c.ares_timeout(channel, &maximum, &duration);
                const ns: u64 = if (timeout) |t|
                    @intCast(@max(std.time.ns_per_ms, t.*.tv_sec * std.time.ns_per_s + t.*.tv_usec * std.time.ns_per_us))
                else
                    @as(u64, max_ms) * std.time.ns_per_ms;
                state.io.timeout(.{ .ns = ns }, &state.timer, state, timerEnded) catch {
                    // No caller can be left waiting without a timeout.
                    var job = state.jobs;
                    while (job) |item| : (job = item.next) {
                        if (item.result == null) item.result = .{ .failed = error.DnsTimerSubmitFailed };
                    }
                    state.cancelQueries();
                    return;
                };
                state.timer_pending = true;
            }

            fn timerEnded(userdata: ?*anyopaque, _: *ifc.Completion, _: ifc.Result) ifc.CallbackAction {
                const state: *State = @ptrCast(@alignCast(userdata.?));
                state.timer_pending = false;
                if (!state.stopping and state.hasSourceChanged()) state.resetSource();
                if (!sim_io) if (state.channel) |channel| c.ares_process_fd(channel, c.ARES_SOCKET_BAD, c.ARES_SOCKET_BAD);
                state.drive();
                return .disarm;
            }

            fn timerCanceled(userdata: ?*anyopaque, _: *ifc.Completion, _: ifc.Result) ifc.CallbackAction {
                const state: *State = @ptrCast(@alignCast(userdata.?));
                state.timer_cancel_pending = false;
                state.drive();
                return .disarm;
            }

            fn answer(userdata: ?*anyopaque, status: c_int, _: c_int, info: [*c]c.struct_ares_addrinfo) callconv(.c) void {
                const job: *ResolveJob = @ptrCast(@alignCast(userdata.?));
                defer if (info != null) c.ares_freeaddrinfo(info);
                job.cares_pending = false;
                if (job.abandoned or job.result != null) return;
                job.result = switch (status) {
                    c.ARES_ENOTFOUND => .nx_domain,
                    c.ARES_ETIMEOUT => .{ .failed = error.DnsTimeout },
                    else => .{ .failed = error.DnsResolutionFailed },
                };
                if (job.state.clock().monotonicMs() >= job.expires_at) {
                    job.result = .{ .failed = error.DnsTimeout };
                    return;
                }
                if (job.state.files != null and (status == c.ARES_ENOTFOUND or status == c.ARES_ENODATA)) {
                    // Advance after returning from c-ares. All candidates use
                    // the same deadline and cancellation handle.
                    job.result = null;
                    return;
                }
                if (status != c.ARES_SUCCESS or info == null) return;

                var preferred: ?net.Address = null;
                var node = info.*.nodes;
                while (node != null) : (node = node.*.ai_next) {
                    const address = decodeAddress(node.*.ai_addr, node.*.ai_addrlen) orelse continue;
                    if (preferred != null) {
                        const source = job.state.config.source orelse break;
                        if (!source.mayReach(address)) continue;
                    }
                    preferred = address;
                    job.ttl = @intCast(@max(0, node.*.ai_ttl));
                    if (job.state.config.source) |source| if (!source.mayReach(address)) continue;
                    break;
                }
                if (preferred) |address| {
                    var with_port = address;
                    with_port.setPort(job.port);
                    job.result = .{ .resolved = with_port };
                }
            }
        };

        const Socket = struct {
            state: *State,
            id: c.ares_socket_t,
            next: ?*Socket,
            stream: bool,
            phase: enum { new, opening, connecting, ready, failed, closed } = .new,
            remote: ?net.Address = null,
            fd: posix.fd_t = -1,
            wants_read: bool = false,
            wants_write: bool = false,
            opening: bound_socket.Opening = .{},
            setup: ifc.Completion = .{},
            sending: ifc.Completion = .{},
            receiving: ifc.Completion = .{},
            setup_pending: bool = false,
            send_pending: bool = false,
            recv_pending: bool = false,
            tx_buffer: ?[]u8 = null,
            tx_sent: usize = 0,
            rx_buffer: [65535]u8 = undefined,
            rx_count: ?usize = null,
            rx_offset: usize = 0,

            const functions = c.struct_ares_socket_functions_ex{
                .version = 1,
                .flags = c.ARES_SOCKFUNC_FLAG_NONBLOCKING,
                .asocket = createSocket,
                .aclose = retireSocket,
                .asetsockopt = setOption,
                .aconnect = connectSocket,
                .arecvfrom = readSocket,
                .asendto = writeSocket,
                .agetsockname = null,
                .abind = null,
                .aif_nametoindex = null,
                .aif_indextoname = null,
            };

            fn pending(socket: *const Socket) bool {
                return socket.setup_pending or socket.send_pending or socket.recv_pending;
            }

            fn find(userdata: ?*anyopaque, id: c.ares_socket_t) ?*Socket {
                const state: *State = @ptrCast(@alignCast(userdata.?));
                var socket = state.sockets;
                while (socket) |item| : (socket = item.next) {
                    if (item.id == id and item.phase != .closed) return item;
                }
                return null;
            }

            fn createSocket(domain: c_int, kind: c_int, _: c_int, userdata: ?*anyopaque) callconv(.c) c.ares_socket_t {
                const state: *State = @ptrCast(@alignCast(userdata.?));
                if (domain != posix.AF.INET and domain != posix.AF.INET6) return setErrno(.AFNOSUPPORT);
                if (state.socket_count >= State.max_sockets or state.next_socket_id == std.math.maxInt(c.ares_socket_t))
                    return setErrno(.NOBUFS);

                const socket = state.allocator.create(Socket) catch return setErrno(.NOMEM);
                socket.* = .{
                    .state = state,
                    .next = state.sockets,
                    .id = state.next_socket_id,
                    .stream = kind == posix.SOCK.STREAM,
                };
                state.sockets = socket;
                state.socket_count += 1;
                state.next_socket_id += 1;
                return socket.id;
            }

            fn retireSocket(id: c.ares_socket_t, userdata: ?*anyopaque) callconv(.c) c_int {
                const socket = find(userdata, id) orelse return setErrno(.BADF);
                socket.phase = .closed;
                return 0;
            }

            fn setOption(_: c.ares_socket_t, _: c.ares_socket_opt_t, _: ?*const anyopaque, _: c.ares_socklen_t, _: ?*anyopaque) callconv(.c) c_int {
                // In particular, decline TCP Fast Open. We use bound_socket
                // for address and device binding before the regular connect.
                return setErrno(.NOSYS);
            }

            fn connectSocket(id: c.ares_socket_t, address: [*c]const c.struct_sockaddr, len: c.ares_socklen_t, _: c_uint, userdata: ?*anyopaque) callconv(.c) c_int {
                const socket = find(userdata, id) orelse return setErrno(.BADF);
                const remote = decodeAddress(address, len) orelse return setErrno(.AFNOSUPPORT);
                if (socket.state.config.source) |source| {
                    if (!source.mayReach(remote)) return setErrno(.AFNOSUPPORT);
                }
                socket.remote = remote;
                return setErrno(.INPROGRESS);
            }

            fn stateChanged(userdata: ?*anyopaque, id: c.ares_socket_t, read: c_int, write: c_int) callconv(.c) void {
                const socket = find(userdata, id) orelse return;
                socket.wants_read = read != 0;
                socket.wants_write = write != 0;
            }

            fn readSocket(id: c.ares_socket_t, buffer: ?*anyopaque, length: usize, _: c_int, address: [*c]c.struct_sockaddr, address_len: [*c]c.ares_socklen_t, userdata: ?*anyopaque) callconv(.c) c.ares_ssize_t {
                const socket = find(userdata, id) orelse return setErrno(.BADF);
                if (socket.phase == .failed) return setErrno(.CONNREFUSED);
                const total = socket.rx_count orelse return setErrno(.AGAIN);
                const count = @min(length, total - socket.rx_offset);
                const dest: [*]u8 = @ptrCast(buffer.?);
                @memcpy(dest[0..count], socket.rx_buffer[socket.rx_offset..][0..count]);
                socket.rx_offset += count;
                if (!socket.stream or socket.rx_offset == total) {
                    socket.rx_count = null;
                    socket.rx_offset = 0;
                }
                if (address != null) {
                    // The kernel accepts UDP data only from this connected peer.
                    const remote = socket.remote.?;
                    const len: usize = remote.getOsSockLen();
                    const bytes: [*]u8 = @ptrCast(address);
                    const src: [*]const u8 = @ptrCast(&remote);
                    @memcpy(bytes[0..@min(address_len.*, len)], src[0..@min(address_len.*, len)]);
                    address_len.* = @intCast(len);
                }
                return @intCast(count);
            }

            fn writeSocket(id: c.ares_socket_t, buffer: ?*const anyopaque, length: usize, _: c_int, address: [*c]const c.struct_sockaddr, _: c.ares_socklen_t, userdata: ?*anyopaque) callconv(.c) c.ares_ssize_t {
                const socket = find(userdata, id) orelse return setErrno(.BADF);
                if (socket.phase == .failed) return setErrno(.CONNREFUSED);
                if (address != null) return setErrno(.INVAL);
                const bytes: [*]const u8 = @ptrCast(buffer.?);
                if (socket.tx_buffer) |tx| {
                    if (socket.tx_sent != tx.len) return setErrno(.AGAIN);
                    // c-ares may append data to a TCP write while the kernel
                    // owns our copy. Acknowledge only the prefix it sent.
                    if (!std.mem.startsWith(u8, bytes[0..length], tx)) return setErrno(.INVAL);
                    const count: c.ares_ssize_t = @intCast(tx.len);
                    socket.discardTx();
                    return count;
                }
                const count = @min(length, 65535);
                if (!socket.stream and count != length) return setErrno(.MSGSIZE);
                socket.tx_buffer = socket.state.allocator.dupe(u8, bytes[0..count]) catch return setErrno(.NOMEM);
                return setErrno(.AGAIN);
            }

            fn discardTx(socket: *Socket) void {
                if (socket.tx_buffer) |tx| socket.state.allocator.free(tx);
                socket.tx_buffer = null;
                socket.tx_sent = 0;
            }

            fn notify(socket: *Socket, channel: *c.ares_channel_t) void {
                const bad = c.ARES_SOCKET_BAD;
                switch (socket.phase) {
                    .failed => c.ares_process_fd(channel, socket.id, bad),
                    .ready => {
                        const read = if (socket.rx_count != null) socket.id else bad;
                        const sent = if (socket.tx_buffer) |tx| socket.tx_sent == tx.len else false;
                        const write = if (sent or (socket.wants_write and socket.tx_buffer == null)) socket.id else bad;
                        if (read != bad or write != bad) c.ares_process_fd(channel, read, write);
                        // A TCP acknowledgment can leave more bytes queued in
                        // c-ares. Give it a chance to stage the next segment.
                        if (sent and socket.phase == .ready and socket.wants_write and socket.tx_buffer == null)
                            c.ares_process_fd(channel, bad, socket.id);
                    },
                    else => {},
                }
            }

            fn submit(socket: *Socket) void {
                const io = socket.state.io;
                switch (socket.phase) {
                    .new => {
                        const remote = socket.remote orelse return;
                        const use: bound_socket.Use = if (socket.stream) .{ .connect_tcp = remote } else .{ .connect_udp = remote };
                        socket.phase = .opening;
                        socket.setup_pending = true;
                        bound_socket.open(io, socket.state.config.source, &socket.opening, use, &socket.setup, socket, socketOpened) catch {
                            socket.setup_pending = false;
                            socket.phase = .failed;
                        };
                    },
                    .ready => {
                        if (socket.tx_buffer) |tx| {
                            if (!socket.send_pending and socket.tx_sent < tx.len) {
                                socket.send_pending = true;
                                io.send(.{ .fd = socket.fd, .buf = tx[socket.tx_sent..], .flags = posix.MSG.NOSIGNAL }, &socket.sending, socket, socketSent) catch {
                                    socket.send_pending = false;
                                    socket.phase = .failed;
                                    return;
                                };
                            }
                        }
                        if (socket.wants_read and !socket.recv_pending and socket.rx_count == null) {
                            socket.recv_pending = true;
                            io.recv(.{ .fd = socket.fd, .buf = &socket.rx_buffer }, &socket.receiving, socket, socketReceived) catch {
                                socket.recv_pending = false;
                                socket.phase = .failed;
                            };
                        }
                    },
                    else => {},
                }
            }

            fn socketOpened(userdata: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
                const socket: *Socket = @ptrCast(@alignCast(userdata.?));
                const state = socket.state;
                socket.setup_pending = false;
                const fd = result.socket catch {
                    if (socket.phase != .closed) socket.phase = .failed;
                    state.drive();
                    return .disarm;
                };
                if (socket.phase == .closed or state.hasSourceChanged()) {
                    state.io.closeSocket(fd);
                    state.drive();
                    return .disarm;
                }
                socket.fd = fd;
                socket.phase = .connecting;
                socket.setup_pending = true;
                // connect may run its callback inline, which can retire the
                // socket before this call returns.
                state.io.connect(.{ .fd = fd, .addr = socket.remote.? }, &socket.setup, socket, socketConnected) catch {
                    socket.setup_pending = false;
                    socket.phase = .failed;
                    state.drive();
                };
                return .disarm;
            }

            fn socketConnected(userdata: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
                const socket: *Socket = @ptrCast(@alignCast(userdata.?));
                socket.setup_pending = false;
                defer socket.state.drive();
                if (socket.phase != .closed) {
                    socket.phase = if (result.connect) |_| .ready else |_| .failed;
                }
                return .disarm;
            }

            fn socketSent(userdata: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
                const socket: *Socket = @ptrCast(@alignCast(userdata.?));
                socket.send_pending = false;
                defer socket.state.drive();
                if (socket.phase != .ready) return .disarm;

                const sent = result.send catch {
                    socket.phase = .failed;
                    return .disarm;
                };
                if (sent == 0 or (!socket.stream and sent != socket.tx_buffer.?.len)) {
                    socket.phase = .failed;
                    return .disarm;
                }
                socket.tx_sent += sent;
                return .disarm;
            }

            fn socketReceived(userdata: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
                const socket: *Socket = @ptrCast(@alignCast(userdata.?));
                socket.recv_pending = false;
                defer socket.state.drive();
                if (socket.phase != .ready) return .disarm;
                socket.rx_count = result.recv catch {
                    socket.phase = .failed;
                    return .disarm;
                };
                return .disarm;
            }
        };
    };
}

/// c-ares synthesizes RFC 6761 localhost answers as part of its hosts-file
/// step. Keep these answers available when we skip that filesystem lookup.
fn localhostAddress(host: []const u8, port: u16, source: ?*const bound_socket.Source) ?net.Address {
    const name = if (std.mem.endsWith(u8, host, ".")) host[0 .. host.len - 1] else host;
    const suffix = ".localhost";
    const is_subdomain = name.len >= suffix.len and
        std.ascii.eqlIgnoreCase(name[name.len - suffix.len ..], suffix);
    if (!is_subdomain and !std.ascii.eqlIgnoreCase(name, "localhost")) return null;

    if (source) |binding| {
        if (binding.address) |local| {
            if (local.any.family == posix.AF.INET6) return .initIp6(@as([15]u8, @splat(0)) ++ [_]u8{1}, port, 0, 0);
        }
    }
    return .initIp4(.{ 127, 0, 0, 1 }, port);
}

fn setErrno(err: posix.E) c_int {
    std.c._errno().* = @backingInt(err);
    return -1;
}

fn decodeAddress(address: [*c]const c.struct_sockaddr, len: c.ares_socklen_t) ?net.Address {
    if (address == null or len < @sizeOf(posix.sa_family_t)) return null;
    const sa: *align(4) const posix.sockaddr = @ptrCast(@alignCast(address));
    return switch (sa.family) {
        posix.AF.INET => if (len >= @sizeOf(posix.sockaddr.in)) net.Address.initPosix(sa) else null,
        posix.AF.INET6 => if (len >= @sizeOf(posix.sockaddr.in6)) net.Address.initPosix(sa) else null,
        else => null,
    };
}
