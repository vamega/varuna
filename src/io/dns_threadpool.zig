const std = @import("std");
const Clock = @import("../runtime/clock.zig").Clock;
const dns = @import("dns.zig");
const dns_cache = @import("dns_cache.zig");
const net = @import("net_compat");
const posix = @import("posix_compat");
const sync = @import("sync_compat");
const TtlBounds = dns.TtlBounds;
const Config = dns.Config;
const Source = @import("bound_socket.zig").Source;

/// Thread-safe DNS resolver with TTL-based caching and a real thread pool.
///
/// Pre-spawns a small pool of worker threads that handle `getaddrinfo` calls.
/// The thread pool avoids the overhead of spawning and joining an
/// OS thread per cache miss.
///
/// TTL handling: `getaddrinfo` does not expose the authoritative DNS TTL,
/// so this backend cannot honor it per-record. Instead, every cached
/// entry uses a fixed lifetime of `ttl_bounds.cap_s` (default: 1 hour).
/// This is a deliberate compromise: 1 hour matches the upper end of
/// typical tracker announce intervals, so a steady-state re-announce
/// hits the cache once per cycle. Recovery from a tracker IP migration
/// is bounded by either (a) a connect-failure invalidation hook firing
/// (see `shouldInvalidateOnConnectError`) or (b) the 1-hour cap. The
/// c-ares backend (`-Ddns=c_ares`) honors authoritative TTLs.
///
/// `getaddrinfo` leaves DNS routing to the system. Varuna cannot apply
/// `network.bind_device` or `network.bind_address` to those lookups.
/// On Linux a device binding therefore disables cache misses.
///
/// Thread safety: all public methods are safe to call from any thread.
/// The internal cache is protected by a mutex; the job queue has its own lock.
pub const DnsResolver = struct {
    cache: dns_cache.Cache,
    cache_mutex: sync.Mutex = .{},
    pool: *ThreadPool,
    ttl_bounds: TtlBounds = TtlBounds.default,
    /// Maximum number of cached entries. Small because a typical torrent
    /// client talks to only a handful of tracker hostnames.
    const max_entries = dns_cache.Cache.default_capacity;

    pub fn init(allocator: std.mem.Allocator, config: Config) !DnsResolver {
        return .{
            .cache = dns_cache.Cache.init(max_entries),
            .pool = try ThreadPool.create(allocator, config.source),
            .ttl_bounds = config.ttl_bounds,
        };
    }

    pub fn deinit(self: *DnsResolver, allocator: std.mem.Allocator) void {
        self.pool.destroy(allocator);

        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();

        self.cache.deinit(allocator);
    }

    /// Resolve a hostname to an address.
    ///
    /// For numeric IP addresses (IPv4 or IPv6), parsing is done inline
    /// without any syscall. For hostnames, the cache is checked first;
    /// on a miss, `getaddrinfo` is dispatched to the thread pool with a
    /// 5-second timeout.
    ///
    /// This function blocks the caller until resolution completes (or
    /// times out). It is intended to be called from background worker
    /// threads, never from the io_uring event loop thread.
    pub fn resolve(self: *DnsResolver, allocator: std.mem.Allocator, host: []const u8, port: u16) !net.Address {
        // Fast path: numeric IP addresses (no syscall, no cache needed)
        if (net.Address.parseIp4(host, port)) |addr| return addr else |_| {}
        if (net.Address.parseIp6(host, port)) |addr| return addr else |_| {}

        // Check cache
        const now = Clock.realClock().now();
        {
            self.cache_mutex.lock();
            defer self.cache_mutex.unlock();

            if (self.cache.get(host, now)) |entry| {
                switch (entry) {
                    .positive => |positive| {
                        // Cache hit -- return with the requested port
                        var addr = positive.address;
                        addr.setPort(port);
                        return addr;
                    },
                    .negative => return error.DnsResolutionFailed,
                }
            }
        }

        // Cache miss: resolve via thread pool
        if (dns.blocksSystemLookup(self.pool.source)) return error.DnsDeviceBindingUnsupported;
        const address = try self.pool.resolve(host, port);

        // Store in cache. getaddrinfo can't expose the authoritative
        // TTL, so use the cap as a fixed lifetime.
        self.put(allocator, host, address, now + @as(i64, self.ttl_bounds.cap_s));

        return address;
    }

    /// Non-blocking DNS resolution for event loops.
    ///
    /// Returns immediately with either a resolved address (numeric IP or
    /// cache hit) or a pending DnsJob that will complete asynchronously.
    /// When `notify_fd` is provided, the DNS thread pool writes to it on
    /// completion so the caller can detect it via POLL_ADD.
    ///
    /// The caller must call `job.release()` on a pending DnsJob when done
    /// with it (after reading the result or on timeout/cancellation).
    pub const AsyncResult = union(enum) {
        resolved: net.Address,
        pending: *DnsJob,
    };

    pub fn resolveAsync(self: *DnsResolver, host: []const u8, port: u16, notify_fd: posix.fd_t) !AsyncResult {
        // Fast path: numeric IP addresses (no syscall, no cache)
        if (net.Address.parseIp4(host, port)) |addr| return .{ .resolved = addr } else |_| {}
        if (net.Address.parseIp6(host, port)) |addr| return .{ .resolved = addr } else |_| {}

        // Check cache (non-blocking mutex)
        const now = Clock.realClock().now();
        {
            self.cache_mutex.lock();
            defer self.cache_mutex.unlock();

            if (self.cache.get(host, now)) |entry| {
                switch (entry) {
                    .positive => |positive| {
                        var addr = positive.address;
                        addr.setPort(port);
                        return .{ .resolved = addr };
                    },
                    .negative => return error.DnsResolutionFailed,
                }
            }
        }

        // Cache miss: submit to thread pool, return pending job
        if (dns.blocksSystemLookup(self.pool.source)) return error.DnsDeviceBindingUnsupported;
        if (host.len > DnsJob.max_host_len) return error.HostNameTooLong;

        const job = try DnsJob.create(self.pool.job_allocator);
        errdefer job.release();

        @memcpy(job.host_buf[0..host.len], host);
        job.host_buf[host.len] = 0;
        job.host_len = @intCast(host.len);
        job.port = port;
        job.notify_fd = notify_fd;

        {
            self.pool.mutex.lock();
            defer self.pool.mutex.unlock();

            if (self.pool.shutdown) return error.DnsResolutionFailed;
            if (self.pool.count >= ThreadPool.max_pending) return error.DnsQueueFull;

            self.pool.enqueueLocked(job);
        }

        return .{ .pending = job };
    }

    /// Cache a resolved address from an async DNS job that completed.
    /// Call this after resolveAsync returns .pending and the job completes.
    /// getaddrinfo doesn't expose the authoritative TTL, so the entry
    /// is cached for the configured cap (default 1 h).
    pub fn cacheResult(self: *DnsResolver, allocator: std.mem.Allocator, host: []const u8, address: net.Address) void {
        const now = Clock.realClock().now();
        self.put(allocator, host, address, now + @as(i64, self.ttl_bounds.cap_s));
    }

    /// Invalidate a specific host entry from the cache.
    /// Useful after a connection failure to force re-resolution.
    pub fn invalidate(self: *DnsResolver, allocator: std.mem.Allocator, host: []const u8) void {
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();

        self.cache.invalidate(allocator, host);
    }

    /// Clear all cached entries.
    pub fn clearAll(self: *DnsResolver, allocator: std.mem.Allocator) void {
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();

        self.cache.clearAll(allocator);
    }

    fn put(self: *DnsResolver, allocator: std.mem.Allocator, host: []const u8, address: net.Address, expires_at: i64) void {
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();

        self.cache.putPositiveUntil(allocator, host, address, expires_at) catch return;
    }
};

