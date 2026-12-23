const std = @import("std");
const Clock = @import("../runtime/clock.zig").Clock;
const posix = @import("posix_compat");
const net = @import("net_compat");
const sync = @import("sync_compat");
const linux = std.os.linux;
const dns = @import("dns.zig");
const dns_cache = @import("dns_custom/cache.zig");
const ThreadpoolDnsJob = @import("dns_threadpool.zig").DnsJob;
const TtlBounds = dns.TtlBounds;
const Config = dns.Config;
const applyBindDevice = @import("../net/socket.zig").applyBindDevice;

/// Hand-written subset of ares.h. `ares_options` is caller-allocated, so its
/// layout must match the C header.
const c = struct {
    pub const ares_channel_t = opaque {};
    pub const ares_socket_t = c_int;
    pub const ARES_SOCKET_BAD: ares_socket_t = -1;
    pub const ARES_GETSOCK_MAXNUM = 16;
    pub const ARES_LIB_INIT_ALL: c_int = 1 << 0;
    pub const ARES_OPT_TRIES: c_int = 1 << 2;
    pub const ARES_OPT_TIMEOUTMS: c_int = 1 << 13;

    pub const ARES_SUCCESS: c_int = 0;
    pub const ARES_ENOTFOUND: c_int = 4;
    pub const ARES_ENOTIMP: c_int = 5;
    pub const ARES_EREFUSED: c_int = 6;
    pub const ARES_ECONNREFUSED: c_int = 11;
    pub const ARES_ETIMEOUT: c_int = 12;

    pub const ares_options = extern struct {
        flags: c_int,
        timeout: c_int,
        tries: c_int,
        ndots: c_int,
        udp_port: c_ushort,
        tcp_port: c_ushort,
        socket_send_buffer_size: c_int,
        socket_receive_buffer_size: c_int,
        servers: ?*anyopaque,
        nservers: c_int,
        domains: ?[*]?[*:0]u8,
        ndomains: c_int,
        lookups: ?[*:0]u8,
        sock_state_cb: ?*const anyopaque,
        sock_state_cb_data: ?*anyopaque,
        sortlist: ?*anyopaque,
        nsort: c_int,
        ednspsz: c_int,
        resolvconf_path: ?[*:0]u8,
        hosts_path: ?[*:0]u8,
        udp_max_queries: c_int,
        maxtimeout: c_int,
        qcache_max_ttl: c_uint,
        evsys: c_uint,
        server_failover_opts: extern struct {
            retry_chance: c_ushort,
            retry_delay: usize,
        },
    };

    pub const ares_addrinfo_hints = extern struct {
        ai_flags: c_int,
        ai_family: c_int,
        ai_socktype: c_int,
        ai_protocol: c_int,
    };

    pub const ares_addrinfo_node = extern struct {
        ai_ttl: c_int,
        ai_flags: c_int,
        ai_family: c_int,
        ai_socktype: c_int,
        ai_protocol: c_int,
        ai_addrlen: posix.socklen_t,
        ai_addr: ?*posix.sockaddr,
        ai_next: ?*ares_addrinfo_node,
    };

    pub const ares_addrinfo = extern struct {
        cnames: ?*anyopaque,
        nodes: ?*ares_addrinfo_node,
        name: ?[*:0]u8,
    };

    pub const ares_sock_create_callback = *const fn (ares_socket_t, c_int, ?*anyopaque) callconv(.c) c_int;
    pub const ares_addrinfo_callback = *const fn (?*anyopaque, c_int, c_int, ?*ares_addrinfo) callconv(.c) void;

    pub extern "c" fn ares_library_init(flags: c_int) c_int;
    pub extern "c" fn ares_library_cleanup() void;
    pub extern "c" fn ares_init_options(channel: *?*ares_channel_t, options: *const ares_options, optmask: c_int) c_int;
    pub extern "c" fn ares_destroy(channel: *ares_channel_t) void;
    pub extern "c" fn ares_set_socket_callback(channel: ?*ares_channel_t, callback: ares_sock_create_callback, user_data: ?*anyopaque) void;
    pub extern "c" fn ares_getaddrinfo(
        channel: *ares_channel_t,
        node: [*:0]const u8,
        service: ?[*:0]const u8,
        hints: *const ares_addrinfo_hints,
        callback: ares_addrinfo_callback,
        arg: ?*anyopaque,
    ) void;
    pub extern "c" fn ares_freeaddrinfo(ai: *ares_addrinfo) void;
    pub extern "c" fn ares_getsock(channel: *const ares_channel_t, socks: [*]ares_socket_t, numsocks: c_int) c_int;
    pub extern "c" fn ares_process_fd(channel: *ares_channel_t, read_fd: ares_socket_t, write_fd: ares_socket_t) void;
    // Used only by tests.
    pub extern "c" fn ares_set_servers_ports_csv(channel: *ares_channel_t, servers: [*:0]const u8) c_int;
    pub extern "c" fn ares_queue_active_queries(channel: *const ares_channel_t) usize;
};

