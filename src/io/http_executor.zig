const proxy_tls = @import("proxy_tls.zig");
const proxy_mod = @import("proxy.zig");
const std = @import("std");
const Clock = @import("../runtime/clock.zig").Clock;
const posix = @import("posix_compat");
const net = @import("net_compat");
const sync = @import("sync_compat");
const linux = std.os.linux;
const ring_mod = @import("ring.zig");
const dns_mod = @import("dns.zig");
const ThreadpoolDnsJob = @import("../io/dns_threadpool.zig").DnsJob;
const http = @import("http_parse.zig");
const http_text = @import("../net/http_text.zig");
const Parser = @import("http_parser.zig");
const url_mod = @import("../net/url.zig");
const Url = url_mod.Url;
const TlsStream = @import("tls.zig").TlsStream;
const build_options = @import("build_options");
const version = @import("../version.zig");

const address_mod = @import("../net/address.zig");
const bound_socket = @import("bound_socket.zig");
const io_interface = @import("io_interface.zig");
const backend = @import("backend.zig");
const RequestQueueOf = @import("request_queue.zig").RequestQueueOf;
const RealIO = backend.RealIO;

const log = @import("logging").scoped(.http_executor);

/// Generic async multiplexed HTTP(S) client over io_uring.
///
/// Runs on the main event loop's shared ring. Multiple HTTP(S) requests
/// are multiplexed concurrently via request state machines. Nothing blocks
/// the ring thread. DNS uses the selected resolver and HTTPS uses BoringSSL
/// non-blocking BIO pairs. HTTP network I/O goes through io_uring SQEs.
///
/// Ownership: a slot, its completion and its buffers belong to the backend
/// while `op_in_flight` is set. A request that ends early (timeout, error,
/// `cancel`, `destroy`) moves the slot to `.closing` at once;
/// closing the socket ends the operation, and only its callback frees the
/// slot. The caller's `target_buf` is never handed to the backend. It is
/// filled by copying from `recv_tmp`, which stops when the request ends, so
/// `on_complete` may free it.
///
/// Features beyond a plain GET:
/// - Custom extra headers (e.g. Range for web seed downloads)
/// - Response headers returned in the result
/// - Optional target buffer for zero-copy body writes
/// - Redirects are followed, see `Job.max_redirects`
///
/// Daemon callers continue to write `HttpExecutor` (the
/// `HttpExecutorOf(RealIO)` alias declared below). Sim tests instantiate
/// `HttpExecutorOf(SimIO)` directly so the same state machine drives
/// against `EventLoopOf(SimIO)`.
pub fn HttpExecutorOf(comptime IO: type) type {
    return struct {
        const Self = @This();
        const use_async_dns = build_options.dns_backend != .threadpool;
        const DnsResolver = dns_mod.ExecutorResolverOf(IO);
        const DnsJob = if (use_async_dns) DnsResolver.ResolveJob else ThreadpoolDnsJob;

        allocator: std.mem.Allocator,
        running: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
        /// Set once `destroy` has asked for every completion to come back;
        /// the last one frees the executor.
        destroying: bool = false,

        io: *IO,
        dns_event_fd: posix.fd_t,
        /// Completion for the persistent `io.poll(POLL_IN)` against
        /// `dns_event_fd`. Re-armed indefinitely so DNS completions on
        /// background threads are observable on the event-loop thread.
        dns_poll_completion: io_interface.Completion = .{},
        dns_poll_in_flight: bool = false,

        // Thread-safe job queue (producer: any thread, consumer: ring thread).
        queue_mutex: sync.Mutex = .{},
        pending_jobs: std.ArrayList(Job),
        last_handle: u64 = 0,

        // Request slots (ring-thread only, no synchronization needed).
        slots: []RequestSlot,

        /// Jobs that wait for their turn (ring-thread only).
        queue: Queue,
        clock: Clock = .real,
        max_response_size: usize,

        source: ?*bound_socket.Source = null,
        proxy: ?proxy_mod.Proxy = null,
        /// Extra CA bundle file for HTTPS. Borrowed for the executor's life.
        ca_file: ?[]const u8 = null,
        dns_resolver: DnsResolver,
        pool: ConnectionPool = .{},

        // Periodic timeout tracking.
        timeout_ts: linux.kernel_timespec = .{ .sec = 2, .nsec = 0 },

        const Queue = RequestQueueOf(Job);
        const cqe_batch_size = 32;
        const request_timeout_s: i64 = 30;
        const connect_deadline_ns: u64 = 10 * std.time.ns_per_s;
        /// A body that nobody wants is read up to here, so that the connection
        /// can be used again. A longer one costs more than a new connection.
        const max_skipped_bytes = 64 * 1024;

        /// Names one request of this executor. A handle is never used again,
        /// so it stays harmless after its request has ended.
        pub const Handle = enum(u64) { _ };

        pub const CompletionFn = *const fn (context: *anyopaque, result: RequestResult) void;

        pub const max_host_len = Url.max_host_len;
        pub const max_url_len = 2048;
        pub const max_method_len = 16;
        pub const max_content_type_len = 128;
        pub const max_cookie_len = 512;
        pub const max_header_len = 256;
        pub const max_extra_headers = 4;

        pub const RequestResult = struct {
            /// The request that this answers, as `submit` returned it.
            handle: Handle = undefined,
            status: u16 = 0,
            body: ?[]const u8 = null,
            headers: ?[]const u8 = null,
            /// When the job had a target_buf, this is how many body bytes were
            /// written into that buffer (starting at target_offset).
            target_bytes_written: u32 = 0,
            err: ?anyerror = null,
            /// Where redirects have led, if there were any.
            moved_to: ?Moved = null,
        };

        pub const Moved = struct {
            url: []const u8,
            /// Whoever asks there again has to set `Job.no_local` to this.
            no_local: bool,
        };

        pub const Job = struct {
            context: *anyopaque,
            on_complete: CompletionFn,
            /// Set by `submit`.
            handle: Handle = undefined,
            /// See `RequestQueueOf`.
            order: u64 = 0,
            url: [max_url_len]u8 = undefined,
            url_len: u16 = 0,
            /// Instead of `url`. See `initKeepingUrl`.
            kept_url: ?[]const u8 = null,
            /// `submit` takes the host from the URL. Callers do not set it.
            host: [max_host_len]u8 = undefined,
            host_len: u8 = 0,
            /// Like `host`.
            port: u16 = 0,
            method: [max_method_len]u8 = @as([max_method_len]u8, @splat(0)),
            method_len: u8 = 0,
            body: []const u8 = "",
            content_type: [max_content_type_len]u8 = @as([max_content_type_len]u8, @splat(0)),
            content_type_len: u8 = 0,
            cookie: [max_cookie_len]u8 = @as([max_cookie_len]u8, @splat(0)),
            cookie_len: u16 = 0,

            /// Extra HTTP headers to include in the request.
            /// Each entry is a pre-formatted header line WITHOUT trailing \r\n.
            /// Unused entries must be zero-length. They follow a redirect to
            /// any server, so secrets belong into `cookie`.
            extra_headers: [max_extra_headers]ExtraHeader = @as([max_extra_headers]ExtraHeader, @splat(.{})),

            /// When set, response body bytes are written directly into this
            /// buffer instead of being accumulated in recv_buf. Critical for
            /// web seed piece downloads (avoids extra copy).
            /// Only for an answer that is a success and that `accepts` wants.
            /// One that is longer than the room is an error.
            target_buf: ?[]u8 = null,
            target_offset: u32 = 0,
            /// Asked before the body is stored. When it is false, the request
            /// ends with status and headers but without a body.
            accepts: ?*const fn (context: *anyopaque, status: u16, headers: []const u8) bool = null,

            /// How many redirects to follow, with a new timeout each. An answer
            /// that would be one more is `error.TooManyRedirects`. With 0, the
            /// redirect itself is the answer. From https to http is allowed, as
            /// in libtorrent and curl. `cookie` stays on its server.
            max_redirects: u8 = 5,
            redirects: u8 = 0,
            /// Never connect to this machine or the network around it. Set once
            /// a public server has sent a redirect: it must not be able to use
            /// services that only we can reach.
            no_local: bool = false,
            /// Instead of all other URLs, after a redirect. The executor owns it.
            redirect_url: ?[]u8 = null,

            pub fn init(context: *anyopaque, on_complete: CompletionFn, url: Url) error{UrlTooLong}!Job {
                if (url.text.len > max_url_len) return error.UrlTooLong;
                var job = Job{
                    .context = context,
                    .on_complete = on_complete,
                    .url_len = @intCast(url.text.len),
                };
                @memcpy(job.url[0..url.text.len], url.text);
                return job;
            }

            /// For a URL of any length. Like `body`, it belongs to the caller,
            /// who keeps it until the request is over.
            pub fn initKeepingUrl(context: *anyopaque, on_complete: CompletionFn, url: Url) Job {
                return .{ .context = context, .on_complete = on_complete, .kept_url = url.text };
            }

            pub fn urlSlice(self: *const Job) []const u8 {
                return self.redirect_url orelse self.kept_url orelse self.url[0..self.url_len];
            }

            pub fn hostSlice(self: *const Job) []const u8 {
                return self.host[0..self.host_len];
            }

            pub fn methodSlice(self: *const Job) []const u8 {
                return if (self.method_len == 0) "GET" else self.method[0..self.method_len];
            }

            pub fn contentTypeSlice(self: *const Job) ?[]const u8 {
                return if (self.content_type_len == 0) null else self.content_type[0..self.content_type_len];
            }

            pub fn cookieSlice(self: *const Job) ?[]const u8 {
                return if (self.cookie_len == 0) null else self.cookie[0..self.cookie_len];
            }

            pub fn setMethodOn(self: *Job, value: []const u8) error{TooLong}!void {
                if (value.len > max_method_len) return error.TooLong;
                @memcpy(self.method[0..value.len], value);
                self.method_len = @intCast(value.len);
            }

            pub fn setContentType(self: *Job, value: []const u8) error{TooLong}!void {
                if (value.len > max_content_type_len) return error.TooLong;
                @memcpy(self.content_type[0..value.len], value);
                self.content_type_len = @intCast(value.len);
            }

            pub fn setCookie(self: *Job, value: []const u8) error{TooLong}!void {
                if (value.len > max_cookie_len) return error.TooLong;
                @memcpy(self.cookie[0..value.len], value);
                self.cookie_len = @intCast(value.len);
            }
        };

        pub const ExtraHeader = struct {
            data: [max_header_len]u8 = undefined,
            len: u16 = 0,

            pub fn slice(self: *const ExtraHeader) []const u8 {
                return self.data[0..self.len];
            }

            pub fn set(value: []const u8) error{TooLong}!ExtraHeader {
                if (value.len > max_header_len) return error.TooLong;
                var h = ExtraHeader{ .len = @intCast(value.len) };
                @memcpy(h.data[0..value.len], value);
                return h;
            }
        };

        pub const Config = struct {
            max_concurrent: u16 = 8,
            max_per_host: u16 = 3,
            /// Largest reply, headers included, that is held in memory. Trackers
            /// and web seeds are strangers, so it is small by default.
            max_response_size: usize = 8 * 1024 * 1024,
            /// Where all sockets are bound, also those for DNS as far as the
            /// backend can. Borrowed.
            source: ?*bound_socket.Source = null,
            proxy: ?proxy_mod.Proxy = null,
            /// Nameserver override for c-ares tests and simulations.
            /// Production callers leave this null to read `/etc/resolv.conf`.
            dns_servers: ?[]const net.Address = null,
            /// Extra CA bundle file for HTTPS, loaded in addition to the
            /// default roots. Borrowed until `destroy`.
            ca_file: ?[]const u8 = null,
        };

        const RequestSlot = struct {
            state: State = .free,
            fd: posix.fd_t = -1,
            job: Job = undefined,
            server: ?*Queue.Server = null,
            /// `server.answers` when the request started.
            answers_before: u32 = 0,
            parsed: http.ParsedUrl = undefined,
            address: net.Address = net.Address.initIp4(.{ 0, 0, 0, 0 }, 0),
            dns_job: ?*DnsJob = null,
            tls_stream: ?TlsStream = null,
            send_buf: std.ArrayList(u8) = std.ArrayList(u8).empty,
            send_offset: usize = 0,
            recv_buf: std.ArrayList(u8) = std.ArrayList(u8).empty,
            recv_tmp: [8192]u8 = undefined,
            tls_send_buf: [16384]u8 = undefined,
            tls_send_len: usize = 0,
            tls_send_offset: usize = 0,
            tls_handshake_bytes_sent: usize = 0,
            tls_handshake_bytes_received: usize = 0,
            deadline: i64 = 0,
            /// The connection came from the pool, so the server may have closed
            /// it already. See `retryOnFreshConnection`.
            pooled: bool = false,
            /// The server may have some of the request.
            request_sent: bool = false,
            /// Tracks how many body bytes have been written into target_buf.
            target_written: u32 = 0,
            parser: Parser = .{},
            /// Bytes arrived after the end of the response.
            surplus: bool = false,
            /// The answer is a redirect to follow.
            redirects: bool = false,
            /// Body bytes that were thrown away, if nobody wants the body.
            skipped: ?u64 = null,
            /// Caller-owned completion used for socket / connect / send / recv.
            /// Only one io op is in flight per slot at a time, so a single
            /// completion is sufficient.
            completion: io_interface.Completion = .{},
            opening: bound_socket.Opening = .{},
            proxy_tls: ?*proxy_tls.Tunnel = null,
            proxy_handshake: proxy_mod.Handshake = .{},
            /// The backend holds `completion` and the buffer of its operation.
            op_in_flight: bool = false,

            /// The server cannot be reached, or has not answered a few requests
            /// now. Nothing is wrong with the request itself.
            fn showsServerDown(self: *const RequestSlot, err: anyerror) bool {
                if (err == error.NetworkInterfaceChanged) return false;
                const server = self.server orelse return false;
                if (server.answers != self.answers_before) return false;
                return switch (self.state) {
                    .dns_resolving, .connecting => switch (err) {
                        error.InvalidUrl, error.SocketCreateFailed, error.SubmitFailed, error.OutOfMemory => false,
                        error.RedirectToLocalNetwork => false,
                        else => true,
                    },
                    // It has accepted the connection.
                    else => err == error.RequestTimedOut and server.notAnswered(),
                };
            }

            const State = enum {
                free,
                /// The request is over. The slot waits for `completion`.
                closing,
                dns_resolving,
                connecting,
                tls_handshaking,
                sending,
                receiving,
            };

            fn reset(self: *RequestSlot, allocator: std.mem.Allocator) void {
                std.debug.assert(!self.op_in_flight and self.dns_job == null and self.fd < 0);
                if (self.tls_stream) |*tls| {
                    tls.deinit();
                    self.tls_stream = null;
                }
                if (self.proxy_tls) |tunnel| {
                    tunnel.release();
                    self.proxy_tls = null;
                }
                self.send_buf.deinit(allocator);
                self.send_buf = std.ArrayList(u8).empty;
                self.send_offset = 0;
                self.recv_buf.deinit(allocator);
                self.recv_buf = std.ArrayList(u8).empty;
                self.tls_send_len = 0;
                self.tls_send_offset = 0;
                self.tls_handshake_bytes_sent = 0;
                self.tls_handshake_bytes_received = 0;
                self.state = .free;
                self.server = null;
                self.pooled = false;
                self.target_written = 0;
                self.parser = .{};
                self.surplus = false;
                self.redirects = false;
                self.skipped = null;
                self.request_sent = false;
                if (self.job.redirect_url) |url| allocator.free(url);
                self.job.redirect_url = null;
            }
        };

        const ConnectionPool = struct {
            const max_pooled = 16;
            const max_age_s: i64 = 60;

            entries: [max_pooled]Entry = @as([max_pooled]Entry, @splat(.{})),

            const Entry = struct {
                host: [253]u8 = undefined,
                host_len: u8 = 0,
                port: u16 = 0,
                is_https: bool = false,
                address: net.Address = undefined,
                fd: posix.fd_t = -1,
                tls_stream: ?TlsStream = null,
                stored_at: i64 = 0,
            };

            const PooledConnection = struct {
                fd: posix.fd_t,
                address: net.Address,
                tls_stream: ?TlsStream = null,
            };

            fn dropEntry(io: anytype, e: *Entry) void {
                if (e.fd >= 0) {
                    io.closeSocket(e.fd);
                    e.fd = -1;
                }
                if (e.tls_stream) |*tls| {
                    tls.deinit();
                    e.tls_stream = null;
                }
                e.host_len = 0;
            }

            fn get(self: *ConnectionPool, io: anytype, host_str: []const u8, port: u16, is_https: bool, now: i64) ?PooledConnection {
                for (&self.entries) |*e| {
                    if (e.fd < 0) continue;
                    if (now - e.stored_at > max_age_s) {
                        dropEntry(io, e);
                        continue;
                    }
                    if (e.port == port and e.is_https == is_https and e.host_len == host_str.len and
                        std.mem.eql(u8, e.host[0..e.host_len], host_str))
                    {
                        const fd = e.fd;
                        const tls_stream = e.tls_stream;
                        e.fd = -1;
                        e.tls_stream = null;
                        e.host_len = 0;
                        return .{ .fd = fd, .address = e.address, .tls_stream = tls_stream };
                    }
                }
                return null;
            }

            fn put(self: *ConnectionPool, io: anytype, host_str: []const u8, port: u16, is_https: bool, address: net.Address, fd: posix.fd_t, tls_stream: ?TlsStream, now: i64) void {
                // Find empty slot or evict oldest
                var oldest_idx: usize = 0;
                var oldest_time: i64 = std.math.maxInt(i64);
                for (&self.entries, 0..) |e, i| {
                    if (e.fd < 0) {
                        self.storeAt(i, host_str, port, is_https, address, fd, tls_stream, now);
                        return;
                    }
                    if (e.stored_at < oldest_time) {
                        oldest_time = e.stored_at;
                        oldest_idx = i;
                    }
                }
                dropEntry(io, &self.entries[oldest_idx]);
                self.storeAt(oldest_idx, host_str, port, is_https, address, fd, tls_stream, now);
            }

            fn storeAt(self: *ConnectionPool, idx: usize, host_str: []const u8, port: u16, is_https: bool, address: net.Address, fd: posix.fd_t, tls_stream: ?TlsStream, now: i64) void {
                var e = &self.entries[idx];
                e.fd = fd;
                e.address = address;
                e.port = port;
                e.is_https = is_https;
                e.tls_stream = tls_stream;
                e.stored_at = now;
                e.host_len = @intCast(host_str.len);
                @memcpy(e.host[0..host_str.len], host_str);
            }

            fn closeAll(self: *ConnectionPool, io: anytype) void {
                for (&self.entries) |*e| {
                    dropEntry(io, e);
                }
            }
        };

        // ── Public API ───────────────────────────────────────────

        pub fn create(allocator: std.mem.Allocator, io: *IO, config: Config) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);

            const dns_event_fd = if (use_async_dns)
                -1
            else
                try posix.eventfd(0, linux.EFD.NONBLOCK | linux.EFD.CLOEXEC);
            errdefer if (dns_event_fd >= 0) posix.close(dns_event_fd);

            self.* = .{
                .allocator = allocator,
                .io = io,
                .dns_event_fd = dns_event_fd,
                .pending_jobs = std.ArrayList(Job).empty,
                .queue = .{ .limit = config.max_per_host },
                .max_response_size = config.max_response_size,
                .source = config.source,
                .proxy = config.proxy,
                .ca_file = config.ca_file,
                .dns_resolver = try dns_mod.initExecutorResolver(IO, allocator, io, config),
                .slots = undefined,
            };
            errdefer self.dns_resolver.deinit(allocator);

            self.slots = try allocator.alloc(RequestSlot, config.max_concurrent);
            errdefer allocator.free(self.slots);
            for (self.slots) |*slot| slot.* = .{};

            // Threadpool DNS signals its results through eventfd.
            if (!use_async_dns) try self.submitDnsPoll();

            return self;
        }

        /// Stop the executor and give up ownership. Unfinished requests are
        /// dropped without calling `on_complete`. The backend must be ticked
        /// until the operations that were still in flight have completed;
        /// the last one frees the memory.
        pub fn destroy(self: *Self) void {
            self.finish(false);
        }

        /// Stop both tracker executors before waiting on their shared IO.
        /// Their callbacks can run while the other executor drains.
        pub fn stopRequests(self: *Self) void {
            if (!self.running.swap(false, .acq_rel)) return;
            for (self.slots) |*slot| {
                if (slot.state == .free) continue;
                slot.state = .closing;
                self.closeSlot(slot);
            }
            self.pool.closeAll(self.io);
        }

        /// On daemon shutdown the loop may never tick again. Even when DNS
        /// has drained, a canceled socket operation can still own a slot.
        pub fn destroyAndDrain(self: *Self) void {
            self.finish(true);
        }

        fn finish(self: *Self, comptime wait: bool) void {
            self.stopRequests();
            const drain = if (wait and dns_mod.uses_cares) self.dns_resolver.holdForDrain() else {};
            // Threadpool DNS joins its workers before we close the eventfd.
            self.dns_resolver.deinit(self.allocator);
            if (self.dns_event_fd >= 0) self.io.closeSocket(self.dns_event_fd);
            if (wait) {
                if (dns_mod.uses_cares) drain.wait();
                while (self.hasPending()) self.io.tick(1) catch break;
            }
            // Until now callbacks could release slots, but never the executor.
            self.destroying = true;
            self.freeIfUnused();
        }

        fn hasPending(self: *const Self) bool {
            if (self.dns_poll_in_flight) return true;
            for (self.slots) |*slot| if (slot.state != .free) return true;
            return false;
        }

        /// After this call `self` may be gone.
        fn freeIfUnused(self: *Self) void {
            if (!self.destroying or self.hasPending()) return;
            self.allocator.free(self.slots);
            self.pending_jobs.deinit(self.allocator);
            var waiting = self.queue.waiting.valueIterator();
            while (waiting.next()) |entry| self.freeRedirect(&entry.*.job);
            self.queue.deinit(self.allocator);
            self.allocator.destroy(self);
        }

        /// Submit an HTTP(S) request. Thread-safe.
        /// The callback is invoked on the ring thread when the response is
        /// ready, never inside this call. On an error the callback is never
        /// invoked. The handle is for `cancel`.
        pub fn submit(self: *Self, request: Job) !Handle {
            var job = request;
            setServer(&job, try http.parseUrl(job.urlSlice()));

            self.queue_mutex.lock();
            defer self.queue_mutex.unlock();
            if (!self.running.load(.acquire)) return error.ExecutorStopped;
            job.handle = @fromBackingInt(@intCast(self.last_handle + 1));
            try self.pending_jobs.append(self.allocator, job);
            self.last_handle += 1;
            // No wake_fd needed -- the main event loop ticks regularly and
            // calls tick() which drains the job queue.
            return job.handle;
        }

        fn setServer(job: *Job, url: http.ParsedUrl) void {
            @memcpy(job.host[0..url.host.len], url.host);
            job.host_len = @intCast(url.host.len);
            job.port = url.port;
        }

        fn freeRedirect(self: *Self, job: *const Job) void {
            if (job.redirect_url) |url| self.allocator.free(url);
        }

        /// The source for new connections has changed. On the event-loop
        /// thread, close every socket made with the old source. Jobs still in
        /// the queue have no socket and will start with the new source.
        pub fn sourceChanged(self: *Self) void {
            self.pool.closeAll(self.io);
            if (comptime dns_mod.uses_cares) {
                self.dns_resolver.sourceChanged();
            } else {
                self.dns_resolver.clearAll(self.allocator);
            }
            for (0..self.slots.len) |i| {
                self.completeSlot(@intCast(i), .{ .err = error.NetworkInterfaceChanged });
            }
        }

        /// End a request without a report. When this returns, `on_complete`
        /// will never run and `target_buf` will never be written, so the owner
        /// may free both. Nothing waits: a request whose operation is still in
        /// flight keeps its slot until the operation has ended, which closing
        /// the socket brings about. A handle whose request is over is ignored.
        /// Only the event-loop thread may call this, also from `on_complete`.
        pub fn cancel(self: *Self, handle: Handle) void {
            {
                self.queue_mutex.lock();
                defer self.queue_mutex.unlock();
                if (removeJob(&self.pending_jobs, handle)) return;
            }
            if (self.queue.cancel(self.allocator, handle)) |job| return self.freeRedirect(&job);
            for (self.slots) |*slot| {
                if (slot.state == .free or slot.state == .closing or slot.job.handle != handle) continue;
                slot.state = .closing;
                self.closeSlot(slot);
                return;
            }
        }

        /// The owner goes away, but the server must not be left in doubt: a
        /// request that has started goes on, and nobody hears how it ends. One
        /// that still waits is cancelled. Returns whether it had started.
        /// Only the event-loop thread may call this.
        pub fn letGo(self: *Self, handle: Handle) bool {
            for (self.slots) |*slot| {
                if (slot.state == .free or slot.state == .closing or slot.job.handle != handle) continue;
                std.debug.assert(slot.job.target_buf == null); // it belongs to the owner
                slot.job.on_complete = ignoreResult;
                return true;
            }
            self.cancel(handle);
            return false;
        }

        fn ignoreResult(_: *anyopaque, _: RequestResult) void {}

        fn removeJob(jobs: *std.ArrayList(Job), handle: Handle) bool {
            for (jobs.items, 0..) |*job, i| {
                if (job.handle != handle) continue;
                _ = jobs.orderedRemove(i);
                return true;
            }
            return false;
        }

        // ── Tick (called from event loop) ────────────────────────

        /// Process pending jobs, check timeouts, and start deferred requests.
        /// Called from the main event loop's tick(). DNS and HTTP progress
        /// share the event loop's IO backend.
        pub fn tick(self: *Self) void {
            if (comptime dns_mod.uses_cares) self.dns_resolver.tick();
            self.drainJobQueue();
            self.startJobs();
            self.checkTimeouts();
        }

        fn submitDnsPoll(self: *Self) !void {
            if (comptime use_async_dns) return;
            self.dns_poll_in_flight = true;
            errdefer self.dns_poll_in_flight = false;
            try self.io.poll(
                .{ .fd = self.dns_event_fd, .events = linux.POLL.IN },
                &self.dns_poll_completion,
                self,
                dnsPollComplete,
            );
        }

        /// Callback bound to `dns_poll_completion`. Drains the eventfd
        /// counter, processes any newly-resolved DNS jobs, and re-arms.
        fn dnsPollComplete(
            userdata: ?*anyopaque,
            _: *io_interface.Completion,
            _: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *Self = @ptrCast(@alignCast(userdata.?));
            if (!self.running.load(.acquire)) {
                self.dns_poll_in_flight = false;
                self.freeIfUnused();
                return .disarm;
            }
            var buf: [8]u8 = undefined;
            _ = posix.read(self.dns_event_fd, &buf) catch {};
            self.processDnsCompletions();
            return .rearm;
        }

        /// Every slot callback starts here. False means that the request ended
        /// while the operation was in flight: the slot has been given back,
        /// and neither it nor the executor may be touched again.
        fn opFinished(self: *Self, slot: *RequestSlot) bool {
            std.debug.assert(slot.op_in_flight);
            slot.op_in_flight = false;
            if (slot.state != .closing) return true;
            self.releaseSlot(slot);
            return false;
        }

        // ── Job queue draining ───────────────────────────────────

        /// Move the jobs of other threads to the queue of this one. Those that
        /// there is no memory for stay until the next tick.
        fn drainJobQueue(self: *Self) void {
            self.queue_mutex.lock();
            defer self.queue_mutex.unlock();
            const jobs = self.pending_jobs.items;
            const moved = for (jobs, 0..) |*job, i| {
                self.queue.add(self.allocator, job.hostSlice(), job.port, job) catch break i;
            } else jobs.len;
            self.pending_jobs.replaceRangeAssumeCapacity(0, moved, &.{});
        }

        fn startJobs(self: *Self) void {
            while (self.claimSlot()) |slot_idx| {
                self.startJob(slot_idx, self.queue.take(self.allocator) orelse return);
            }
        }

        fn startJob(self: *Self, slot_idx: u16, turn: Queue.Turn) void {
            const slot = &self.slots[slot_idx];

            // Occupy the slot first, so that `completeSlot` works from here on.
            slot.job = turn.job;
            slot.server = turn.server;
            slot.answers_before = turn.server.answers;
            slot.state = .dns_resolving;
            slot.deadline = self.clock.now() + request_timeout_s;
            const host = slot.job.hostSlice();

            slot.parsed = http.parseUrl(slot.job.urlSlice()) catch {
                self.completeSlot(slot_idx, .{ .err = error.InvalidUrl });
                return;
            };

            // Check connection pool first.
            const now = self.clock.now();
            if (self.pool.get(self.io, host, slot.parsed.port, slot.parsed.is_https, now)) |pooled| {
                slot.fd = pooled.fd;
                slot.pooled = true;
                slot.address = pooled.address;
                slot.tls_stream = pooled.tls_stream;
                if (self.refusesLocal(slot, slot_idx)) return;
                if (slot.parsed.is_https) {
                    if (slot.tls_stream == null) {
                        self.closeFd(slot.fd);
                        slot.fd = -1;
                        slot.pooled = false;
                        self.resolveAndConnect(slot, slot_idx);
                        return;
                    }
                    self.buildAndSendTlsRequest(slot, slot_idx);
                    return;
                } else {
                    self.buildAndSendRequest(slot, slot_idx);
                    return;
                }
            }

            self.resolveAndConnect(slot, slot_idx);
        }

        fn resolveAndConnect(self: *Self, slot: *RequestSlot, slot_idx: u16) void {
            const host = slot.job.hostSlice();
            slot.state = .dns_resolving;
            if (self.proxy) |proxy| {
                slot.address = proxy.endpoint;
                self.startConnect(slot, slot_idx);
                return;
            }
            if (comptime use_async_dns) return self.startAsyncDnsResolve(slot, slot_idx, host);

            const result = self.dns_resolver.resolveAsync(host, slot.parsed.port, self.dns_event_fd) catch {
                self.completeSlot(slot_idx, .{ .err = error.DnsResolutionFailed });
                return;
            };
            switch (result) {
                .resolved => |addr| {
                    slot.address = addr;
                    self.startConnect(slot, slot_idx);
                },
                .pending => |dns_job| slot.dns_job = dns_job,
            }
        }

        /// Ends a request whose connection failed, or sends it again.
        fn connectionFailed(self: *Self, slot: *RequestSlot, slot_idx: u16, err: anyerror) void {
            if (self.retryOnFreshConnection(slot, slot_idx)) return;
            self.completeSlot(slot_idx, .{ .err = err });
        }

        /// A server may close an idle connection at any time, and we learn of
        /// it only when we use it. So a request that fails on a pooled
        /// connection before any part of the response is sent once more on a
        /// new one, within the same deadline. The server may have acted on it
        /// although it did not answer. That does no harm for GET, but another
        /// method is repeated only if none of it was sent.
        fn retryOnFreshConnection(self: *Self, slot: *RequestSlot, slot_idx: u16) bool {
            if (!slot.pooled or slot.recv_buf.items.len > 0) return false;
            if (slot.request_sent and !std.mem.eql(u8, slot.job.methodSlice(), "GET")) return false;
            self.closeFd(slot.fd);
            slot.fd = -1;
            slot.pooled = false;
            slot.request_sent = false;
            if (slot.tls_stream) |*tls| {
                tls.deinit();
                slot.tls_stream = null;
            }
            slot.tls_send_len = 0;
            slot.tls_send_offset = 0;
            self.resolveAndConnect(slot, slot_idx);
            return true;
        }

        // ── DNS completion ───────────────────────────────────────

        fn startAsyncDnsResolve(self: *Self, slot: *RequestSlot, slot_idx: u16, host: []const u8) void {
            const result = self.dns_resolver.resolveAsync(
                host,
                slot.parsed.port,
                self,
                asyncDnsComplete,
            ) catch {
                self.completeSlot(slot_idx, .{ .err = error.DnsResolutionFailed });
                return;
            };

            switch (result) {
                .resolved => |addr| {
                    slot.address = addr;
                    self.startConnect(slot, slot_idx);
                },
                .nx_domain => self.completeSlot(slot_idx, .{ .err = error.DnsResolutionFailed }),
                .failed => |err| self.completeSlot(slot_idx, .{ .err = err }),
                .pending => |dns_job| slot.dns_job = dns_job,
            }
        }

        fn asyncDnsComplete(
            userdata: ?*anyopaque,
            dns_job: *DnsJob,
            result: dns_mod.ResolveResult,
        ) void {
            const self: *Self = @ptrCast(@alignCast(userdata.?));
            // A slot that gives up destroys its job, so the job has a slot.
            const slot = for (self.slots) |*slot| {
                if (slot.dns_job == dns_job) break slot;
            } else unreachable;
            const slot_idx = self.slotIndex(slot);
            releaseDnsJob(slot);

            switch (result) {
                .resolved => |addr| {
                    slot.address = addr;
                    self.startConnect(slot, slot_idx);
                },
                .nx_domain => self.completeSlot(slot_idx, .{ .err = error.DnsResolutionFailed }),
                .failed => |err| self.completeSlot(slot_idx, .{ .err = err }),
            }
        }

        fn processDnsCompletions(self: *Self) void {
            if (comptime use_async_dns) return;
            for (self.slots, 0..) |*slot, i| {
                if (slot.state != .dns_resolving) continue;
                const dns_job = slot.dns_job orelse continue;
                if (!dns_job.isDone()) continue;

                // DNS completed -- read result.
                if (dns_job.err) |err| {
                    self.completeSlot(@intCast(i), .{ .err = err });
                    continue;
                }

                if (dns_job.address) |addr| {
                    slot.address = addr;
                    // Cache the result.
                    self.dns_resolver.cacheResult(
                        self.allocator,
                        slot.job.hostSlice(),
                        addr,
                    );
                    releaseDnsJob(slot);
                    self.startConnect(slot, @intCast(i));
                } else {
                    self.completeSlot(@intCast(i), .{ .err = error.DnsResolutionFailed });
                }
            }
        }

        fn releaseDnsJob(slot: *RequestSlot) void {
            const dns_job = slot.dns_job orelse return;
            slot.dns_job = null;
            if (comptime use_async_dns) dns_job.destroy() else dns_job.release();
        }

        // ── Connect ──────────────────────────────────────────────

        fn startConnect(self: *Self, slot: *RequestSlot, slot_idx: u16) void {
            slot.state = .connecting;
            slot.proxy_handshake = .{};
            if (self.refusesLocal(slot, slot_idx)) return;
            // Submit async socket creation -- httpSocketComplete will chain the connect.
            slot.op_in_flight = true;
            bound_socket.open(
                self.io,
                self.source,
                &slot.opening,
                .{ .connect_tcp = slot.address },
                &slot.completion,
                self,
                httpSocketComplete,
            ) catch |err| {
                slot.op_in_flight = false;
                self.completeSlot(slot_idx, .{ .err = noSocket(slot, err) });
                return;
            };
        }

        /// Judged by the address that we connect to, because a public server
        /// controls the names that it uses. Ends the request if it is true.
        fn refusesLocal(self: *Self, slot: *RequestSlot, slot_idx: u16) bool {
            if (!slot.job.no_local) return false;
            const target = if (self.proxy != null)
                net.Address.parseIp(slot.job.hostSlice(), slot.parsed.port) catch {
                    self.completeSlot(slot_idx, .{ .err = error.ProxyRedirectAddressUnverified });
                    return true;
                }
            else
                slot.address;
            if (!address_mod.isLocal(&target)) return false;
            log.warn("refused redirect from public server to local address", .{ .host = slot.job.hostSlice(), .address = target });
            self.completeSlot(slot_idx, .{ .err = error.RedirectToLocalNetwork });
            return true;
        }

        fn noSocket(slot: *const RequestSlot, err: anyerror) anyerror {
            if (!bound_socket.isOurSide(err)) return error.SocketCreateFailed;
            log.warn("host is not contacted", .{ .host = slot.job.hostSlice(), .reason = err });
            return err;
        }

        /// Callback for the async socket creation. Stores the new fd on the
        /// slot and chains the deadline-bounded connect.
        fn httpSocketComplete(
            userdata: ?*anyopaque,
            completion: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *Self = @ptrCast(@alignCast(userdata.?));
            const slot: *RequestSlot = @fieldParentPtr("completion", completion);
            if (slot.state == .closing) {
                // The request ended first. Nobody else knows this socket.
                switch (result) {
                    .socket => |r| if (r) |fd| self.closeFd(fd) else |_| {},
                    else => {},
                }
            }
            if (!self.opFinished(slot)) return .disarm;
            const slot_idx = self.slotIndex(slot);

            const fd = switch (result) {
                .socket => |r| r catch |err| {
                    self.completeSlot(slot_idx, .{ .err = noSocket(slot, err) });
                    return .disarm;
                },
                else => return .disarm,
            };
            slot.fd = fd;

            slot.op_in_flight = true;
            self.io.connect(
                .{ .fd = fd, .addr = slot.address, .deadline_ns = connect_deadline_ns },
                &slot.completion,
                self,
                httpConnectComplete,
            ) catch {
                slot.op_in_flight = false;
                self.completeSlot(slot_idx, .{ .err = error.SubmitFailed });
            };
            return .disarm;
        }

        /// Callback for the deadline-bounded connect. On success, advances
        /// to TLS or plain-text request build.
        fn httpConnectComplete(
            userdata: ?*anyopaque,
            completion: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *Self = @ptrCast(@alignCast(userdata.?));
            const slot: *RequestSlot = @fieldParentPtr("completion", completion);
            if (!self.opFinished(slot)) return .disarm;
            const slot_idx = self.slotIndex(slot);

            if (self.proxy) |proxy| {
                if (proxy.mode == .https and slot.proxy_tls == null) {
                    proxy_tls.start_tunnel(self.allocator, self.io, &slot.proxy_tls, slot.fd, proxy, &slot.completion, self, httpConnectComplete, result) catch |err| {
                        self.completeSlot(slot_idx, .{ .err = err });
                        return .disarm;
                    };
                    slot.op_in_flight = true;
                    return .disarm;
                }
                const destination = proxy_mod.Destination.from_host(slot.job.hostSlice(), slot.parsed.port) catch |err| {
                    self.completeSlot(slot_idx, .{ .err = err });
                    return .disarm;
                };
                const outcome = slot.proxy_handshake.advance(
                    proxy_tls.transport(self.io, slot.proxy_tls),
                    proxy,
                    slot.fd,
                    .connect,
                    destination,
                    &slot.completion,
                    self,
                    httpConnectComplete,
                    result,
                ) catch |err| {
                    self.completeSlot(slot_idx, .{ .err = err });
                    return .disarm;
                };
                if (outcome == .pending) {
                    slot.op_in_flight = true;
                    return .disarm;
                }
            } else switch (result) {
                .connect => |r| r catch |err| {
                    // The resolved IP appears wrong/dead. Drop the cache entry
                    // so the next attempt re-resolves through DNS instead of
                    // burning the full TTL window on the same broken IP. See
                    // dns.shouldInvalidateOnConnectError for the variant
                    // classification.
                    if (dns_mod.shouldInvalidateOnConnectError(err)) {
                        self.dns_resolver.invalidate(self.allocator, slot.job.hostSlice());
                    }
                    self.completeSlot(slot_idx, .{ .err = err });
                    return .disarm;
                },
                else => return .disarm,
            }

            if (slot.parsed.is_https) {
                self.startTlsHandshake(slot, slot_idx);
            } else {
                self.buildAndSendRequest(slot, slot_idx);
            }
            return .disarm;
        }

        // ── TLS handshake (async via BIO pairs) ──────────────────

        fn startTlsHandshake(self: *Self, slot: *RequestSlot, slot_idx: u16) void {
            if (build_options.tls_backend == .none) {
                self.completeSlot(slot_idx, .{ .err = error.HttpsNotSupported });
                return;
            }

            const host = slot.job.hostSlice();
            const stream = if (self.proxy) |proxy|
                if (proxy.trust) |trust| trust.verified_stream(host) else error.ProxyTlsTrustUnavailable
            else if (self.ca_file) |ca_file|
                TlsStream.initWithCaFile(self.allocator, host, ca_file)
            else
                TlsStream.init(self.allocator, host);
            slot.tls_stream = stream catch |err| {
                self.completeSlot(slot_idx, .{ .err = switch (err) {
                    error.CertificateLoadFailed => error.CertificateLoadFailed,
                    else => error.TlsInitFailed,
                } });
                return;
            };
            slot.state = .tls_handshaking;
            self.advanceTlsHandshake(slot, slot_idx);
        }

        fn advanceTlsHandshake(self: *Self, slot: *RequestSlot, slot_idx: u16) void {
            var tls = &(slot.tls_stream orelse return);

            const result = tls.doHandshake() catch |err| {
                self.completeSlot(slot_idx, .{ .err = err });
                return;
            };

            switch (result) {
                .complete => {
                    self.buildAndSendTlsRequest(slot, slot_idx);
                },
                .want_write => {
                    self.flushTlsPendingSend(slot, slot_idx);
                },
                .want_read => {
                    self.flushTlsPendingSend(slot, slot_idx);
                },
            }
        }

        fn buildAndSendTlsRequest(self: *Self, slot: *RequestSlot, slot_idx: u16) void {
            var tls = &(slot.tls_stream orelse {
                self.completeSlot(slot_idx, .{ .err = error.TlsWriteFailed });
                return;
            });
            self.buildRequest(slot) catch |err| {
                self.completeSlot(slot_idx, .{ .err = err });
                return;
            };
            // Encrypt the request.
            _ = tls.writePlaintext(slot.send_buf.items) catch {
                self.connectionFailed(slot, slot_idx, error.TlsWriteFailed);
                return;
            };
            slot.state = .sending;
            // Extract ciphertext to send.
            self.flushTlsPendingSend(slot, slot_idx);
        }

        fn flushTlsPendingSend(self: *Self, slot: *RequestSlot, slot_idx: u16) void {
            if (slot.tls_send_offset < slot.tls_send_len) {
                self.submitTlsSend(slot, slot_idx);
                return;
            }

            var tls = &(slot.tls_stream orelse return);
            const n = tls.pendingSend(&slot.tls_send_buf) catch {
                self.completeSlot(slot_idx, .{ .err = error.TlsReadFailed });
                return;
            };
            if (n == 0) {
                // Nothing to send -- need more data from peer.
                self.submitRecv(slot, slot_idx);
                return;
            }
            slot.tls_send_len = n;
            slot.tls_send_offset = 0;
            self.submitTlsSend(slot, slot_idx);
        }

        fn submitTlsSend(self: *Self, slot: *RequestSlot, slot_idx: u16) void {
            slot.op_in_flight = true;
            proxy_tls.transport(self.io, slot.proxy_tls).send(
                .{ .fd = slot.fd, .buf = slot.tls_send_buf[slot.tls_send_offset..slot.tls_send_len] },
                &slot.completion,
                self,
                httpSendComplete,
            ) catch {
                slot.op_in_flight = false;
                self.completeSlot(slot_idx, .{ .err = error.SubmitFailed });
            };
        }

        fn buildRequest(self: *Self, slot: *RequestSlot) !void {
            const parsed = slot.parsed;
            slot.send_buf.clearRetainingCapacity();

            var header_storage: [max_extra_headers]http.Header = undefined;
            var header_count: usize = 0;
            for (&slot.job.extra_headers) |*hdr| {
                if (hdr.len == 0) continue;
                const line = hdr.slice();
                const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                header_storage[header_count] = .{
                    .name = std.mem.trim(u8, line[0..colon], " "),
                    .value = std.mem.trim(u8, line[colon + 1 ..], " "),
                };
                header_count += 1;
                if (header_count == header_storage.len) {
                    break;
                }
            }

            var host_buf: [url_mod.max_host_header_len]u8 = undefined;
            var host = std.Io.Writer.fixed(&host_buf);
            try parsed.url.hostHeader(&host);

            try http.appendRequest(self.allocator, &slot.send_buf, .{
                .method = slot.job.methodSlice(),
                .host = host.buffered(),
                .path = parsed.path,
                .body = slot.job.body,
                .content_type = slot.job.contentTypeSlice(),
                .cookie = slot.job.cookieSlice(),
                .extra_headers = header_storage[0..header_count],
                .connection = "keep-alive",
                .user_agent = version.user_agent,
            });
        }

        fn buildAndSendRequest(self: *Self, slot: *RequestSlot, slot_idx: u16) void {
            self.buildRequest(slot) catch |err| {
                self.completeSlot(slot_idx, .{ .err = err });
                return;
            };
            if (slot.send_buf.items.len == 0) {
                self.completeSlot(slot_idx, .{ .err = error.InvalidUrl });
                return;
            }
            slot.send_offset = 0;
            slot.state = .sending;
            self.submitSend(slot, slot_idx);
        }

        fn submitSend(self: *Self, slot: *RequestSlot, slot_idx: u16) void {
            const remaining = slot.send_buf.items[slot.send_offset..];
            slot.op_in_flight = true;
            proxy_tls.transport(self.io, slot.proxy_tls).send(
                .{ .fd = slot.fd, .buf = remaining },
                &slot.completion,
                self,
                httpSendComplete,
            ) catch {
                slot.op_in_flight = false;
                self.completeSlot(slot_idx, .{ .err = error.SubmitFailed });
            };
        }

        fn httpSendComplete(
            userdata: ?*anyopaque,
            completion: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *Self = @ptrCast(@alignCast(userdata.?));
            const slot: *RequestSlot = @fieldParentPtr("completion", completion);
            if (!self.opFinished(slot)) return .disarm;
            const slot_idx = self.slotIndex(slot);
            const n = switch (result) {
                .send => |r| r catch |err| {
                    self.connectionFailed(slot, slot_idx, err);
                    return .disarm;
                },
                else => return .disarm,
            };
            if (n == 0) {
                self.connectionFailed(slot, slot_idx, error.ConnectionClosed);
                return .disarm;
            }
            if (slot.state == .sending) slot.request_sent = true;

            if (slot.parsed.is_https and slot.state == .tls_handshaking) {
                slot.tls_handshake_bytes_sent += n;
            }

            if (slot.parsed.is_https and slot.tls_stream != null and slot.tls_send_len > 0) {
                slot.tls_send_offset += @min(n, slot.tls_send_len - slot.tls_send_offset);
                if (slot.tls_send_offset < slot.tls_send_len) {
                    self.submitTlsSend(slot, slot_idx);
                    return .disarm;
                }
                slot.tls_send_len = 0;
                slot.tls_send_offset = 0;
            }

            if (slot.state == .tls_handshaking) {
                var tls = &(slot.tls_stream orelse return .disarm);
                const pending = tls.pendingSend(&slot.tls_send_buf) catch {
                    self.completeSlot(slot_idx, .{ .err = error.TlsReadFailed });
                    return .disarm;
                };
                if (pending > 0) {
                    slot.tls_send_len = pending;
                    slot.tls_send_offset = 0;
                    self.submitTlsSend(slot, slot_idx);
                    return .disarm;
                }
                self.advanceTlsHandshake(slot, slot_idx);
                return .disarm;
            }

            if (slot.parsed.is_https and slot.tls_stream != null) {
                var tls = &(slot.tls_stream orelse return .disarm);
                const pending = tls.pendingSend(&slot.tls_send_buf) catch {
                    self.completeSlot(slot_idx, .{ .err = error.TlsReadFailed });
                    return .disarm;
                };
                if (pending > 0) {
                    slot.tls_send_len = pending;
                    slot.tls_send_offset = 0;
                    self.submitTlsSend(slot, slot_idx);
                    return .disarm;
                }
                slot.state = .receiving;
                self.submitRecv(slot, slot_idx);
                return .disarm;
            }

            slot.send_offset += n;
            if (slot.send_offset < slot.send_buf.items.len) {
                self.submitSend(slot, slot_idx);
                return .disarm;
            }
            slot.state = .receiving;
            self.submitRecv(slot, slot_idx);
            return .disarm;
        }

        // ── HTTP response receiving ──────────────────────────────

        fn submitRecv(self: *Self, slot: *RequestSlot, slot_idx: u16) void {
            slot.op_in_flight = true;
            proxy_tls.transport(self.io, slot.proxy_tls).recv(
                .{ .fd = slot.fd, .buf = &slot.recv_tmp },
                &slot.completion,
                self,
                httpRecvComplete,
            ) catch {
                slot.op_in_flight = false;
                self.completeSlot(slot_idx, .{ .err = error.SubmitFailed });
            };
        }

        fn httpRecvComplete(
            userdata: ?*anyopaque,
            completion: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *Self = @ptrCast(@alignCast(userdata.?));
            const slot: *RequestSlot = @fieldParentPtr("completion", completion);
            if (!self.opFinished(slot)) return .disarm;
            const slot_idx = self.slotIndex(slot);
            const n = switch (result) {
                .recv => |r| r catch |err| {
                    self.connectionFailed(slot, slot_idx, err);
                    return .disarm;
                },
                else => return .disarm,
            };
            handleRecvBytes(self, slot, slot_idx, n);
            return .disarm;
        }

        fn handleRecvBytes(self: *Self, slot: *RequestSlot, slot_idx: u16, n_in: usize) void {
            const n: usize = n_in;
            if (n > 0) if (slot.server) |server| {
                server.answered();
            };

            // During TLS handshake, feed received ciphertext to BoringSSL.
            if (slot.state == .tls_handshaking) {
                if (n == 0) {
                    self.completeSlot(slot_idx, .{ .err = error.TlsHandshakeFailed });
                    return;
                }
                slot.tls_handshake_bytes_received += n;
                var tls = &(slot.tls_stream orelse return);
                tls.feedRecv(slot.recv_tmp[0..n]) catch {
                    self.completeSlot(slot_idx, .{ .err = error.TlsHandshakeFailed });
                    return;
                };
                self.advanceTlsHandshake(slot, slot_idx);
                return;
            }

            // HTTPS receiving: decrypt.
            if (slot.parsed.is_https and slot.tls_stream != null) {
                if (n == 0) {
                    self.connectionClosed(slot, slot_idx);
                    return;
                }
                var tls = &(slot.tls_stream orelse return);
                tls.feedRecv(slot.recv_tmp[0..n]) catch {
                    self.connectionFailed(slot, slot_idx, error.TlsReadFailed);
                    return;
                };
                // Read all available plaintext.
                var plaintext_buf: [8192]u8 = undefined;
                while (true) {
                    const pn = tls.readPlaintext(&plaintext_buf) catch {
                        self.connectionFailed(slot, slot_idx, error.TlsReadFailed);
                        return;
                    };
                    if (pn == 0) break;
                    self.appendRecvData(slot, plaintext_buf[0..pn]) catch |err| {
                        self.completeSlot(slot_idx, .{ .err = err });
                        return;
                    };
                }
                if (isOver(slot)) {
                    self.finishResponse(slot, slot_idx);
                } else {
                    self.submitRecv(slot, slot_idx);
                }
                return;
            }

            // Plain HTTP receiving.
            if (n == 0) {
                self.connectionClosed(slot, slot_idx);
                return;
            }

            self.appendRecvData(slot, slot.recv_tmp[0..n]) catch |err| {
                self.completeSlot(slot_idx, .{ .err = err });
                return;
            };

            if (isOver(slot)) {
                self.finishResponse(slot, slot_idx);
            } else {
                self.submitRecv(slot, slot_idx);
            }
        }

        /// Take received bytes: the head goes into `recv_buf`, the decoded body
        /// into `target_buf` or behind the head.
        fn appendRecvData(self: *Self, slot: *RequestSlot, data: []const u8) !void {
            if (slot.parser.done) {
                slot.surplus = true;
                return;
            }
            var rest = data;
            while (slot.parser.head_len == 0) {
                const n = try slot.parser.readHead(.response, rest);
                try self.appendRecvBuf(slot, rest[0..n]);
                rest = rest[n..];
                if (slot.parser.head_len == 0) return;

                const headers = slot.recv_buf.items;
                try http_text.validateTransferEncoding(headers);
                const status = slot.parser.status();
                if (status / 100 == 1) {
                    // Informational responses have no body. Wait for the final one.
                    slot.parser = .{};
                    slot.recv_buf.clearRetainingCapacity();
                    if (rest.len == 0) return;
                    continue;
                }
                if (std.mem.eql(u8, slot.job.methodSlice(), "HEAD")) slot.parser.skipHeadResponseBody();
                slot.redirects = slot.job.max_redirects > 0 and isRedirect(status) and http_text.findHeader(headers, "location") != null;
                if (slot.redirects or !wantsBody(&slot.job, status, headers)) slot.skipped = 0;
            }

            var sink = BodySink{ .executor = self, .slot = slot };
            const used = try slot.parser.readBody(rest, &sink, BodySink.write);
            if (used < rest.len) slot.surplus = true;
        }

        const BodySink = struct {
            executor: *Self,
            slot: *RequestSlot,

            fn write(context: *anyopaque, data: []const u8) !void {
                const sink: *BodySink = @ptrCast(@alignCast(context));
                const slot = sink.slot;
                if (slot.skipped) |*skipped| {
                    skipped.* += data.len;
                } else if (slot.job.target_buf != null) {
                    try writeToTargetBuf(slot, data);
                } else {
                    try sink.executor.appendRecvBuf(slot, data);
                }
            }
        };

        fn isRedirect(status: u16) bool {
            return switch (status) {
                301, 302, 303, 307, 308 => true,
                else => false,
            };
        }

        fn wantsBody(job: *const Job, status: u16, headers: []const u8) bool {
            if (job.target_buf != null and status >= 300) return false;
            const accepts = job.accepts orelse return true;
            return accepts(job.context, status, headers);
        }

        fn appendRecvBuf(self: *Self, slot: *RequestSlot, data: []const u8) !void {
            if (slot.recv_buf.items.len > self.max_response_size or
                data.len > self.max_response_size - slot.recv_buf.items.len)
            {
                return error.ResponseTooLarge;
            }
            try slot.recv_buf.appendSlice(self.allocator, data);
        }

        /// Write body bytes into the job's target buffer.
        fn writeToTargetBuf(slot: *RequestSlot, data: []const u8) error{ResponseTooLarge}!void {
            const target = slot.job.target_buf orelse return;
            const offset = slot.job.target_offset + slot.target_written;
            const available = if (offset < target.len) target.len - offset else 0;
            const copy_len = @min(data.len, available);
            if (copy_len > 0) {
                @memcpy(target[offset..][0..copy_len], data[0..copy_len]);
                slot.target_written += @intCast(copy_len);
            }
            if (copy_len < data.len) return error.ResponseTooLarge;
        }

        /// There is no reason to read on.
        fn isOver(slot: *const RequestSlot) bool {
            if (slot.parser.done) return true;
            const skipped = slot.skipped orelse return false;
            const left = slot.parser.remainingLength() orelse 0;
            return skipped +| left > max_skipped_bytes;
        }

        fn connectionClosed(self: *Self, slot: *RequestSlot, slot_idx: u16) void {
            if (slot.parser.head_len == 0) return self.connectionFailed(slot, slot_idx, error.ConnectionClosed);
            slot.parser.finish() catch |err| return self.completeSlot(slot_idx, .{ .err = err });
            self.finishResponse(slot, slot_idx);
        }

        fn finishResponse(self: *Self, slot: *RequestSlot, slot_idx: u16) void {
            const data = slot.recv_buf.items;
            const body_start = slot.parser.head_len;
            const result = RequestResult{
                .status = slot.parser.status(),
                .target_bytes_written = slot.target_written,
                .headers = data[0..body_start],
                .body = if (slot.job.target_buf == null and body_start < data.len) data[body_start..] else null,
            };

            const reusable = slot.parser.done and !slot.surplus and slot.parser.keepAlive();

            // Return connection (and, for HTTPS, the established TLS stream)
            // to the pool before completing the slot.
            if (reusable and slot.fd >= 0 and slot.proxy_tls == null) {
                const tls_stream = if (slot.parsed.is_https) blk: {
                    const tls = slot.tls_stream orelse break :blk null;
                    slot.tls_stream = null;
                    break :blk tls;
                } else null;
                self.pool.put(
                    self.io,
                    slot.job.hostSlice(),
                    slot.parsed.port,
                    slot.parsed.is_https,
                    slot.address,
                    slot.fd,
                    tls_stream,
                    self.clock.now(),
                );
                slot.fd = -1; // Prevent close in closeSlot.
            }

            if (slot.redirects) {
                self.followRedirect(slot) catch |err| self.completeSlot(slot_idx, .{ .err = err });
                return;
            }
            self.completeSlot(slot_idx, result);
        }

        /// Give the request to the server that it was sent to, where it waits
        /// for its turn, and free the slot.
        fn followRedirect(self: *Self, slot: *RequestSlot) !void {
            var job = slot.job;
            const headers = slot.recv_buf.items;
            const location = http_text.findHeader(headers, "location").?;
            if (job.redirects == job.max_redirects) return error.TooManyRedirects;
            job.redirects += 1;

            const url = slot.parsed.url.resolve(self.allocator, location) catch |err| switch (err) {
                error.InvalidUrl => return error.InvalidRedirect,
                error.OutOfMemory => return err,
            };
            errdefer self.allocator.free(url);
            const to = http.parseUrl(url) catch return error.InvalidRedirect;
            job.redirect_url = url;
            const from = &slot.parsed;
            const same_server = to.port == from.port and to.is_https == from.is_https and std.ascii.eqlIgnoreCase(to.host, from.host);
            const origin = if (self.proxy == null)
                slot.address
            else
                net.Address.parseIp(slot.job.hostSlice(), slot.parsed.port) catch null;
            if (origin == null or !address_mod.isLocal(&origin.?)) job.no_local = true;
            if (!same_server) job.cookie_len = 0;
            // The body goes along with 307 and 308 only. That is what those are for.
            const status = slot.parser.status();
            if (status == 303 or (status < 303 and std.mem.eql(u8, job.methodSlice(), "POST"))) {
                job.method_len = 0;
                job.content_type_len = 0;
                job.body = "";
            }
            setServer(&job, to);
            log.debug("HTTP redirect", .{ .host = from.url.host, .redirect_host = to.url.host });
            try self.queue.add(self.allocator, job.hostSlice(), job.port, &job);
            slot.state = .closing;
            self.closeSlot(slot);
        }

        // ── Timeout checking ─────────────────────────────────────

        fn checkTimeouts(self: *Self) void {
            const now = self.clock.now();
            for (self.slots, 0..) |*slot, i| {
                if (slot.state == .free or slot.state == .closing) continue;
                if (now >= slot.deadline) {
                    log.warn("request timed out", .{
                        .state = @tagName(slot.state),
                        .host = slot.job.hostSlice(),
                        .address = slot.address,
                        .tls_sent = slot.tls_handshake_bytes_sent,
                        .tls_received = slot.tls_handshake_bytes_received,
                    });
                    self.completeSlot(@intCast(i), .{ .err = error.RequestTimedOut });
                }
            }
        }

        // ── Slot management ──────────────────────────────────────

        fn claimSlot(self: *Self) ?u16 {
            for (self.slots, 0..) |*slot, i| {
                if (slot.state == .free) return @intCast(i);
            }
            return null;
        }

        fn slotIndex(self: *Self, slot: *RequestSlot) u16 {
            const base = @intFromPtr(self.slots.ptr);
            const ptr = @intFromPtr(slot);
            return @intCast((ptr - base) / @sizeOf(RequestSlot));
        }

        /// Report the result and end the request. The slot can still be in use
        /// by the backend afterwards; see `closeSlot`.
        fn completeSlot(self: *Self, slot_idx: u16, result: RequestResult) void {
            const slot = &self.slots[slot_idx];
            if (slot.state == .free or slot.state == .closing) return;

            const server_is_down = if (result.err) |err| slot.showsServerDown(err) else false;
            // From here on no callback touches the job or its target buffer.
            slot.state = .closing;
            // `result` may point into `recv_buf`, so report before closing.
            var report = result;
            report.handle = slot.job.handle;
            report.target_bytes_written = slot.target_written;
            if (slot.job.redirect_url) |url| report.moved_to = .{ .url = url, .no_local = slot.job.no_local };
            slot.job.on_complete(slot.job.context, report);
            // Before closing: the slot keeps `server`.
            if (server_is_down) while (self.queue.takeFrom(self.allocator, slot.server.?)) |job| {
                job.on_complete(job.context, .{ .handle = job.handle, .err = result.err });
                self.freeRedirect(&job);
            };
            self.closeSlot(slot);
        }

        fn closeSlot(self: *Self, slot: *RequestSlot) void {
            std.debug.assert(slot.state == .closing);
            releaseDnsJob(slot);
            if (slot.fd >= 0) {
                const fd = slot.fd;
                slot.fd = -1;
                // Ends the operation in flight. Its callback may run in here.
                self.closeFd(fd);
            }
            self.releaseSlot(slot);
        }

        /// Free a closing slot, unless the backend still holds it.
        fn releaseSlot(self: *Self, slot: *RequestSlot) void {
            if (slot.state != .closing or slot.op_in_flight) return;
            if (slot.server) |server| self.queue.finished(self.allocator, server, slot.job.order);
            slot.reset(self.allocator);
            self.freeIfUnused();
        }

        fn closeFd(self: *Self, fd: posix.fd_t) void {
            self.io.closeSocket(fd);
        }

        // ── Tests ────────────────────────────────────────────────

        test "connect failure invalidates cached DNS entry" {
            const allocator = std.testing.allocator;
            const host = "varuna-dns-fixes-regression.test";

            var slots = try allocator.alloc(RequestSlot, 1);
            defer allocator.free(slots);
            slots[0] = .{};

            // No socket is opened. Drive the failed connect completion directly.
            var io: IO = undefined;
            var self = Self{
                .allocator = allocator,
                .io = &io,
                .dns_event_fd = -1,
                .pending_jobs = std.ArrayList(Job).empty,
                .slots = slots,
                .queue = .{ .limit = 1 },
                .max_response_size = 1024,
                .dns_resolver = try dns_mod.initExecutorResolver(IO, allocator, &io, Config{ .dns_servers = &.{net.Address.initIp4(.{ 127, 0, 0, 1 }, 53)} }),
            };
            defer {
                self.dns_resolver.deinit(allocator);
                self.pending_jobs.deinit(allocator);
            }

            const cached_addr = net.Address.initIp4(.{ 127, 0, 0, 1 }, 80);
            const cache = dns_mod.executorCacheForTest(&self.dns_resolver);
            try cache.putPositiveUntil(allocator, host, cached_addr, std.math.maxInt(i64));
            try std.testing.expectEqual(@as(u32, 1), cache.count());

            const CallbackState = struct {
                called: bool = false,
                err: ?anyerror = null,

                fn complete(ctx: *anyopaque, result: RequestResult) void {
                    const state: *@This() = @ptrCast(@alignCast(ctx));
                    state.called = true;
                    state.err = result.err;
                }
            };

            var callback_state = CallbackState{};

            slots[0].state = .connecting;
            slots[0].op_in_flight = true;
            slots[0].job = .{
                .context = &callback_state,
                .on_complete = CallbackState.complete,
                .host_len = @intCast(host.len),
            };
            @memcpy(slots[0].job.host[0..host.len], host);

            const action = httpConnectComplete(
                &self,
                &slots[0].completion,
                .{ .connect = error.ConnectionRefused },
            );

            try std.testing.expectEqual(io_interface.CallbackAction.disarm, action);
            try std.testing.expect(callback_state.called);
            try std.testing.expectEqual(error.ConnectionRefused, callback_state.err.?);
            try std.testing.expectEqual(@as(u32, 0), cache.count());
        }

        test "target_buf receives correct body data for multi-piece range" {
            // Simulate an HTTP 206 response being received in chunks and
            // verify that the body bytes end up at the correct position in
            // target_buf (the multi-piece web seed download path).
            const Sha1 = @import("../crypto/root.zig").Sha1;
            const allocator = std.testing.allocator;

            // Simulate a 4-piece file (256KB pieces = 1MB total)
            const piece_length: u32 = 262144;
            const piece_count: u32 = 4;
            const total_bytes: u32 = piece_length * piece_count;

            // Create known file content (deterministic pattern)
            const file_data = try allocator.alloc(u8, total_bytes);
            defer allocator.free(file_data);
            for (file_data, 0..) |*b, i| {
                b.* = @truncate(i *% 251 +% 71);
            }

            // Compute expected SHA-1 for each piece
            var expected_hashes: [piece_count][20]u8 = undefined;
            for (0..piece_count) |i| {
                const start = i * piece_length;
                const end = start + piece_length;
                Sha1.hash(file_data[start..end], &expected_hashes[i], .{});
            }

            // Allocate the target buffer (like run_buf in the web seed handler)
            const target_buf = try allocator.alloc(u8, total_bytes);
            defer allocator.free(target_buf);
            @memset(target_buf, 0);

            // Build a fake HTTP 206 response
            const headers = "HTTP/1.1 206 Partial Content\r\n" ++
                "Content-Type: application/octet-stream\r\n" ++
                "Content-Length: 1048576\r\n" ++
                "Content-Range: bytes 0-1048575/1048576\r\n" ++
                "\r\n";

            var he: Self = undefined;
            he.allocator = allocator;
            he.max_response_size = (Config{}).max_response_size;

            // Create a request slot with target_buf configured
            var slot = RequestSlot{};
            slot.job = Job{
                .context = undefined,
                .on_complete = undefined,
                .target_buf = target_buf,
                .target_offset = 0,
            };

            // Simulate receiving data in chunks, like io_uring recv would deliver.
            // First chunk: all headers + first part of body.
            const first_chunk_size = 8192;
            var full_response = try allocator.alloc(u8, headers.len + total_bytes);
            defer allocator.free(full_response);
            @memcpy(full_response[0..headers.len], headers);
            @memcpy(full_response[headers.len..], file_data);

            // Feed the response in 8KB chunks (simulating recv_tmp[0..n])
            var offset: usize = 0;
            while (offset < full_response.len) {
                const chunk_end = @min(offset + first_chunk_size, full_response.len);
                const chunk = full_response[offset..chunk_end];
                try he.appendRecvData(&slot, chunk);
                offset = chunk_end;
            }

            try std.testing.expect(slot.parser.done);

            // Verify all body bytes were written
            try std.testing.expectEqual(total_bytes, slot.target_written);

            // Split the buffer at piece boundaries and verify SHA-1 hashes
            var mismatches: u32 = 0;
            for (0..piece_count) |i| {
                const start = i * piece_length;
                const end = start + piece_length;
                const piece_data = target_buf[start..end];

                var actual_hash: [20]u8 = undefined;
                Sha1.hash(piece_data, &actual_hash, .{});

                if (!std.mem.eql(u8, &actual_hash, &expected_hashes[i])) {
                    mismatches += 1;
                }
            }

            // This is the key assertion: all pieces should hash correctly.
            // The bug causes ALL pieces to fail hash verification.
            try std.testing.expectEqual(@as(u32, 0), mismatches);

            // Clean up recv_buf
            slot.recv_buf.deinit(allocator);
        }

        test "target_buf with non-zero offset writes at correct position" {
            // Tests the multi-file scenario where buf_offset > 0 for subsequent ranges.
            const allocator = std.testing.allocator;

            const target_buf = try allocator.alloc(u8, 4096);
            defer allocator.free(target_buf);
            @memset(target_buf, 0);

            // Second range writes to offset 1024 within the target buffer.
            const headers = "HTTP/1.1 206 Partial Content\r\n" ++
                "Content-Length: 1024\r\n" ++
                "\r\n";

            var body: [1024]u8 = undefined;
            for (&body, 0..) |*b, i| {
                b.* = @truncate(i ^ 0xAB);
            }

            var he: Self = undefined;
            he.allocator = allocator;
            he.max_response_size = (Config{}).max_response_size;

            var slot = RequestSlot{};
            slot.job = Job{
                .context = undefined,
                .on_complete = undefined,
                .target_buf = target_buf,
                .target_offset = 1024,
            };

            // Feed response in one chunk
            var full_response = try allocator.alloc(u8, headers.len + body.len);
            defer allocator.free(full_response);
            @memcpy(full_response[0..headers.len], headers);
            @memcpy(full_response[headers.len..], &body);

            try he.appendRecvData(&slot, full_response);

            try std.testing.expect(slot.parser.done);
            try std.testing.expectEqual(@as(u32, 1024), slot.target_written);

            // Verify data was written at the correct offset
            // Bytes 0-1023 should be untouched (still 0)
            for (target_buf[0..1024]) |b| {
                try std.testing.expectEqual(@as(u8, 0), b);
            }
            // Bytes 1024-2047 should have the body data
            try std.testing.expect(std.mem.eql(u8, target_buf[1024..2048], &body));
            // Bytes 2048-4095 should be untouched
            for (target_buf[2048..4096]) |b| {
                try std.testing.expectEqual(@as(u8, 0), b);
            }

            slot.recv_buf.deinit(allocator);
        }

        pub fn testCompleteSlotClosesSimSocketThroughContract() !void {
            const allocator = std.testing.allocator;
            var io = try IO.init(allocator, .{ .socket_capacity = 4 });
            defer io.deinit();

            const fds = try io.createSocketpair();
            const host = "example.test";

            var slots = try allocator.alloc(RequestSlot, 1);
            defer allocator.free(slots);
            slots[0] = .{};
            slots[0].state = .receiving;
            slots[0].fd = fds[0];
            slots[0].job = Job{
                .context = undefined,
                .on_complete = struct {
                    fn cb(_: *anyopaque, _: RequestResult) void {}
                }.cb,
            };
            @memcpy(slots[0].job.host[0..host.len], host);
            slots[0].job.host_len = @intCast(host.len);

            var self = Self{
                .allocator = allocator,
                .io = &io,
                .dns_event_fd = -1,
                .pending_jobs = std.ArrayList(Job).empty,
                .slots = slots,
                .queue = .{ .limit = 1 },
                .max_response_size = 1024,
                .dns_resolver = try dns_mod.initExecutorResolver(IO, allocator, &io, Config{}),
            };
            defer {
                self.dns_resolver.deinit(allocator);
            }

            self.completeSlot(0, .{ .err = error.ConnectionClosed });
            try std.testing.expectError(error.SocketClosed, io.pushSocketRecvBytes(fds[0], "x"));
        }
    };
}

/// Daemon-side alias: the `RealIO` instantiation of the HTTP executor.
/// Sim tests instantiate `HttpExecutorOf(SimIO)` directly; production code
/// references this alias unchanged.
pub const HttpExecutor = HttpExecutorOf(RealIO);

test "completeSlot closes SimIO socket through IO contract" {
    try HttpExecutorOf(@import("sim_io.zig").SimIO).testCompleteSlotClosesSimSocketThroughContract();
}