// ── Thread pool for DNS resolution ──────────────────────

/// A small fixed-size thread pool for dispatching blocking getaddrinfo calls.
///
/// Workers dequeue jobs and call getaddrinfo. Results are communicated back
/// via a heap-allocated DnsJob with atomic refcounting, which ensures memory
/// safety even when the caller times out before the worker finishes.
const ThreadPool = struct {
    source: ?*const Source,
    /// Jobs outlive a caller that timed out, so they do not use the
    /// caller's allocator. Must be thread-safe.
    job_allocator: std.mem.Allocator = std.heap.page_allocator,
    workers: [pool_size]std.Thread = undefined,
    spawned: usize = 0,
    mutex: sync.Mutex = .{},
    cond: sync.Condition = .{},
    shutdown: bool = false,

    // Bounded ring buffer of pending jobs.
    jobs: [max_pending]*DnsJob = undefined,
    head: usize = 0,
    tail: usize = 0,
    count: usize = 0,

    const pool_size = 4;
    const max_pending = 16;

    fn create(allocator: std.mem.Allocator, source: ?*const Source) !*ThreadPool {
        const self = try allocator.create(ThreadPool);
        self.* = .{ .source = source };

        errdefer {
            self.mutex.lock();
            self.shutdown = true;
            self.cond.broadcast();
            self.mutex.unlock();
            for (self.workers[0..self.spawned]) |w| w.join();
            allocator.destroy(self);
        }

        for (0..pool_size) |i| {
            self.workers[i] = try std.Thread.spawn(.{}, workerMain, .{self});
            self.spawned += 1;
        }

        return self;
    }

    fn destroy(self: *ThreadPool, allocator: std.mem.Allocator) void {
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.shutdown = true;
            self.cond.broadcast();
        }

        for (self.workers[0..self.spawned]) |w| {
            w.join();
        }

        // Drain any remaining jobs (shouldn't happen in normal shutdown,
        // but release them to avoid leaking).
        while (self.count > 0) {
            const job = self.jobs[self.head];
            self.head = (self.head + 1) % max_pending;
            self.count -= 1;
            job.release();
        }

        allocator.destroy(self);
    }

    /// Submit a DNS lookup to the pool and wait for the result.
    /// Returns the resolved address or an error (including DnsTimeout).
    fn resolve(self: *ThreadPool, host: []const u8, port: u16) !net.Address {
        if (host.len > DnsJob.max_host_len) return error.HostNameTooLong;

        const job = try DnsJob.create(self.job_allocator);
        defer job.release();

        @memcpy(job.host_buf[0..host.len], host);
        job.host_buf[host.len] = 0;
        job.host_len = @intCast(host.len);
        job.port = port;

        {
            self.mutex.lock();
            defer self.mutex.unlock();

            if (self.shutdown) return error.DnsResolutionFailed;
            if (self.count >= max_pending) return error.DnsQueueFull;

            self.enqueueLocked(job);
        }

        // Wait for the worker to finish or time out.
        job.done.timedWait(5 * std.time.ns_per_s) catch return error.DnsTimeout;

        if (job.err) |err| return err;
        return job.address orelse error.DnsResolutionFailed;
    }

    /// The queue takes a reference of its own, which the worker releases.
    /// A job that never gets here has only the caller's.
    fn enqueueLocked(self: *ThreadPool, job: *DnsJob) void {
        _ = job.ref_count.fetchAdd(1, .monotonic);
        self.jobs[self.tail] = job;
        self.tail = (self.tail + 1) % max_pending;
        self.count += 1;
        self.cond.signal();
    }

    fn workerMain(self: *ThreadPool) void {
        while (true) {
            var job: *DnsJob = undefined;

            {
                self.mutex.lock();
                defer self.mutex.unlock();

                while (self.count == 0 and !self.shutdown) {
                    self.cond.wait(&self.mutex);
                }

                if (self.shutdown and self.count == 0) {
                    return;
                }

                job = self.jobs[self.head];
                self.head = (self.head + 1) % max_pending;
                self.count -= 1;
            }

            // Perform blocking DNS resolution.
            const host_z: [:0]const u8 = job.host_buf[0..job.host_len :0];
            const list = net.getAddressList(std.heap.page_allocator, host_z, job.port) catch |err| {
                job.err = err;
                signalCompletion(job);
                job.release();
                continue;
            };
            defer list.deinit();

            job.address = dns.choose(self.source, list.addrs);
            if (job.address == null) job.err = error.DnsResolutionFailed;
            signalCompletion(job);
            job.release();
        }
    }
};