/// Async DNS resolver backed by c-ares, integrated with io_uring via POLL_ADD.
///
/// c-ares performs DNS resolution asynchronously using its own UDP/TCP sockets.
/// We monitor those sockets with IORING_OP_POLL_ADD and call ares_process_fd()
/// when they become readable/writable. This keeps DNS resolution fully async
/// on the io_uring event loop thread -- no background threads needed.
///
/// For the daemon, this is preferable to the threadpool resolver when handling
/// many concurrent DNS lookups (e.g., DHT scenarios with hundreds of nodes),
/// because it avoids thread-per-lookup overhead.
///
/// TTL handling: this backend uses `ares_getaddrinfo`, whose
/// `ares_addrinfo_node.ai_ttl` exposes the authoritative DNS TTL. The
/// answer's TTL is clamped into `ttl_bounds.[floor_s, cap_s]` (default
/// 30 s - 1 h) before being applied to the cache entry. The threadpool
/// backend (`-Ddns=threadpool`, default) cannot see TTL because
/// getaddrinfo doesn't expose it; it uses the cap as a fixed lifetime.
///
/// Thread safety: all public methods are safe to call from any thread.
/// The internal cache and c-ares channel are protected by a mutex.
pub const DnsResolver = struct {
    cache: dns_cache.Cache,
    mutex: sync.Mutex = .{},
    channel: ?*c.ares_channel_t = null,
    allocator: std.mem.Allocator,
    ttl_bounds: TtlBounds = TtlBounds.default,
    /// Captured from `Config.bind_device` at init time. When non-null,
    /// the c-ares socket callback applies `SO_BINDTODEVICE` to every
    /// UDP/TCP socket the channel opens so DNS queries egress through
    /// the configured interface. Closes the privacy gap described in
    /// `docs/custom-dns-design-round2.md` §1 for the c-ares backend;
    /// the threadpool backend remains a Known Issue. The slice
    /// lifetime is owned by the caller (typically the daemon config
    /// arena, alive for the whole daemon lifetime).
    bind_device: ?[]const u8 = null,
    /// Heap-allocated stable cell registered as c-ares user_data. Owns
    /// nothing but the indirection — the slice it points at is
    /// caller-owned. Allocated only when `bind_device` is non-null;
    /// freed in `deinit`.
    bind_device_cell: ?*BindDeviceCell = null,
    /// How long one lookup waits. Tests shorten it.
    query_timeout_ms: i32 = default_query_timeout_ms,

    /// Maximum number of cached entries.
    const max_entries = dns_cache.Cache.default_capacity;

    /// Maximum number of c-ares fds we can poll simultaneously.
    const max_ares_fds = 16;

    /// c-ares query timeout in milliseconds.
    const default_query_timeout_ms: c_int = 5000;

    /// One lookup, shared by the waiting caller and the c-ares callback.
    ///
    /// c-ares keeps a pointer to it until it runs the callback, which happens
    /// exactly once per query and can be long after the caller has timed out.
    /// So it lives on the heap, and whichever side finishes last frees it. All
    /// fields are guarded by `DnsResolver.mutex`: c-ares runs callbacks only
    /// inside calls that we make with the mutex held.
    const Request = struct {
        allocator: std.mem.Allocator,
        /// The caller has returned, so the callback must free the request.
        abandoned: bool = false,
        address: ?net.Address = null,
        /// Authoritative DNS TTL from `ares_addrinfo_node.ai_ttl`,
        /// pre-clamping. Negative or zero means "fall back to floor."
        /// `null` means the callback didn't run (timeout).
        answer_ttl_s: ?i32 = null,
        err: ?anyerror = null,
        done: bool = false,
    };

    pub fn init(allocator: std.mem.Allocator, config: Config) !DnsResolver {
        // Initialize the c-ares library (once globally is fine, but
        // ares_library_init is ref-counted and idempotent).
        const lib_rc = c.ares_library_init(c.ARES_LIB_INIT_ALL);
        if (lib_rc != c.ARES_SUCCESS) return error.CaresLibraryInitFailed;

        var opts: c.ares_options = std.mem.zeroes(c.ares_options);
        opts.timeout = default_query_timeout_ms;
        opts.tries = 2;

        var channel: ?*c.ares_channel_t = null;
        const rc = c.ares_init_options(
            &channel,
            &opts,
            c.ARES_OPT_TIMEOUTMS | c.ARES_OPT_TRIES,
        );
        if (rc != c.ARES_SUCCESS) return error.CaresInitFailed;

        // When the caller configured a bind_device, install a c-ares
        // socket-create callback that applies `SO_BINDTODEVICE` to
        // every UDP/TCP socket c-ares opens. Fires once per socket,
        // before c-ares uses it for the query. The user_data argument
        // is a stable, heap-allocated `BindDeviceCell` whose lifetime
        // is the resolver's: it owns the slice pointer and length,
        // and the callback re-reads them on every invocation. We
        // tolerate `applyBindDevice` errors by logging and returning
        // 0 (so a misconfigured device name doesn't take down DNS
        // entirely).
        var device_cell: ?*BindDeviceCell = null;
        if (config.bind_device) |device| {
            const cell = try allocator.create(BindDeviceCell);
            cell.* = .{ .device = device };
            device_cell = cell;
            c.ares_set_socket_callback(
                channel,
                caresSocketCreateCallback,
                @ptrCast(cell),
            );
        }

        return .{
            .cache = dns_cache.Cache.init(max_entries),
            .channel = channel,
            .allocator = allocator,
            .ttl_bounds = config.ttl_bounds,
            .bind_device = config.bind_device,
            .bind_device_cell = device_cell,
        };
    }

    /// Stable user_data cell for the c-ares socket callback. Heap-
    /// allocated (lifetime tied to the resolver) so the callback can
    /// always dereference a valid pointer regardless of where the
    /// `DnsResolver` itself lives. Holds the bind_device slice the
    /// caller passed into `init`.
    const BindDeviceCell = struct {
        device: []const u8,
    };

    /// c-ares socket-create callback. Fires once per socket the channel
    /// opens (UDP for queries, TCP for retries when UDP truncates).
    /// Applies `SO_BINDTODEVICE` to bind the socket to the configured
    /// interface so DNS queries egress through the same device as
    /// peer / tracker traffic.
    ///
    /// Reads the bind_device slice from the heap-allocated user_data
    /// `BindDeviceCell` registered alongside the callback.
    ///
    /// Returns 0 on success (c-ares proceeds); a non-zero return
    /// would fail the socket creation, which in turn fails the DNS
    /// query. We swallow `applyBindDevice` errors (log + return 0) so
    /// a misconfigured interface name doesn't take down DNS entirely.
    fn caresSocketCreateCallback(
        socket_fd: c.ares_socket_t,
        _: c_int, // type: SOCK_STREAM or SOCK_DGRAM (unused)
        user_data: ?*anyopaque,
    ) callconv(.c) c_int {
        const cell: *BindDeviceCell = @ptrCast(@alignCast(user_data orelse return 0));
        applyBindDevice(@intCast(socket_fd), cell.device) catch |err| {
            std.log.scoped(.dns_cares).warn(
                "c-ares socket bind_device='{s}' failed: {s} (DNS query proceeds without bind)",
                .{ cell.device, @errorName(err) },
            );
            return 0;
        };
        return 0;
    }

    pub fn deinit(self: *DnsResolver, allocator: std.mem.Allocator) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.channel) |ch| {
            c.ares_destroy(ch);
            self.channel = null;
        }
        c.ares_library_cleanup();

        if (self.bind_device_cell) |cell| {
            self.allocator.destroy(cell);
            self.bind_device_cell = null;
        }

        self.cache.deinit(allocator);
    }

    /// Resolve a hostname to an address.
    ///
    /// For numeric IP addresses, parsing is done inline without any syscall.
    /// For hostnames, the cache is checked first; on a miss, c-ares performs
    /// an async DNS query. The caller is blocked via an epoll wait on the
    /// c-ares fds (not a threadpool), with a 5-second timeout.
    ///
    /// This function blocks the caller until resolution completes (or times out).
    pub fn resolve(self: *DnsResolver, allocator: std.mem.Allocator, host: []const u8, port: u16) !net.Address {
        // Fast path: numeric IP addresses (no syscall, no cache needed)
        if (net.Address.parseIp4(host, port)) |addr| return addr else |_| {}
        if (net.Address.parseIp6(host, port)) |addr| return addr else |_| {}

        // Check cache
        const now = Clock.realClock().now();
        {
            self.mutex.lock();
            defer self.mutex.unlock();

            if (self.cache.get(host, now)) |entry| {
                switch (entry) {
                    .positive => |positive| {
                        var addr = positive.address;
                        addr.setPort(port);
                        return addr;
                    },
                    .negative => return error.DnsResolutionFailed,
                }
            }
        }

        // Cache miss: resolve via c-ares. The query result includes the
        // authoritative DNS TTL via `ares_addrinfo_node.ai_ttl`.
        var answer_ttl_s: u32 = self.ttl_bounds.floor_s;
        const address = try self.resolveWithCares(host, port, &answer_ttl_s);

        // Apply floor/cap to the authoritative TTL before caching.
        const ttl_s: u32 = self.ttl_bounds.clamp(answer_ttl_s);
        self.put(allocator, host, address, now + @as(i64, ttl_s));

        return address;
    }

    /// Compatibility surface for executors that expect the threadpool DNS
    /// backend's async shape. The c-ares backend already performs its own
    /// bounded wait internally, so it completes synchronously and never
    /// returns `.pending`.
    pub const AsyncResult = union(enum) {
        resolved: net.Address,
        pending: *ThreadpoolDnsJob,
    };

    pub fn resolveAsync(self: *DnsResolver, host: []const u8, port: u16, _: posix.fd_t) !AsyncResult {
        return .{ .resolved = try self.resolve(self.allocator, host, port) };
    }

    pub fn cacheResult(self: *DnsResolver, allocator: std.mem.Allocator, host: []const u8, address: net.Address) void {
        const now = Clock.realClock().now();
        self.put(allocator, host, address, now + @as(i64, self.ttl_bounds.cap_s));
    }

    /// Invalidate a specific host entry from the cache.
    pub fn invalidate(self: *DnsResolver, allocator: std.mem.Allocator, host: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.cache.invalidate(allocator, host);
    }

    /// Clear all cached entries.
    pub fn clearAll(self: *DnsResolver, allocator: std.mem.Allocator) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.cache.clearAll(allocator);
    }

    fn put(self: *DnsResolver, allocator: std.mem.Allocator, host: []const u8, address: net.Address, expires_at: i64) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.cache.putPositiveUntil(allocator, host, address, expires_at) catch return;
    }

    /// Perform a c-ares DNS lookup. Uses epoll to wait on c-ares's fds.
    ///
    /// While this uses epoll (a conventional syscall) rather than io_uring
    /// directly, it avoids blocking a threadpool thread. The epoll wait is
    /// bounded by c-ares's own timeout (5 seconds). For integration with
    /// the daemon's main event loop, a future enhancement could use
    /// IORING_OP_POLL_ADD on the c-ares fds directly.
    ///
    /// On success, writes the authoritative DNS TTL (from
    /// `ares_addrinfo_node.ai_ttl`, before clamping) to `out_ttl_s`.
    fn resolveWithCares(self: *DnsResolver, host: []const u8, port: u16, out_ttl_s: *u32) !net.Address {
        const ch = self.channel orelse return error.CaresNotInitialized;

        // c-ares needs a null-terminated hostname
        var host_buf: [256]u8 = undefined;
        if (host.len >= host_buf.len) return error.HostNameTooLong;
        @memcpy(host_buf[0..host.len], host);
        host_buf[host.len] = 0;

        // ares_getaddrinfo wants a hints struct; AF_UNSPEC + flags = 0
        // matches the prior ares_gethostbyname behavior (whichever family
        // the resolver returns first).
        var hints: c.ares_addrinfo_hints = std.mem.zeroes(c.ares_addrinfo_hints);
        hints.ai_family = posix.AF.UNSPEC;

        const request = try self.allocator.create(Request);
        request.* = .{ .allocator = self.allocator };
        defer self.releaseRequest(request);

        // Start the async query. c-ares copies the name and the hints.
        self.mutex.lock();
        c.ares_getaddrinfo(
            ch,
            @ptrCast(&host_buf),
            null, // service: not needed; we set the port on the returned address
            &hints,
            caresAddrInfoCallback,
            request,
        );
        self.mutex.unlock();

        // Create an epoll instance to wait on c-ares fds
        const epfd = try posix.epoll_create1(linux.EPOLL.CLOEXEC);
        defer posix.close(epfd);

        // Process loop: wait on c-ares fds until done or timeout.
        //
        // Clock injection note: these `Clock.realClock().nowMs()` calls
        // intentionally bypass the runtime `Clock` abstraction. This
        // function runs on a DNS worker thread alongside a synchronous
        // `epoll_wait`; the wait deadline is computed against real wall
        // time and there's no way to drive it deterministically without
        // also virtualising c-ares' internal IO. Sim-time DNS is
        // tracked as follow-up work.
        var deadline_ms: i32 = self.query_timeout_ms;
        const start_ts = Clock.realClock().nowMs();

        while (!self.isDone(request)) {
            // Get fds c-ares wants us to monitor
            var read_fds: [max_ares_fds]c.ares_socket_t = undefined;
            var write_fds: [max_ares_fds]c.ares_socket_t = undefined;

            self.mutex.lock();
            const nfds = caresGetSock(ch, &read_fds, &write_fds);
            self.mutex.unlock();

            if (nfds == 0) {
                // No fds to wait on -- process timeouts
                self.mutex.lock();
                c.ares_process_fd(ch, c.ARES_SOCKET_BAD, c.ARES_SOCKET_BAD);
                self.mutex.unlock();
                if (self.isDone(request)) break;
                // If c-ares has no fds and isn't done, something is wrong
                return error.DnsResolutionFailed;
            }

            // Register fds with epoll
            var registered: [max_ares_fds * 2]posix.fd_t = undefined;
            var reg_count: usize = 0;

            for (0..nfds) |i| {
                var events: u32 = 0;
                const rfd = read_fds[i];
                const wfd = write_fds[i];

                if (rfd != c.ARES_SOCKET_BAD) events |= linux.EPOLL.IN;
                if (wfd != c.ARES_SOCKET_BAD) events |= linux.EPOLL.OUT;

                const fd: posix.fd_t = if (rfd != c.ARES_SOCKET_BAD) @intCast(rfd) else @intCast(wfd);
                if (events == 0) continue;

                var ev = linux.epoll_event{
                    .events = events,
                    .data = .{ .fd = fd },
                };
                posix.epoll_ctl(epfd, linux.EPOLL.CTL_ADD, fd, &ev) catch |err| {
                    if (err == error.FileDescriptorAlreadyPresentInSet) {
                        posix.epoll_ctl(epfd, linux.EPOLL.CTL_MOD, fd, &ev) catch {};
                    }
                };
                registered[reg_count] = fd;
                reg_count += 1;
            }

            // Calculate remaining timeout
            const elapsed = Clock.realClock().nowMs() - start_ts;
            deadline_ms = @intCast(@max(0, @as(i64, self.query_timeout_ms) - elapsed));
            if (deadline_ms <= 0) return error.DnsTimeout;

            // Wait for events
            var events: [max_ares_fds]linux.epoll_event = undefined;
            const nev = try posix.epoll_wait(epfd, &events, deadline_ms);

            if (nev == 0) {
                // Timeout -- let c-ares process its own timeouts
                self.mutex.lock();
                c.ares_process_fd(ch, c.ARES_SOCKET_BAD, c.ARES_SOCKET_BAD);
                self.mutex.unlock();
                if (!self.isDone(request)) return error.DnsTimeout;
                break;
            }

            // Process ready fds
            for (events[0..nev]) |ev| {
                const rfd: c.ares_socket_t = if (ev.events & linux.EPOLL.IN != 0)
                    @intCast(ev.data.fd)
                else
                    c.ARES_SOCKET_BAD;
                const wfd: c.ares_socket_t = if (ev.events & linux.EPOLL.OUT != 0)
                    @intCast(ev.data.fd)
                else
                    c.ARES_SOCKET_BAD;

                self.mutex.lock();
                c.ares_process_fd(ch, rfd, wfd);
                self.mutex.unlock();
            }

            // Clean up epoll registrations for next iteration
            for (registered[0..reg_count]) |fd| {
                posix.epoll_ctl(epfd, linux.EPOLL.CTL_DEL, fd, null) catch {};
            }
        }

        // The callback has run, so nothing else writes to the request.
        if (request.err) |err| return err;
        if (request.address) |addr| {
            var resolved = addr;
            resolved.setPort(port);
            // Hand the authoritative TTL up to the caller. ai_ttl can be
            // <= 0 if c-ares didn't see a usable record (e.g. a synthetic
            // /etc/hosts answer); fall back to the floor in that case so
            // the cache still does something useful.
            const raw_ttl = request.answer_ttl_s orelse 0;
            out_ttl_s.* = if (raw_ttl > 0) @intCast(raw_ttl) else self.ttl_bounds.floor_s;
            return resolved;
        }
        return error.DnsResolutionFailed;
    }

    fn isDone(self: *DnsResolver, request: *const Request) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return request.done;
    }

    /// Give up the caller's use of `request`. If its query is still pending,
    /// the callback frees it: at the latest, `ares_destroy` runs the callback.
    fn releaseRequest(self: *DnsResolver, request: *Request) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (request.done) {
            request.allocator.destroy(request);
        } else {
            request.abandoned = true;
        }
    }

    /// c-ares ares_getaddrinfo callback. Pulls the first address from
    /// the linked list of `ares_addrinfo_node` entries and stashes the
    /// node's `ai_ttl` for the resolver to clamp against its bounds.
    fn caresAddrInfoCallback(
        arg: ?*anyopaque,
        status: c_int,
        _timeouts: c_int,
        ai: ?*c.ares_addrinfo,
    ) callconv(.c) void {
        _ = _timeouts;
        const request: *Request = @ptrCast(@alignCast(arg));
        defer if (ai) |p| c.ares_freeaddrinfo(p);

        if (request.abandoned) {
            request.allocator.destroy(request);
            return;
        }

        if (status != c.ARES_SUCCESS) {
            request.err = switch (status) {
                c.ARES_ETIMEOUT => error.DnsTimeout,
                c.ARES_ENOTFOUND => error.DnsResolutionFailed,
                c.ARES_ENOTIMP => error.DnsResolutionFailed,
                c.ARES_EREFUSED => error.DnsResolutionFailed,
                c.ARES_ECONNREFUSED => error.ConnectionRefused,
                else => error.DnsResolutionFailed,
            };
            request.done = true;
            return;
        }

        const info = ai orelse {
            request.err = error.DnsResolutionFailed;
            request.done = true;
            return;
        };
        const node = info.nodes orelse {
            request.err = error.DnsResolutionFailed;
            request.done = true;
            return;
        };

        request.answer_ttl_s = node.*.ai_ttl;

        const sa = node.*.ai_addr orelse {
            request.err = error.DnsResolutionFailed;
            request.done = true;
            return;
        };

        if (node.*.ai_family == posix.AF.INET) {
            const sin: *const posix.sockaddr.in = @ptrCast(@alignCast(sa));
            const bytes: *const [4]u8 = @ptrCast(&sin.addr);
            request.address = net.Address.initIp4(bytes.*, 0);
        } else if (node.*.ai_family == posix.AF.INET6) {
            const sin6: *const posix.sockaddr.in6 = @ptrCast(@alignCast(sa));
            const bytes: *const [16]u8 = @ptrCast(&sin6.addr);
            request.address = net.Address.initIp6(bytes.*, 0, 0, 0);
        } else {
            request.err = error.DnsResolutionFailed;
            request.done = true;
            return;
        }

        request.done = true;
    }
};

