const proxy_mod = @import("../io/proxy.zig");
const Association = @import("../io/proxy_association.zig").Association;
const std = @import("std");
const Clock = @import("../runtime/clock.zig").Clock;
const posix = @import("posix_compat");
const net = @import("net_compat");
const sync = @import("sync_compat");
const linux = std.os.linux;
const udp = @import("udp.zig");
const dns_mod = @import("../io/dns.zig");
const ThreadpoolDnsJob = @import("../io/dns_threadpool.zig").DnsJob;
const Random = @import("../runtime/random.zig").Random;
const build_options = @import("build_options");

const bound_socket = @import("../io/bound_socket.zig");
const io_interface = @import("../io/io_interface.zig");
const backend = @import("../io/backend.zig");
const RequestQueueOf = @import("../io/request_queue.zig").RequestQueueOf;
const RealIO = backend.RealIO;

const log = @import("logging").scoped(.udp_tracker_executor);

/// Async io_uring-based UDP tracker executor (BEP 15).
///
/// Multiplexes multiple UDP tracker requests on a single io_uring ring.
/// Requests wait in a `RequestQueue`: see there how a tracker that is down is
/// kept from holding up the others.
/// Each request goes through the BEP 15 state machine:
///   idle -> dns_resolving -> connecting -> announcing/scraping -> done
///
/// Connection IDs are cached per tracker host with a 2-minute TTL.
/// Retransmissions use BEP 15 exponential backoff (15 * 2^n seconds).
///
/// Ownership: the backend may use a slot's completions, messages and buffers
/// while the matching `*_in_flight` flag is set. A request that ends early
/// (timeout, error, `cancel`, `destroy`) moves the slot to `.closing` at once; closing the socket ends its operations, and the last of
/// their callbacks frees the slot.
///
/// Runs on the event loop thread. DNS is offloaded to background threads
/// (via DnsResolver). All network I/O uses IORING_OP_SENDMSG / RECVMSG.
///
/// Daemon callers continue to write `UdpTrackerExecutor` (the
/// `UdpTrackerExecutorOf(RealIO)` alias declared below). Sim tests
/// instantiate `UdpTrackerExecutorOf(SimIO)` directly so the same state
/// machine drives against `EventLoopOf(SimIO)`.
pub fn UdpTrackerExecutorOf(comptime IO: type) type {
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
        /// Daemon-wide CSPRNG. Borrowed (not owned) — typically points
        /// into the shared `EventLoop.random`. Drives transaction-id
        /// generation. Same source for production and sim.
        random: *Random,
        dns_event_fd: posix.fd_t,
        dns_poll_completion: io_interface.Completion = .{},
        dns_poll_in_flight: bool = false,

        // Thread-safe job queue (producer: any thread, consumer: ring thread).
        queue_mutex: sync.Mutex = .{},
        pending_jobs: std.ArrayList(Job),
        last_handle: u64 = 0,
        /// Jobs that wait for their turn (ring-thread only).
        queue: Queue,
        clock: Clock = .real,

        // Request slots (ring-thread only).
        slots: []RequestSlot,
        max_slots: u16,

        // Connection ID cache (BEP 15: valid for ~2 minutes).
        conn_cache: udp.ConnectionCache = .{},

        source: ?*bound_socket.Source = null,
        proxy: ?proxy_mod.Proxy = null,
        dns_resolver: DnsResolver,

        const max_response_size: usize = udp.max_response_size;
        const Queue = RequestQueueOf(Job);

        /// Names one request of this executor. A handle is never used again,
        /// so it stays harmless after its request has ended.
        pub const Handle = enum(u64) { _ };

        pub const CompletionFn = *const fn (context: *anyopaque, result: RequestResult) void;

        pub const RequestResult = struct {
            /// The request that this answers, as `submit` returned it.
            handle: Handle = undefined,
            body: ?[]const u8 = null,
            body_len: usize = 0,
            /// For `resolve`.
            address: ?net.Address = null,
            err: ?anyerror = null,
            /// Borrowed for the duration of the completion callback.
            failure_message: ?[]const u8 = null,
        };

        pub const JobKind = enum {
            announce,
            scrape,
            /// Only find the address. Nothing is sent to the host.
            resolve,
        };

        pub const max_host_len: usize = 253;

        pub const Job = struct {
            context: *anyopaque,
            on_complete: CompletionFn,
            /// Set by `submit`.
            handle: Handle = undefined,
            /// See `RequestQueueOf`.
            order: u64 = 0,
            kind: JobKind = .announce,
            host: [max_host_len]u8 = undefined,
            host_len: u8 = 0,
            port: u16 = 0,

            // Announce fields
            info_hash: [20]u8 = undefined,
            peer_id: [20]u8 = undefined,
            downloaded: u64 = 0,
            left: u64 = 0,
            uploaded: u64 = 0,
            event: udp.UdpEvent = .none,
            key: u32 = 0,
            num_want: i32 = -1,
            listen_port: u16 = 0,

            pub fn hostSlice(self: *const Job) []const u8 {
                return self.host[0..self.host_len];
            }

            pub fn setHost(self: *Job, host: []const u8) !void {
                if (host.len > max_host_len) return error.HostTooLong;
                @memcpy(self.host[0..host.len], host);
                self.host_len = @intCast(host.len);
            }
        };

        pub const Config = struct {
            /// A tracker that is down keeps a slot for two minutes.
            max_slots: u16 = 32,
            max_per_host: u16 = 8,
            /// Where all sockets are bound, also those for DNS as far as the
            /// backend can. Borrowed.
            source: ?*bound_socket.Source = null,
            proxy: ?proxy_mod.Proxy = null,
            /// Nameserver override for c-ares tests and simulations.
            /// Production callers leave this null to read `/etc/resolv.conf`.
            dns_servers: ?[]const net.Address = null,
        };

        const RequestSlot = struct {
            state: State = .free,
            fd: posix.fd_t = -1,
            job: Job = undefined,
            server: ?*Queue.Server = null,
            /// `server.answers` when the request started.
            answers_before: u32 = 0,
            address: net.Address = undefined,
            association: Association = .{},
            proxy_target: ?proxy_mod.Destination = null,
            proxy_send_header: [proxy_mod.max_udp_header]u8 = undefined,
            proxy_send_header_len: usize = 0,
            closing_resources: bool = false,
            dns_job: ?*DnsJob = null,

            // Transaction IDs for connect and announce/scrape phases
            connect_txid: u32 = 0,
            request_txid: u32 = 0,
            connection_id: u64 = 0,

            // Retransmission tracking
            attempt: u32 = 0,
            last_send_time: i64 = 0,
            using_cached_connection_id: bool = false,

            // Send/recv buffers (persistent, owned by slot)
            send_buf: [98]u8 = undefined, // max packet size (announce request)
            send_len: usize = 0,
            recv_buf: [max_response_size + proxy_mod.max_udp_header]u8 = undefined,
            recv_len: usize = 0,

            // msghdr structures for io_uring sendmsg/recvmsg
            send_iov: [2]posix.iovec_const = undefined,
            send_msg: posix.msghdr_const = undefined,

            recv_iov: [1]posix.iovec = undefined,
            recv_msg: posix.msghdr = undefined,
            recv_addr: net.Address = undefined,

            // Deadline for the overall request
            deadline: i64 = 0,

            socket_completion: io_interface.Completion = .{},
            opening: bound_socket.Opening = .{},
            connect_completion: io_interface.Completion = .{},
            send_completion: io_interface.Completion = .{},
            recv_completion: io_interface.Completion = .{},

            socket_in_flight: bool = false,
            connect_in_flight: bool = false,
            send_in_flight: bool = false,
            /// Send again once the packet in flight is gone: the backend may
            /// still read `send_buf`.
            resend: bool = false,
            recv_in_flight: bool = false,

            const State = enum {
                free,
                /// The request is over. The slot waits for its completions.
                closing,
                dns_resolving,
                proxy_associating,
                connecting, // BEP 15 connect handshake
                announcing, // BEP 15 announce
                scraping, // BEP 15 scrape
            };

            /// The tracker cannot be reached, or has not answered a few requests
            /// now. Nothing is wrong with the request, or on this side.
            fn showsServerDown(self: *const RequestSlot, err: anyerror) bool {
                if (err == error.NetworkInterfaceChanged) return false;
                const server = self.server orelse return false;
                if (server.answers != self.answers_before) return false;
                return switch (err) {
                    error.SocketCreateFailed, error.SubmitFailed, error.OutOfMemory, error.ProxyUdpUnsupported, error.ProxyAssociationClosed, error.ProxyAssociationTimedOut => false,
                    else => switch (self.state) {
                        // It gave a connection id to an earlier request.
                        .announcing, .scraping => server.notAnswered(),
                        else => true,
                    },
                };
            }

            fn inFlight(self: *const RequestSlot) bool {
                return self.closing_resources or self.association.busy() or self.socket_in_flight or self.connect_in_flight or
                    self.send_in_flight or self.recv_in_flight;
            }
        };

        // ── Public API ───────────────────────────────────────────

        pub fn create(allocator: std.mem.Allocator, io: *IO, random: *Random, config: Config) !*Self {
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
                .random = random,
                .dns_event_fd = dns_event_fd,
                .pending_jobs = std.ArrayList(Job).empty,
                .queue = .{ .limit = config.max_per_host },
                .max_slots = config.max_slots,
                .source = config.source,
                .proxy = config.proxy,
                .dns_resolver = try dns_mod.initExecutorResolver(IO, allocator, io, config),
                .slots = undefined,
            };
            errdefer self.dns_resolver.deinit(allocator);

            self.slots = try allocator.alloc(RequestSlot, config.max_slots);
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
            self.queue.deinit(self.allocator);
            self.allocator.destroy(self);
        }

        /// Submit a UDP tracker request. Thread-safe. The callback is invoked on
        /// the ring thread, never inside this call, and not at all on an
        /// error. The handle is for `cancel`.
        pub fn submit(self: *Self, request: Job) !Handle {
            var job = request;
            self.queue_mutex.lock();
            defer self.queue_mutex.unlock();
            if (!self.running.load(.acquire)) return error.ExecutorStopped;
            job.handle = @fromBackingInt(@intCast(self.last_handle + 1));
            try self.pending_jobs.append(self.allocator, job);
            self.last_handle += 1;
            return job.handle;
        }

        /// Close every socket made with the previous source. Connection IDs
        /// can be tied to the old public address, so forget those too. Jobs
        /// that have yet to start will use the new source.
        pub fn sourceChanged(self: *Self) void {
            self.conn_cache = .{};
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
        /// will never run, so the owner
        /// may free its context. Nothing waits: a request whose operation is still in
        /// flight keeps its slot until the operation has ended, which closing
        /// the socket brings about. A handle whose request is over is ignored.
        /// Only the event-loop thread may call this, also from `on_complete`.
        pub fn cancel(self: *Self, handle: Handle) void {
            {
                self.queue_mutex.lock();
                defer self.queue_mutex.unlock();
                if (removeJob(&self.pending_jobs, handle)) return;
            }
            if (self.queue.cancel(self.allocator, handle) != null) return;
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

        pub fn tick(self: *Self) void {
            if (comptime dns_mod.uses_cares) self.dns_resolver.tick();
            self.drainJobQueue();
            self.startJobs();
            self.checkTimeoutsAndRetransmit();
        }

        fn submitDnsPoll(self: *Self) !void {
            if (comptime use_async_dns) return;
            self.dns_poll_in_flight = true;
            errdefer self.dns_poll_in_flight = false;
            try self.io.poll(
                .{ .fd = self.dns_event_fd, .events = linux.POLL.IN },
                &self.dns_poll_completion,
                self,
                udpDnsPollComplete,
            );
        }

        fn udpDnsPollComplete(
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

        fn slotIdxFor(self: *const Self, slot: *const RequestSlot) u16 {
            const offset = @intFromPtr(slot) - @intFromPtr(self.slots.ptr);
            return @intCast(offset / @sizeOf(RequestSlot));
        }

        /// Every slot callback starts here, after clearing its in-flight flag.
        /// False means that the request ended while the operation was in
        /// flight: neither the slot nor the executor may be touched again.
        fn stillActive(self: *Self, slot: *RequestSlot) bool {
            if (slot.state != .closing) return true;
            self.releaseSlot(slot);
            return false;
        }

        fn udpSocketComplete(
            userdata: ?*anyopaque,
            completion: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *Self = @ptrCast(@alignCast(userdata.?));
            const slot: *RequestSlot = @fieldParentPtr("socket_completion", completion);
            slot.socket_in_flight = false;
            if (slot.state == .closing) {
                // The request ended first. Nobody else knows this socket.
                switch (result) {
                    .socket => |r| if (r) |fd| self.io.closeSocket(fd) else |_| {},
                    else => {},
                }
            }
            if (!self.stillActive(slot)) return .disarm;
            const slot_idx = self.slotIdxFor(slot);
            self.handleSocketCreated(slot, slot_idx, result.socket);
            return .disarm;
        }

        fn udpConnectComplete(
            userdata: ?*anyopaque,
            completion: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *Self = @ptrCast(@alignCast(userdata.?));
            const slot: *RequestSlot = @fieldParentPtr("connect_completion", completion);
            slot.connect_in_flight = false;
            if (!self.stillActive(slot)) return .disarm;
            const slot_idx = self.slotIdxFor(slot);
            const ok = switch (result) {
                .connect => |r| if (r) |_| true else |_| false,
                else => false,
            };
            if (!ok) {
                self.completeSlot(slot_idx, .{ .err = error.ConnectionRefused });
                return .disarm;
            }
            self.handleSocketConnected(slot, slot_idx);
            return .disarm;
        }

        fn udpSendComplete(
            userdata: ?*anyopaque,
            completion: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *Self = @ptrCast(@alignCast(userdata.?));
            const slot: *RequestSlot = @fieldParentPtr("send_completion", completion);
            slot.send_in_flight = false;
            if (!self.stillActive(slot)) return .disarm;
            const slot_idx = self.slotIdxFor(slot);
            const send_result: anyerror!usize = switch (result) {
                .sendmsg => |r| r,
                else => error.UnexpectedCompletion,
            };
            self.handleSend(slot, slot_idx, send_result);
            return .disarm;
        }

        fn udpRecvComplete(
            userdata: ?*anyopaque,
            completion: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *Self = @ptrCast(@alignCast(userdata.?));
            const slot: *RequestSlot = @fieldParentPtr("recv_completion", completion);
            slot.recv_in_flight = false;
            if (!self.stillActive(slot)) return .disarm;
            const slot_idx = self.slotIdxFor(slot);
            const fake_cqe = makeFakeCqe(switch (result) {
                .recvmsg => |r| if (r) |n|
                    std.math.cast(i32, n) orelse std.math.maxInt(i32)
                else |_|
                    -1,
                else => -1,
            });
            self.handleRecv(slot, slot_idx, fake_cqe);
            return .disarm;
        }

        /// Build a synthetic `linux.io_uring_cqe` so the existing handle*
        /// bodies (which still read `cqe.res`) can stay unchanged.
        fn makeFakeCqe(res: i32) linux.io_uring_cqe {
            return .{ .user_data = 0, .res = res, .flags = 0 };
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
            const job = turn.job;

            slot.job = job;
            slot.server = turn.server;
            slot.answers_before = turn.server.answers;
            slot.state = .dns_resolving;
            slot.deadline = self.clock.now() + 120; // 2 minute overall deadline
            slot.attempt = 0;

            if (self.proxy) |proxy| {
                self.start_proxy_request(slot, slot_idx, proxy);
                return;
            }

            // Resolve DNS (async)
            const host = job.hostSlice();
            if (comptime use_async_dns) {
                self.startAsyncDnsResolve(slot, slot_idx, host);
            } else {
                const result = self.dns_resolver.resolveAsync(
                    host,
                    job.port,
                    self.dns_event_fd,
                ) catch {
                    self.completeSlot(slot_idx, .{ .err = error.DnsResolutionFailed });
                    return;
                };

                switch (result) {
                    .resolved => |addr| {
                        slot.address = addr;
                        self.startUdpRequest(slot, slot_idx);
                    },
                    .pending => |dns_job| slot.dns_job = dns_job,
                }
            }
        }

        // ── DNS completion ───────────────────────────────────────

        fn startAsyncDnsResolve(self: *Self, slot: *RequestSlot, slot_idx: u16, host: []const u8) void {
            const result = self.dns_resolver.resolveAsync(
                host,
                slot.job.port,
                self,
                asyncDnsComplete,
            ) catch {
                self.completeSlot(slot_idx, .{ .err = error.DnsResolutionFailed });
                return;
            };

            switch (result) {
                .resolved => |addr| {
                    slot.address = addr;
                    self.startUdpRequest(slot, slot_idx);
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
            const slot_idx = self.slotIdxFor(slot);
            releaseDnsJob(slot);

            switch (result) {
                .resolved => |addr| {
                    slot.address = addr;
                    self.startUdpRequest(slot, slot_idx);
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

                if (dns_job.err) |err| {
                    self.completeSlot(@intCast(i), .{ .err = err });
                    continue;
                }

                if (dns_job.address) |addr| {
                    slot.address = addr;
                    self.dns_resolver.cacheResult(
                        self.allocator,
                        slot.job.hostSlice(),
                        addr,
                    );
                    releaseDnsJob(slot);
                    self.startUdpRequest(slot, @intCast(i));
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

        // ── UDP request flow ─────────────────────────────────────

        fn start_proxy_request(self: *Self, slot: *RequestSlot, slot_idx: u16, proxy: proxy_mod.Proxy) void {
            const destination = proxy_mod.Destination.from_host(slot.job.hostSlice(), slot.job.port) catch |err|
                return self.completeSlot(slot_idx, .{ .err = err });
            if (slot.job.kind == .resolve) return self.completeSlot(slot_idx, switch (destination) {
                .ip => |address| .{ .address = address },
                .name => .{ .err = error.ProxyRequiresDestination },
            });
            slot.proxy_target = destination;
            slot.proxy_send_header_len = proxy_mod.udp_header(&slot.proxy_send_header, destination) catch |err|
                return self.completeSlot(slot_idx, .{ .err = err });
            slot.state = .proxy_associating;
            slot.last_send_time = self.clock.now();
            slot.association.start(self.io, self.source, proxy, self, proxy_event) catch |err|
                self.completeSlot(slot_idx, .{ .err = err });
        }

        fn proxy_event(context: *anyopaque, association: *Association, event: Association.Event) void {
            const self: *Self = @ptrCast(@alignCast(context));
            const slot: *RequestSlot = @fieldParentPtr("association", association);
            if (!self.stillActive(slot)) return;
            const slot_idx = self.slotIdxFor(slot);
            switch (event) {
                .ready => |relay| {
                    slot.address = relay;
                    self.startUdpRequest(slot, slot_idx);
                },
                .failed => |err| self.completeSlot(slot_idx, .{ .err = err }),
                .closed => unreachable,
            }
        }

        fn startUdpRequest(self: *Self, slot: *RequestSlot, slot_idx: u16) void {
            if (slot.job.kind == .resolve) return self.completeSlot(slot_idx, .{ .address = slot.address });
            // Submit async socket creation via io_interface — udpSocketComplete
            // will set the destination and start the BEP 15 flow.
            slot.state = .connecting;
            slot.socket_in_flight = true;
            bound_socket.open(
                self.io,
                self.source,
                &slot.opening,
                .{ .connect_udp = slot.address },
                &slot.socket_completion,
                self,
                udpSocketComplete,
            ) catch |err| {
                slot.socket_in_flight = false;
                self.completeSlot(slot_idx, .{ .err = noSocket(slot, err) });
                return;
            };
        }

        fn noSocket(slot: *const RequestSlot, err: anyerror) anyerror {
            if (!bound_socket.isOurSide(err)) return error.SocketCreateFailed;
            log.warn("host is not contacted", .{ .host = slot.job.hostSlice(), .reason = err });
            return err;
        }

        /// Handle async UDP socket creation CQE — set destination and start BEP 15 flow.
        fn handleSocketCreated(self: *Self, slot: *RequestSlot, slot_idx: u16, result: anyerror!posix.fd_t) void {
            const fd = result catch |err| {
                self.completeSlot(slot_idx, .{ .err = noSocket(slot, err) });
                return;
            };
            slot.fd = fd;

            // UDP connect just sets the destination address, but route it through
            // the IO contract so alternate backends and SimIO see the same shape.
            slot.connect_in_flight = true;
            self.io.connect(
                .{ .fd = fd, .addr = slot.address },
                &slot.connect_completion,
                self,
                udpConnectComplete,
            ) catch {
                slot.connect_in_flight = false;
                self.completeSlot(slot_idx, .{ .err = error.ConnectionRefused });
                return;
            };
        }

        fn handleSocketConnected(self: *Self, slot: *RequestSlot, slot_idx: u16) void {
            // Check connection ID cache
            // A proxy may allocate a fresh source port for each association.
            const cached = if (slot.proxy_target == null) self.conn_cache.get(slot.job.hostSlice(), slot.job.port) else null;
            if (cached) |conn_id| {
                slot.using_cached_connection_id = true;
                slot.connection_id = conn_id;
                switch (slot.job.kind) {
                    .announce => self.startAnnounce(slot, slot_idx),
                    .scrape => self.startScrape(slot, slot_idx),
                    .resolve => unreachable, // sends nothing
                }
            } else {
                self.startConnect(slot, slot_idx);
            }
        }

        fn startConnect(self: *Self, slot: *RequestSlot, slot_idx: u16) void {
            slot.state = .connecting;
            slot.connect_txid = udp.generateTransactionId(self.random);
            self.sendRequest(slot, slot_idx);
        }

        fn startAnnounce(self: *Self, slot: *RequestSlot, slot_idx: u16) void {
            slot.state = .announcing;
            slot.request_txid = udp.generateTransactionId(self.random);
            self.sendRequest(slot, slot_idx);
        }

        fn startScrape(self: *Self, slot: *RequestSlot, slot_idx: u16) void {
            slot.state = .scraping;
            slot.request_txid = udp.generateTransactionId(self.random);
            self.sendRequest(slot, slot_idx);
        }

        /// Send the packet of the current state, and wait for the answer.
        fn sendRequest(self: *Self, slot: *RequestSlot, slot_idx: u16) void {
            slot.last_send_time = self.clock.now();
            slot.resend = slot.send_in_flight;
            if (!slot.resend) {
                slot.send_len = encodeRequest(slot);
                self.submitSendmsg(slot, slot_idx);
            }
            self.submitRecvmsg(slot, slot_idx);
        }

        fn encodeRequest(slot: *RequestSlot) usize {
            switch (slot.state) {
                .connecting => {
                    const encoded = (udp.ConnectRequest{ .transaction_id = slot.connect_txid }).encode();
                    slot.send_buf[0..encoded.len].* = encoded;
                    return encoded.len;
                },
                .announcing => {
                    const encoded = (udp.AnnounceRequest{
                        .connection_id = slot.connection_id,
                        .transaction_id = slot.request_txid,
                        .info_hash = slot.job.info_hash,
                        .peer_id = slot.job.peer_id,
                        .downloaded = slot.job.downloaded,
                        .left = slot.job.left,
                        .uploaded = slot.job.uploaded,
                        .event = slot.job.event,
                        .ip = 0,
                        .key = slot.job.key,
                        .num_want = slot.job.num_want,
                        .port = slot.job.listen_port,
                    }).encode();
                    slot.send_buf[0..encoded.len].* = encoded;
                    return encoded.len;
                },
                .scraping => {
                    const encoded = udp.ScrapeRequest.encodeSingle(slot.connection_id, slot.request_txid, slot.job.info_hash);
                    slot.send_buf[0..encoded.len].* = encoded;
                    return encoded.len;
                },
                else => unreachable,
            }
        }

        // ── io_uring sendmsg/recvmsg ─────────────────────────────

        fn submitSendmsg(self: *Self, slot: *RequestSlot, slot_idx: u16) void {
            if (slot.send_in_flight or slot.state == .closing or slot.state == .free) return;
            const header_count: usize = @intFromBool(slot.proxy_target != null);
            if (header_count != 0) slot.send_iov[0] = .{
                .base = &slot.proxy_send_header,
                .len = slot.proxy_send_header_len,
            };
            slot.send_iov[header_count] = .{
                .base = @ptrCast(&slot.send_buf),
                .len = slot.send_len,
            };
            slot.send_msg = .{
                .name = null,
                .namelen = 0,
                .iov = @ptrCast(&slot.send_iov),
                .iovlen = @intCast(1 + header_count),
                .control = null,
                .controllen = 0,
                .flags = 0,
            };

            slot.send_in_flight = true;
            self.io.sendmsg(
                .{ .fd = slot.fd, .msg = &slot.send_msg },
                &slot.send_completion,
                self,
                udpSendComplete,
            ) catch {
                slot.send_in_flight = false;
                self.completeSlot(slot_idx, .{ .err = error.SubmitFailed });
            };
        }

        fn submitRecvmsg(self: *Self, slot: *RequestSlot, slot_idx: u16) void {
            if (slot.recv_in_flight or slot.state == .closing or slot.state == .free) return;
            slot.recv_addr = std.mem.zeroes(net.Address);
            slot.recv_iov[0] = .{
                .base = @ptrCast(&slot.recv_buf),
                .len = if (slot.proxy_target == null) max_response_size else slot.recv_buf.len,
            };
            slot.recv_msg = .{
                .name = @ptrCast(&slot.recv_addr),
                .namelen = @sizeOf(net.Address),
                .iov = &slot.recv_iov,
                .iovlen = 1,
                .control = null,
                .controllen = 0,
                .flags = 0,
            };

            slot.recv_in_flight = true;
            self.io.recvmsg(
                .{ .fd = slot.fd, .msg = &slot.recv_msg },
                &slot.recv_completion,
                self,
                udpRecvComplete,
            ) catch {
                slot.recv_in_flight = false;
                self.completeSlot(slot_idx, .{ .err = error.SubmitFailed });
            };
        }

        // ── CQE handlers ─────────────────────────────────────────

        fn handleSend(self: *Self, slot: *RequestSlot, slot_idx: u16, send_result: anyerror!usize) void {
            if (slot.resend) return self.sendRequest(slot, slot_idx);
            // For UDP, send completion just means the datagram was queued.
            // Errors are rare but possible.
            _ = send_result catch |err| {
                log.debug("UDP tracker sendmsg failed", .{ .reason = err });
                // Don't complete yet -- the retransmission timer will handle it
                return;
            };
        }

        fn handleRecv(self: *Self, slot: *RequestSlot, slot_idx: u16, cqe: linux.io_uring_cqe) void {
            if (cqe.res < 0) {
                // Recv failed -- could be a timeout or connection error
                log.debug("UDP tracker recvmsg failed", .{ .errno = -cqe.res });
                // The retransmission arms it again. Doing that here could
                // spin on an error that does not go away.
                return;
            }

            var n: usize = @intCast(cqe.res);
            if (slot.proxy_target) |destination| {
                if (!slot.recv_addr.eql(slot.address)) return self.submitRecvmsg(slot, slot_idx);
                if (slot.recv_msg.flags & posix.MSG.TRUNC != 0) return self.submitRecvmsg(slot, slot_idx);
                const datagram = proxy_mod.unwrap_datagram(slot.recv_buf[0..n]) catch
                    return self.submitRecvmsg(slot, slot_idx);
                if (destination.get_port() != datagram.source.get_port())
                    return self.submitRecvmsg(slot, slot_idx);
                switch (destination) {
                    .ip => |address| if (datagram.source != .ip or !address.eql(datagram.source.ip))
                        return self.submitRecvmsg(slot, slot_idx),
                    .name => |name| if (datagram.source == .name and !std.ascii.eqlIgnoreCase(name.host, datagram.source.name.host))
                        return self.submitRecvmsg(slot, slot_idx),
                }
                n = datagram.data.len;
                if (n > max_response_size) return self.submitRecvmsg(slot, slot_idx);
                std.mem.copyForwards(u8, slot.recv_buf[0..n], datagram.data);
            }
            if (n < 8) {
                // Too short for any valid response
                self.submitRecvmsg(slot, slot_idx);
                return;
            }

            slot.recv_len = n;
            if (slot.server) |server| server.answered();

            // Check for error response
            if (udp.isErrorResponse(slot.recv_buf[0..n])) {
                const txid = if (slot.state == .connecting) slot.connect_txid else slot.request_txid;
                if (n < 8 or std.mem.readInt(u32, slot.recv_buf[4..8], .big) != txid) {
                    self.submitRecvmsg(slot, slot_idx);
                    return;
                }
                const msg = udp.parseErrorMessage(slot.recv_buf[0..n]);

                // If we were using a cached connection ID for announce/scrape,
                // the ID may be stale. Invalidate and retry with fresh connect.
                if (slot.using_cached_connection_id) {
                    slot.using_cached_connection_id = false;
                    self.conn_cache.invalidate(slot.job.hostSlice(), slot.job.port);
                    slot.attempt = 0;
                    self.startConnect(slot, slot_idx);
                    return;
                }
                self.completeSlot(slot_idx, .{ .err = error.TrackerError, .failure_message = msg });
                return;
            }

            switch (slot.state) {
                .connecting => self.handleConnectResponse(slot, slot_idx),
                .announcing => self.handleAnnounceResponse(slot, slot_idx),
                .scraping => self.handleScrapeResponse(slot, slot_idx),
                else => {},
            }
        }

        fn handleConnectResponse(self: *Self, slot: *RequestSlot, slot_idx: u16) void {
            const resp = udp.ConnectResponse.decode(slot.recv_buf[0..slot.recv_len]) catch {
                // Invalid response -- wait for retransmission
                self.submitRecvmsg(slot, slot_idx);
                return;
            };

            if (resp.transaction_id != slot.connect_txid) {
                // Stale response from a previous request -- ignore
                self.submitRecvmsg(slot, slot_idx);
                return;
            }

            // Cache the connection ID
            slot.connection_id = resp.connection_id;
            if (slot.proxy_target == null) self.conn_cache.put(slot.job.hostSlice(), slot.job.port, resp.connection_id);

            // Proceed to announce or scrape
            slot.attempt = 0;
            switch (slot.job.kind) {
                .announce => self.startAnnounce(slot, slot_idx),
                .scrape => self.startScrape(slot, slot_idx),
                .resolve => unreachable, // sends nothing
            }
        }

        fn handleAnnounceResponse(self: *Self, slot: *RequestSlot, slot_idx: u16) void {
            const resp = udp.AnnounceResponse.decode(slot.recv_buf[0..slot.recv_len]) catch {
                self.submitRecvmsg(slot, slot_idx);
                return;
            };

            if (resp.transaction_id != slot.request_txid) {
                self.submitRecvmsg(slot, slot_idx);
                return;
            }

            // Deliver the raw response body to the caller
            self.completeSlot(slot_idx, .{
                .body = slot.recv_buf[0..slot.recv_len],
                .body_len = slot.recv_len,
            });
        }

        fn handleScrapeResponse(self: *Self, slot: *RequestSlot, slot_idx: u16) void {
            const header = udp.ScrapeResponse.decodeHeader(slot.recv_buf[0..slot.recv_len]) catch {
                self.submitRecvmsg(slot, slot_idx);
                return;
            };

            if (header.transaction_id != slot.request_txid) {
                self.submitRecvmsg(slot, slot_idx);
                return;
            }

            self.completeSlot(slot_idx, .{
                .body = slot.recv_buf[0..slot.recv_len],
                .body_len = slot.recv_len,
            });
        }

        // ── Timeout and retransmission ───────────────────────────

        fn checkTimeoutsAndRetransmit(self: *Self) void {
            const now = self.clock.now();
            for (self.slots, 0..) |*slot, i| {
                switch (slot.state) {
                    .free, .closing, .dns_resolving => continue,
                    .proxy_associating => {
                        if (now - slot.last_send_time >= 10)
                            self.completeSlot(@intCast(i), .{ .err = error.ProxyAssociationTimedOut });
                        continue;
                    },
                    .connecting, .announcing, .scraping => {},
                }

                // Check overall deadline
                if (now >= slot.deadline) {
                    // Tracker did not respond within the overall deadline:
                    // BEP 15 has no separate "connect error" surface, so the
                    // analog of TCP's ConnectionTimedOut is "we sent
                    // datagrams to the resolved IP and nothing came back."
                    // Drop the cache entry so the next announce re-resolves.
                    self.dns_resolver.invalidate(self.allocator, slot.job.hostSlice());
                    self.completeSlot(@intCast(i), .{ .err = error.TrackerTimeout });
                    continue;
                }

                // Nothing has been sent before the socket is connected.
                if (slot.socket_in_flight or slot.connect_in_flight) continue;

                // Check retransmission timeout
                const timeout_secs: i64 = @intCast(udp.retransmitTimeout(slot.attempt));
                if (now - slot.last_send_time >= timeout_secs) {
                    slot.attempt += 1;
                    if (slot.attempt > udp.max_retries) {
                        // Same rationale as the deadline branch above: full
                        // BEP 15 exponential backoff exhausted with no
                        // response — the IP looks dead.
                        self.dns_resolver.invalidate(self.allocator, slot.job.hostSlice());
                        self.completeSlot(@intCast(i), .{ .err = error.TrackerTimeout });
                        continue;
                    }

                    // Retransmit
                    slot.last_send_time = now;
                    log.debug("retransmitting UDP tracker request", .{ .attempt = slot.attempt, .host = slot.job.hostSlice(), .port = slot.job.port });
                    self.submitSendmsg(slot, @intCast(i));
                    self.submitRecvmsg(slot, @intCast(i));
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

        /// Report the result and end the request. The slot can still be in use
        /// by the backend afterwards; see `closeSlot`.
        fn completeSlot(self: *Self, slot_idx: u16, result: RequestResult) void {
            const slot = &self.slots[slot_idx];
            if (slot.state == .free or slot.state == .closing) return;

            const server_is_down = if (result.err) |err| slot.showsServerDown(err) else false;
            slot.state = .closing;
            // `result` may point into `recv_buf`, so report before closing.
            var report = result;
            report.handle = slot.job.handle;
            slot.job.on_complete(slot.job.context, report);
            // Before closing: the slot keeps `server`.
            if (server_is_down) while (self.queue.takeFrom(self.allocator, slot.server.?)) |job| {
                job.on_complete(job.context, .{ .handle = job.handle, .err = result.err });
            };
            self.closeSlot(slot);
        }

        fn closeSlot(self: *Self, slot: *RequestSlot) void {
            std.debug.assert(slot.state == .closing);
            releaseDnsJob(slot);
            slot.closing_resources = true;
            slot.association.stop(self.io);
            if (slot.fd >= 0) {
                const fd = slot.fd;
                slot.fd = -1;
                // Ends the operations in flight. Their callbacks may run in here.
                self.io.closeSocket(fd);
            }
            slot.closing_resources = false;
            self.releaseSlot(slot);
        }

        /// Free a closing slot, unless the backend still holds it.
        fn releaseSlot(self: *Self, slot: *RequestSlot) void {
            if (slot.state != .closing or slot.inFlight()) return;
            if (slot.server) |server| self.queue.finished(self.allocator, server, slot.job.order);
            slot.* = .{};
            self.freeIfUnused();
        }
    };
}

/// Daemon-side alias: the `RealIO` instantiation of the UDP tracker
/// executor. Sim tests instantiate `UdpTrackerExecutorOf(SimIO)` directly;
/// production code references this alias unchanged.
pub const UdpTrackerExecutor = UdpTrackerExecutorOf(RealIO);

test "UdpTrackerExecutor uses independent send and recv completions" {
    const sim_io_mod = @import("../io/sim_io.zig");
    const SimIO = sim_io_mod.SimIO;
    const Executor = UdpTrackerExecutorOf(SimIO);

    const allocator = std.testing.allocator;
    var io = try SimIO.init(allocator, .{ .seed = 0x715 });
    defer io.deinit();

    var random = Random.simRandom(0x715);
    var slots = @as([1]Executor.RequestSlot, @splat(.{}));
    var executor = Executor{
        .allocator = allocator,
        .io = &io,
        .random = &random,
        .dns_event_fd = -1,
        .pending_jobs = .empty,
        .slots = slots[0..],
        .queue = .{ .limit = 1 },
        .max_slots = 1,
        .dns_resolver = try dns_mod.initExecutorResolver(@TypeOf(io), allocator, &io, Executor.Config{}),
    };
    defer executor.dns_resolver.deinit(allocator);

    const Ctx = struct {
        completed: bool = false,
        err: ?anyerror = null,

        fn onComplete(context: *anyopaque, result: Executor.RequestResult) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.completed = true;
            self.err = result.err;
        }
    };
    var ctx = Ctx{};

    var job = Executor.Job{
        .context = @ptrCast(&ctx),
        .on_complete = Ctx.onComplete,
        .port = 6969,
    };
    const host = "127.0.0.1";
    @memcpy(job.host[0..host.len], host);
    job.host_len = host.len;

    const slot = &executor.slots[0];
    slot.* = .{
        .state = .connecting,
        .fd = -1,
        .job = job,
        .address = net.Address.initIp4(.{ 127, 0, 0, 1 }, 6969),
    };

    executor.startConnect(slot, 0);

    try std.testing.expect(!ctx.completed);
    try std.testing.expect(slot.send_in_flight);
    try std.testing.expect(slot.recv_in_flight);
    try std.testing.expect(slot.send_msg.name == null);
    try std.testing.expectEqual(@as(posix.socklen_t, 0), slot.send_msg.namelen);

    slot.state = .closing;
    try io.tick(0);
    try std.testing.expect(slot.state == .free);
}