/// Set the done event and optionally signal an eventfd to wake an event loop.
fn signalCompletion(job: *DnsJob) void {
    job.done.set();
    if (job.notify_fd >= 0) {
        const val: u64 = 1;
        _ = posix.write(job.notify_fd, std.mem.asBytes(&val)) catch {};
    }
}

/// Heap-allocated DNS job shared between the submitter and worker thread.
///
/// Uses atomic refcounting to ensure the job is freed safely even when the
/// caller times out before the worker finishes. The caller holds the first
/// reference; the queue adds one for the worker. Whoever decrements the
/// refcount to zero frees the job.
///
/// When `notify_fd` is set (>= 0), the worker writes a u64(1) to it after
/// setting `done`, allowing event loops to detect completion via POLL_ADD
/// without blocking.
pub const DnsJob = struct {
    host_buf: [max_host_len + 1]u8 = undefined,
    host_len: u8 = 0,
    port: u16 = 0,
    address: ?net.Address = null,
    err: ?anyerror = null,
    done: sync.ResetEvent = .{},
    ref_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),
    /// If >= 0, the worker writes u64(1) to this fd after setting done.
    /// Used to wake an event loop's io_uring via eventfd + POLL_ADD.
    notify_fd: posix.fd_t = -1,
    allocator: std.mem.Allocator,

    pub const max_host_len = 253;

    pub fn create(allocator: std.mem.Allocator) !*DnsJob {
        const job = allocator.create(DnsJob) catch return error.OutOfMemory;
        job.* = .{ .allocator = allocator };
        return job;
    }

    pub fn release(self: *DnsJob) void {
        if (self.ref_count.fetchSub(1, .acq_rel) == 1) {
            self.allocator.destroy(self);
        }
    }

    /// Check if the job is complete without blocking.
    pub fn isDone(self: *const DnsJob) bool {
        return self.done.isSet();
    }
};