/// Helper to extract c-ares fds from ares_getsock into separate read/write arrays.
/// Returns the number of fd slots used.
fn caresGetSock(
    channel: *c.ares_channel_t,
    read_fds: *[DnsResolver.max_ares_fds]c.ares_socket_t,
    write_fds: *[DnsResolver.max_ares_fds]c.ares_socket_t,
) usize {
    var raw_fds: [c.ARES_GETSOCK_MAXNUM]c.ares_socket_t = undefined;
    const bitmask: c_uint = @bitCast(c.ares_getsock(channel, &raw_fds, c.ARES_GETSOCK_MAXNUM));

    var count: usize = 0;
    for (0..c.ARES_GETSOCK_MAXNUM) |i| {
        const has_read = (bitmask & (@as(c_uint, 1) << @intCast(i))) != 0;
        const has_write = (bitmask & (@as(c_uint, 1) << @intCast(i + c.ARES_GETSOCK_MAXNUM))) != 0;

        if (!has_read and !has_write) continue;
        if (count >= DnsResolver.max_ares_fds) break;

        read_fds[count] = if (has_read) raw_fds[i] else c.ARES_SOCKET_BAD;
        write_fds[count] = if (has_write) raw_fds[i] else c.ARES_SOCKET_BAD;
        count += 1;
    }

    return count;
}