// ── Standalone resolve function (no caching) ─────────────

/// Resolve a hostname without caching. Numeric IPs are parsed inline;
/// hostnames spawn a single background thread with a 5-second timeout.
///
/// Use this for one-off callers that don't need caching (e.g., UDP
/// tracker connections that happen infrequently). For repeated lookups,
/// prefer DnsResolver.resolve().
pub fn resolveOnce(allocator: std.mem.Allocator, host: []const u8, port: u16) !net.Address {
    if (net.Address.parseIp4(host, port)) |addr| return addr else |_| {}
    if (net.Address.parseIp6(host, port)) |addr| return addr else |_| {}
    return resolveBlocking(allocator, host, port);
}

/// Single-thread resolve for one-shot callers. Spawns one thread, joins
/// on completion or timeout. Not used by the pool-backed DnsResolver.
fn resolveBlocking(allocator: std.mem.Allocator, host: []const u8, port: u16) !net.Address {
    const Result = struct {
        address: ?net.Address = null,
        err: ?anyerror = null,
        done: sync.ResetEvent = .{},
    };

    var result = Result{};

    const host_z = try allocator.dupeSentinel(u8, host, 0);
    defer allocator.free(host_z);

    const thread = try std.Thread.spawn(.{}, struct {
        fn run(h: [:0]const u8, p: u16, r: *Result) void {
            const list = net.getAddressList(std.heap.page_allocator, h, p) catch |err| {
                r.err = err;
                r.done.set();
                return;
            };
            defer list.deinit();

            if (list.addrs.len > 0) {
                r.address = list.addrs[0];
            } else {
                r.err = error.DnsResolutionFailed;
            }
            r.done.set();
        }
    }.run, .{ host_z, port, &result });
    defer thread.join();

    result.done.timedWait(5 * std.time.ns_per_s) catch return error.DnsTimeout;

    if (result.err) |err| return err;
    return result.address orelse error.DnsResolutionFailed;
}

// ── Tests ────────────────────────────────────────────────

test "threadpool refuses new system lookups after a live Linux device binding" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    var source = try Source.init(null, null);
    var resolver = try DnsResolver.init(a, .{ .source = &source });
    defer resolver.deinit(a);
    source.device = "vpn0";
    try std.testing.expectError(error.DnsDeviceBindingUnsupported, resolver.resolve(a, "localhost", 80));
    const result = resolver.resolveAsync("localhost", 80, -1);
    if (result) |answer| {
        if (answer == .pending) answer.pending.release();
    } else |_| {}
    try std.testing.expectError(error.DnsDeviceBindingUnsupported, result);
    try std.testing.expect((try resolver.resolveAsync("127.0.0.1", 80, -1)) == .resolved);
}