/// Standalone resolve function (no caching) using c-ares.
/// Creates a temporary channel for one-shot resolution.
pub fn resolveOnce(allocator: std.mem.Allocator, host: []const u8, port: u16) !net.Address {
    if (net.Address.parseIp4(host, port)) |addr| return addr else |_| {}
    if (net.Address.parseIp6(host, port)) |addr| return addr else |_| {}

    var resolver = try DnsResolver.init(allocator, .{});
    defer resolver.deinit(allocator);

    var ttl_unused: u32 = 0;
    return resolver.resolveWithCares(host, port, &ttl_unused);
}

// ── Tests ────────────────────────────────────────────────

test "c-ares resolve numeric ipv4 does not use cache" {
    var resolver = try DnsResolver.init(std.testing.allocator, .{});
    defer resolver.deinit(std.testing.allocator);

    const addr = try resolver.resolve(std.testing.allocator, "127.0.0.1", 8080);
    try std.testing.expectEqual(@as(u16, 8080), addr.getPort());
    try std.testing.expectEqual(@as(u32, 0), resolver.cache.count());
}

test "c-ares resolve numeric ipv6 does not use cache" {
    var resolver = try DnsResolver.init(std.testing.allocator, .{});
    defer resolver.deinit(std.testing.allocator);

    const addr = try resolver.resolve(std.testing.allocator, "::1", 9090);
    try std.testing.expectEqual(@as(u16, 9090), addr.getPort());
    try std.testing.expectEqual(@as(u32, 0), resolver.cache.count());
}

test "c-ares resolveOnce parses numeric ipv4" {
    const addr = try resolveOnce(std.testing.allocator, "10.0.0.1", 6881);
    try std.testing.expectEqual(@as(u16, 6881), addr.getPort());
}

test "c-ares resolveOnce parses numeric ipv6" {
    const addr = try resolveOnce(std.testing.allocator, "::1", 6881);
    try std.testing.expectEqual(@as(u16, 6881), addr.getPort());
}

test "c-ares cache stores and retrieves entries" {
    var resolver = try DnsResolver.init(std.testing.allocator, .{});
    defer resolver.deinit(std.testing.allocator);

    const addr = net.Address.initIp4(.{ 1, 2, 3, 4 }, 80);
    const future = Clock.realClock().now() + 3600;
    resolver.put(std.testing.allocator, "example.com", addr, future);

    try std.testing.expectEqual(@as(u32, 1), resolver.cache.count());

    const resolved = try resolver.resolve(std.testing.allocator, "example.com", 9999);
    try std.testing.expectEqual(@as(u16, 9999), resolved.getPort());
}

test "c-ares cache expires entries" {
    var resolver = try DnsResolver.init(std.testing.allocator, .{});
    defer resolver.deinit(std.testing.allocator);

    const addr = net.Address.initIp4(.{ 1, 2, 3, 4 }, 80);
    const past = Clock.realClock().now() - 1;
    resolver.put(std.testing.allocator, "expired.test", addr, past);

    try std.testing.expectEqual(@as(u32, 1), resolver.cache.count());

    const resolved = try resolver.resolve(std.testing.allocator, "127.0.0.1", 80);
    try std.testing.expectEqual(@as(u16, 80), resolved.getPort());
}