test "a lookup that the pool refuses frees its job" {
    // No workers: nothing takes the entries that `count` claims.
    var pool: ThreadPool = .{ .source = null, .job_allocator = std.testing.allocator };
    var resolver: DnsResolver = .{ .cache = dns_cache.Cache.init(DnsResolver.max_entries), .pool = &pool };
    defer resolver.cache.deinit(std.testing.allocator);

    pool.count = ThreadPool.max_pending;
    try std.testing.expectError(error.DnsQueueFull, resolver.resolveAsync("full.test", 80, -1));
    try std.testing.expectError(error.DnsQueueFull, resolver.resolve(std.testing.allocator, "full.test", 80));

    pool.count = 0;
    pool.shutdown = true;
    try std.testing.expectError(error.DnsResolutionFailed, resolver.resolveAsync("stopped.test", 80, -1));
    try std.testing.expectError(error.DnsResolutionFailed, resolver.resolve(std.testing.allocator, "stopped.test", 80));
}

test "threadpool resolves numeric addresses without caching" {
    try @import("dns_resolver_tests.zig").numeric(@This());
}

test "threadpool cache returns the latest address with the requested port" {
    try @import("dns_resolver_tests.zig").cache(DnsResolver);
}

test "threadpool resolve localhost via real DNS" {
    // This test requires a working DNS resolver on the system.
    // "localhost" should always resolve.
    var resolver = try DnsResolver.init(std.testing.allocator, .{});
    defer resolver.deinit(std.testing.allocator);

    const addr = resolver.resolve(std.testing.allocator, "localhost", 80) catch |err| {
        // Skip if DNS is not available in the test environment
        if (err == error.DnsTimeout) return;
        return err;
    };

    const port = addr.getPort();
    try std.testing.expectEqual(@as(u16, 80), port);

    // Should now be cached
    try std.testing.expectEqual(@as(u32, 1), resolver.cache.count());

    // Second resolve should hit cache (no thread spawned)
    const addr2 = try resolver.resolve(std.testing.allocator, "localhost", 9999);
    try std.testing.expectEqual(@as(u16, 9999), addr2.getPort());
    // Still just one entry
    try std.testing.expectEqual(@as(u32, 1), resolver.cache.count());
}

test "threadpool cacheResult uses configured TTL cap (1 hour default)" {
    // The threadpool backend can't see authoritative DNS TTLs because
    // getaddrinfo doesn't expose them, so cached entries should expire
    // after the configured cap (default 1 h, up from the previous fixed
    // 5 min). This is the central behavior change in commit 2.
    var resolver = try DnsResolver.init(std.testing.allocator, .{});
    defer resolver.deinit(std.testing.allocator);

    const before = Clock.realClock().now();
    const addr = net.Address.initIp4(.{ 1, 2, 3, 4 }, 80);
    resolver.cacheResult(std.testing.allocator, "ttl-cap.test", addr);
    const after = Clock.realClock().now();

    const entry = resolver.cache.get("ttl-cap.test", before).?;
    // Entry expires roughly `cap_s` after now (allow ±1 s for the
    // timestamp call between before/after).
    switch (entry) {
        .positive => |positive| {
            try std.testing.expect(positive.expires_at >= before + 3600);
            try std.testing.expect(positive.expires_at <= after + 3600);
        },
        .negative => return error.UnexpectedNegativeCacheEntry,
    }
}

test "threadpool ttl_bounds.cap_s is configurable" {
    var resolver = try DnsResolver.init(std.testing.allocator, .{});
    defer resolver.deinit(std.testing.allocator);
    // Tighten the cap to 60 seconds for this test.
    resolver.ttl_bounds = .{ .floor_s = 30, .cap_s = 60 };

    const before = Clock.realClock().now();
    const addr = net.Address.initIp4(.{ 1, 2, 3, 4 }, 80);
    resolver.cacheResult(std.testing.allocator, "tight-cap.test", addr);

    const entry = resolver.cache.get("tight-cap.test", before).?;
    switch (entry) {
        .positive => |positive| {
            try std.testing.expect(positive.expires_at >= before + 60);
            try std.testing.expect(positive.expires_at <= before + 62);
        },
        .negative => return error.UnexpectedNegativeCacheEntry,
    }
}