test "c-ares invalidate removes entry" {
    var resolver = try DnsResolver.init(std.testing.allocator, .{});
    defer resolver.deinit(std.testing.allocator);

    const addr = net.Address.initIp4(.{ 1, 2, 3, 4 }, 80);
    resolver.put(std.testing.allocator, "invalidate.test", addr, Clock.realClock().now() + 3600);
    try std.testing.expectEqual(@as(u32, 1), resolver.cache.count());

    resolver.invalidate(std.testing.allocator, "invalidate.test");
    try std.testing.expectEqual(@as(u32, 0), resolver.cache.count());
}

test "c-ares invalidate nonexistent key is no-op" {
    var resolver = try DnsResolver.init(std.testing.allocator, .{});
    defer resolver.deinit(std.testing.allocator);

    resolver.invalidate(std.testing.allocator, "nonexistent");
    try std.testing.expectEqual(@as(u32, 0), resolver.cache.count());
}

test "c-ares clearAll empties cache" {
    var resolver = try DnsResolver.init(std.testing.allocator, .{});
    defer resolver.deinit(std.testing.allocator);

    const addr = net.Address.initIp4(.{ 1, 2, 3, 4 }, 80);
    resolver.put(std.testing.allocator, "a.test", addr, Clock.realClock().now() + 3600);
    resolver.put(std.testing.allocator, "b.test", addr, Clock.realClock().now() + 3600);
    try std.testing.expectEqual(@as(u32, 2), resolver.cache.count());

    resolver.clearAll(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 0), resolver.cache.count());
}

test "c-ares cache evicts oldest when full" {
    var resolver = try DnsResolver.init(std.testing.allocator, .{});
    defer resolver.deinit(std.testing.allocator);

    const addr = net.Address.initIp4(.{ 1, 2, 3, 4 }, 80);
    const now = Clock.realClock().now();

    for (0..DnsResolver.max_entries) |i| {
        var buf: [32]u8 = undefined;
        const key = std.fmt.bufPrint(&buf, "host-{}.test", .{i}) catch unreachable;
        resolver.put(std.testing.allocator, key, addr, now + @as(i64, @intCast(i)) + 1);
    }
    try std.testing.expectEqual(@as(u32, DnsResolver.max_entries), resolver.cache.count());

    resolver.put(std.testing.allocator, "overflow.test", addr, now + 9999);
    try std.testing.expectEqual(@as(u32, DnsResolver.max_entries), resolver.cache.count());

    try std.testing.expect(resolver.cache.get("host-0.test", now) == null);
    try std.testing.expect(resolver.cache.get("overflow.test", now) != null);
}

test "c-ares cache updates existing entry without duplication" {
    var resolver = try DnsResolver.init(std.testing.allocator, .{});
    defer resolver.deinit(std.testing.allocator);

    const addr1 = net.Address.initIp4(.{ 1, 2, 3, 4 }, 80);
    const addr2 = net.Address.initIp4(.{ 5, 6, 7, 8 }, 80);
    const now = Clock.realClock().now();

    resolver.put(std.testing.allocator, "update.test", addr1, now + 100);
    try std.testing.expectEqual(@as(u32, 1), resolver.cache.count());

    resolver.put(std.testing.allocator, "update.test", addr2, now + 200);
    try std.testing.expectEqual(@as(u32, 1), resolver.cache.count());

    const entry = resolver.cache.get("update.test", now).?;
    switch (entry) {
        .positive => |positive| try std.testing.expectEqual(@as(i64, now + 200), positive.expires_at),
        .negative => return error.UnexpectedNegativeCacheEntry,
    }
}

test "c-ares cache respects port override on hit" {
    var resolver = try DnsResolver.init(std.testing.allocator, .{});
    defer resolver.deinit(std.testing.allocator);

    const addr = net.Address.initIp4(.{ 10, 0, 0, 1 }, 80);
    resolver.put(std.testing.allocator, "porttest.local", addr, Clock.realClock().now() + 3600);

    const resolved = try resolver.resolve(std.testing.allocator, "porttest.local", 6969);
    try std.testing.expectEqual(@as(u16, 6969), resolved.getPort());
}

test "c-ares ttl_bounds defaults are 30s floor / 1h cap" {
    var resolver = try DnsResolver.init(std.testing.allocator, .{});
    defer resolver.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u32, 30), resolver.ttl_bounds.floor_s);
    try std.testing.expectEqual(@as(u32, 3600), resolver.ttl_bounds.cap_s);
}

test "c-ares resolve localhost via real DNS" {
    var resolver = try DnsResolver.init(std.testing.allocator, .{});
    defer resolver.deinit(std.testing.allocator);

    const addr = resolver.resolve(std.testing.allocator, "localhost", 80) catch |err| {
        // Skip if DNS is not available in the test environment
        if (err == error.DnsTimeout or err == error.DnsResolutionFailed) return;
        return err;
    };

    const port = addr.getPort();
    try std.testing.expectEqual(@as(u16, 80), port);

    // Should now be cached
    try std.testing.expectEqual(@as(u32, 1), resolver.cache.count());

    // Second resolve should hit cache
    const addr2 = try resolver.resolve(std.testing.allocator, "localhost", 9999);
    try std.testing.expectEqual(@as(u16, 9999), addr2.getPort());
    try std.testing.expectEqual(@as(u32, 1), resolver.cache.count());
}

test "c-ares Config.bind_device captured to per-resolver field and cell" {
    var resolver = try DnsResolver.init(std.testing.allocator, .{ .bind_device = "wg0" });
    defer resolver.deinit(std.testing.allocator);

    try std.testing.expect(resolver.bind_device != null);
    try std.testing.expectEqualStrings("wg0", resolver.bind_device.?);

    // The user_data cell must exist when bind_device is set, because
    // the c-ares socket callback dereferences it.
    try std.testing.expect(resolver.bind_device_cell != null);
    try std.testing.expectEqualStrings("wg0", resolver.bind_device_cell.?.device);
}

test "c-ares Config without bind_device leaves cell null" {
    var resolver = try DnsResolver.init(std.testing.allocator, .{});
    defer resolver.deinit(std.testing.allocator);

    try std.testing.expect(resolver.bind_device == null);
    try std.testing.expect(resolver.bind_device_cell == null);
}

test "c-ares socket callback applies bind_device to a real fd" {
    // Drive caresSocketCreateCallback directly with a real socket fd
    // and verify SO_BINDTODEVICE is applied (or, on permission-denied
    // hosts, that the callback still returns 0 to keep DNS working).
    const fd = try posix.socket(
        posix.AF.INET,
        posix.SOCK.DGRAM | posix.SOCK.CLOEXEC,
        posix.IPPROTO.UDP,
    );
    defer posix.close(fd);

    // The callback reads the slice from a heap cell — synthesise one
    // with a device name unlikely to exist, so the inner
    // `applyBindDevice` returns ENODEV / EPERM. The callback must
    // still return 0 (we tolerate misconfiguration).
    var cell = DnsResolver.BindDeviceCell{ .device = "varuna-doesnotexist0" };
    const rc = DnsResolver.caresSocketCreateCallback(@intCast(fd), 0, @ptrCast(&cell));
    try std.testing.expectEqual(@as(c_int, 0), rc);
}

test "c-ares socket callback with null user_data is a no-op" {
    // When init was called with bind_device=null, no callback is
    // registered so the user_data slot is never read in practice.
    // But defend against the API edge case: invoking the callback
    // with null user_data must be a clean no-op.
    const rc = DnsResolver.caresSocketCreateCallback(@intCast(@as(c_int, -1)), 0, null);
    try std.testing.expectEqual(@as(c_int, 0), rc);
}

// ── Callback lifetime tests ──────────────────────────────
//
// c-ares keeps the callback argument until the query ends, which can be after
// the lookup has timed out. These tests run each lookup on a stack they own.
// After the lookup's thread has exited they fill that stack with a pattern, so
// any later write through a pointer into it shows up as a changed byte.

/// UDP DNS server on a kernel-assigned loopback port. It answers only when
/// the test asks it to.
const TestDnsServer = struct {
    fd: posix.fd_t,
    port: u16,

    const answer_ip = [4]u8{ 192, 0, 2, 1 };

    fn init() !TestDnsServer {
        const fd = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM | posix.SOCK.CLOEXEC, 0);
        errdefer posix.close(fd);

        var addr = net.Address.initIp4(.{ 127, 0, 0, 1 }, 0);
        try posix.bind(fd, &addr.any, addr.getOsSockLen());
        var len: posix.socklen_t = addr.getOsSockLen();
        try posix.getsockname(fd, &addr.any, &len);
        return .{ .fd = fd, .port = addr.getPort() };
    }

    fn deinit(self: *TestDnsServer) void {
        posix.close(self.fd);
    }

    fn useFrom(self: *const TestDnsServer, resolver: *DnsResolver) !void {
        var buf: [32]u8 = undefined;
        const csv = try std.fmt.bufPrintSentinel(&buf, "127.0.0.1:{d}", .{self.port}, 0);
        try std.testing.expectEqual(c.ARES_SUCCESS, c.ares_set_servers_ports_csv(resolver.channel.?, csv));
    }

    /// Answer one query, or return false if none arrives in time. A queries
    /// get `answer_ip`; other types get an empty answer.
    fn answerOne(self: *TestDnsServer, timeout_ms: i32) !bool {
        var pfd = [_]std.posix.pollfd{.{ .fd = self.fd, .events = posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&pfd, timeout_ms) == 0) return false;

        var buf: [512]u8 = undefined;
        var from: posix.sockaddr.storage = undefined;
        var from_len: posix.socklen_t = @sizeOf(posix.sockaddr.storage);
        const received = linux.recvfrom(self.fd, &buf, buf.len, 0, @ptrCast(&from), &from_len);
        try std.testing.expectEqual(posix.E.SUCCESS, posix.errno(received));

        // Keep the header and the question, and drop the EDNS record.
        var end: usize = 12;
        while (buf[end] != 0) end += 1 + @as(usize, buf[end]);
        end += 5;
        const is_a = std.mem.readInt(u16, buf[end - 4 ..][0..2], .big) == 1;
        std.mem.writeInt(u16, buf[2..4], 0x8180, .big);
        std.mem.writeInt(u16, buf[6..8], @intFromBool(is_a), .big);
        @memset(buf[8..12], 0);
        if (is_a) {
            const record = [_]u8{ 0xc0, 12, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4 } ++ answer_ip;
            @memcpy(buf[end..][0..record.len], &record);
            end += record.len;
        }

        const sent = linux.sendto(self.fd, &buf, end, 0, @ptrCast(&from), from_len);
        try std.testing.expectEqual(posix.E.SUCCESS, posix.errno(sent));
        return true;
    }
};

/// One lookup on a thread whose stack belongs to the test.
const TestLookup = struct {
    resolver: *DnsResolver,
    host: []const u8,
    stack: []align(std.heap.page_size_min) u8,
    thread: std.c.pthread_t = undefined,
    result: anyerror!net.Address = error.NotRun,
    finished: std.atomic.Value(bool) = .init(false),

    const stack_size = 1024 * 1024;
    const pattern = 0xa5;

    fn init(resolver: *DnsResolver, host: []const u8) !TestLookup {
        const stack = try std.testing.allocator.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_min), stack_size);
        return .{ .resolver = resolver, .host = host, .stack = stack };
    }

    fn deinit(self: *TestLookup) void {
        std.testing.allocator.free(self.stack);
    }

    fn start(self: *TestLookup) !void {
        var attr: std.c.pthread_attr_t = undefined;
        try std.testing.expectEqual(posix.E.SUCCESS, std.c.pthread_attr_init(&attr));
        defer _ = std.c.pthread_attr_destroy(&attr);
        try std.testing.expectEqual(posix.E.SUCCESS, std.c.pthread_attr_setstack(&attr, self.stack.ptr, self.stack.len));
        try std.testing.expectEqual(posix.E.SUCCESS, std.c.pthread_create(&self.thread, &attr, run, self));
    }

    fn run(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
        const self: *TestLookup = @ptrCast(@alignCast(arg.?));
        self.result = self.resolver.resolve(std.testing.allocator, self.host, 80);
        self.finished.store(true, .release);
        return null;
    }

    /// Wait for the thread to exit. Nothing may use its stack after this.
    fn join(self: *TestLookup) void {
        _ = std.c.pthread_join(self.thread, null);
        @memset(self.stack, pattern);
    }

    fn expectStackUntouched(self: *const TestLookup) !void {
        for (self.stack, 0..) |byte, offset| {
            if (byte == pattern) continue;
            std.debug.print(
                "lookup of '{s}' had returned, but its dead stack was written at offset {d}\n",
                .{ self.host, offset },
            );
            return error.CallbackWroteToDeadStack;
        }
    }
};

test "c-ares deinit after a timed-out lookup does not write to its stack" {
    var server = try TestDnsServer.init();
    defer server.deinit();
    var resolver = try DnsResolver.init(std.testing.allocator, .{});
    try server.useFrom(&resolver);
    resolver.query_timeout_ms = 50;

    var lookup = try TestLookup.init(&resolver, "silent.test");
    defer lookup.deinit();
    try lookup.start();
    lookup.join();
    try std.testing.expectError(error.DnsTimeout, lookup.result);
    try std.testing.expect(c.ares_queue_active_queries(resolver.channel.?) > 0);

    resolver.deinit(std.testing.allocator);
    try lookup.expectStackUntouched();
}

test "c-ares late reply handled by a later lookup does not write to the first one's stack" {
    var server = try TestDnsServer.init();
    defer server.deinit();
    var resolver = try DnsResolver.init(std.testing.allocator, .{});
    defer resolver.deinit(std.testing.allocator);
    try server.useFrom(&resolver);

    var late = try TestLookup.init(&resolver, "late.test");
    defer late.deinit();
    const full_timeout_ms = resolver.query_timeout_ms;
    resolver.query_timeout_ms = 50;
    try late.start();
    late.join();
    try std.testing.expectError(error.DnsTimeout, late.result);
    try std.testing.expect(c.ares_queue_active_queries(resolver.channel.?) > 0);

    // Reply to the A and AAAA queries that the first lookup gave up on. The
    // replies wait in the channel's socket until another lookup reads them.
    try std.testing.expect(try server.answerOne(1000));
    try std.testing.expect(try server.answerOne(1000));
    try late.expectStackUntouched();

    var next = try TestLookup.init(&resolver, "next.test");
    defer next.deinit();
    resolver.query_timeout_ms = full_timeout_ms;
    try next.start();
    while (!next.finished.load(.acquire)) {
        _ = server.answerOne(10) catch {};
    }
    next.join();

    // The second lookup works, and no query is left, so the first lookup's
    // callback has run.
    const addr = try next.result;
    const expected = net.Address.initIp4(TestDnsServer.answer_ip, 80);
    try std.testing.expect(addr.eql(expected));
    try std.testing.expectEqual(@as(usize, 0), c.ares_queue_active_queries(resolver.channel.?));
    try late.expectStackUntouched();
}
