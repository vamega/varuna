const proxy_tls = @import("proxy_tls.zig");
const proxy_mod = @import("proxy.zig");
const ProxyAssociation = @import("proxy_association.zig").Association;
const std = @import("std");
const posix = @import("posix_compat");
const net = @import("net_compat");
const sync = @import("sync_compat");
const log = @import("logging").scoped(.event_loop);
pub const tcp_listen_backlog = 128;
const Bitfield = @import("../bitfield.zig").Bitfield;
const config_mod = @import("../config.zig");
const TransportDisposition = config_mod.TransportDisposition;
const PieceTracker = @import("../torrent/piece_tracker.zig").PieceTracker;
const session_mod = @import("../torrent/session.zig");
const Hasher = @import("hasher.zig").Hasher;
const WorkerPoolOf = @import("worker_pool.zig").WorkerPoolOf;
const RateLimiter = @import("rate_limiter.zig").RateLimiter;
const TokenBucket = @import("rate_limiter.zig").TokenBucket;
const addr_mod = @import("../net/address.zig");
const bound_socket = @import("bound_socket.zig");
const utp_mod = @import("../net/utp.zig");
const utp_mgr = @import("../net/utp_manager.zig");
const mse = @import("../crypto/mse.zig");
const backend = @import("backend.zig");
pub const RealIO = backend.RealIO;
pub const io_interface = @import("io_interface.zig");
const SuperSeedState = @import("super_seed.zig").SuperSeedState;
const HugePageCache = @import("../storage/huge_page_cache.zig").HugePageCache;
const BanList = @import("../net/ban_list.zig").BanList;
const SmartBan = @import("../net/smart_ban.zig").SmartBan;
const dp_mod = @import("downloading_piece.zig");
pub const DownloadingPiece = dp_mod.DownloadingPiece;
pub const DownloadingPieceKey = dp_mod.DownloadingPieceKey;
pub const DownloadingPieceMap = dp_mod.DownloadingPieceMap;

const disk_deadline = @import("disk_deadline.zig");
const disk_scheduler = @import("disk_scheduler.zig");
const disk_failure = @import("disk_failure.zig");
const disk_io = @import("disk_io.zig");
const recheck_mod = @import("recheck.zig");
const http_executor_mod = @import("http_executor.zig");
const udp_tracker_executor_mod = @import("../tracker/udp_executor.zig");
const rpc_server_mod = @import("../rpc/server.zig");

// Sub-modules: focused implementations that operate on *EventLoop
const peer_handler = @import("peer_handler.zig");
const peer_steps = @import("peer_steps.zig");
const seed_handler = @import("seed_handler.zig");
const peer_policy = @import("peer_policy.zig");
const hash_messages = @import("hash_messages.zig");
const utp_handler = @import("utp_handler.zig");
const dht_handler = @import("dht_handler.zig");
const metadata_handler = @import("metadata_handler.zig");
const web_seed_handler = @import("web_seed_handler.zig");
const file_space_mod = @import("file_space.zig");
const have = @import("have.zig");
const UncheckedPieces = @import("unchecked_pieces.zig").UncheckedPieces;
const peer_candidates_mod = @import("peer_candidates.zig");

// ── Re-exported type definitions (moved to types.zig) ────

pub const types = @import("types.zig");
pub const max_peers = types.max_peers;
pub const TorrentId = types.TorrentId;
pub const PeerMode = types.PeerMode;
pub const Transport = types.Transport;
pub const PeerState = types.PeerState;
pub const SocketSetupStage = types.SocketSetupStage;
pub const SocketSetupAfter = types.SocketSetupAfter;
pub const Peer = types.Peer;
pub const SpeedStats = types.SpeedStats;
pub const SeedCounts = types.SeedCounts;
pub const TorrentContext = types.TorrentContext;
pub const PeerCandidateSource = peer_candidates_mod.PeerCandidateSource;

const clock_mod = @import("clock.zig");
pub const Clock = clock_mod.Clock;
const random_mod = @import("../runtime/random.zig");
pub const Random = random_mod.Random;

/// Passive inbound reachability as qBittorrent and libtorrent report it.
pub const ConnectionStatus = enum {
    disconnected,
    firewalled,
    connected,

    pub fn text(self: ConnectionStatus) []const u8 {
        return switch (self) {
            .disconnected => "disconnected",
            .firewalled => "firewalled",
            .connected => "connected",
        };
    }
};

// ── Event loop ────────────────────────────────────────────
//
// `EventLoop` is generic over its IO backend at compile time. Daemon
// callsites use the concrete `EventLoop = EventLoopOf(RealIO)` alias
// declared below the function; sim tests instantiate `EventLoopOf(SimIO)`
// directly. The struct body and methods are identical for either; only
// the `io: IO` field type and any direct `IO.init` calls vary.
//
// Cross-module handler functions (peer_handler / utp_handler / protocol /
// seed_handler / web_seed_handler / dht_handler) take `self: anytype` so
// they work with either instantiation without per-IO duplication of
// signatures.

pub fn EventLoopOf(comptime IO: type) type {
    return struct {
        const Self = @This();

        pub const small_send_capacity: usize = 256;
        pub const StartWorkers = WorkerPoolOf(IO);
        const default_torrent_capacity: usize = 64;
        const PieceStore = @import("../storage/writer.zig").PieceStoreOf(IO);

        // Per-IO instantiation of the recheck state machine. The daemon
        // sees `AsyncRecheck = AsyncRecheckOf(RealIO)`; sim tests see
        // `AsyncRecheckOf(SimIO)` with the same surface.
        pub const AsyncRecheck = recheck_mod.AsyncRecheckOf(IO);

        // Same shape for AsyncMetadataFetch — daemon sees the RealIO
        // instantiation; sim tests instantiate `AsyncMetadataFetchOf(SimIO)`
        // through this alias.
        pub const AsyncMetadataFetch = metadata_handler.AsyncMetadataFetchOf(IO);
        pub const UtpPeerOwner = struct {
            peer_slot: u16 = 0,
            peer_generation: u16 = 0,
            utp_generation: u32 = 0,
            occupied: bool = false,
        };
        /// How long a VPN that came back stays unused at most.
        const source_check_interval_s: i64 = 10;
        /// More magnet links than this have to wait for their turn.
        pub const max_metadata_fetches = 16;

        pub const MagnetPeers = struct {
            context: *anyopaque,
            found: *const fn (context: *anyopaque, info_hash: [20]u8, peers: []const net.Address) void,
        };
        pub const HttpExecutor = http_executor_mod.HttpExecutorOf(IO);
        pub const UdpTrackerExecutor = udp_tracker_executor_mod.UdpTrackerExecutorOf(IO);
        pub const ApiServer = rpc_server_mod.ApiServerOf(IO);

        pub const PendingWriteKey = struct {
            piece_index: u32,
            torrent_id: TorrentId,
        };

        pub const PendingWrite = struct {
            write_id: u32,
            piece_index: u32,
            torrent_id: TorrentId,
            slot: u16,
            buf: []u8,
            spans_remaining: u32,
            write_failed: bool = false,
            sched_charges: disk_scheduler.ChargeSet = .{},
        };

        // ── Re-exported buffer pool types (moved to buffer_pools.zig) ──
        const bp = @import("buffer_pools.zig");
        pub const PieceBuffer = bp.PieceBuffer;
        const PieceBufferPool = bp.PieceBufferPool;
        pub const VectoredSendState = bp.VectoredSendState;
        const vectored_send_backing_align = bp.vectored_send_backing_align;
        const VectoredSendLayout = bp.VectoredSendLayout;
        const VectoredSendPool = bp.VectoredSendPool;
        pub const PendingSend = bp.PendingSend;
        pub const PendingSendPool = bp.PendingSendPool;
        const SmallSendPool = bp.SmallSendPool;

        /// A uTP packet waiting to be sent over the UDP socket.
        /// Sized for a full UDP datagram (header + payload).
        pub const UtpQueuedPacket = struct {
            data: [1500]u8 = undefined,
            len: usize = 0,
            remote: net.Address,
        };

        pub const utp_send_slot_count: usize = 64;

        pub const UtpSendSlot = struct {
            manager: ?*utp_mgr.UtpManager = null,
            packet: utp_mod.UtpPacketHandle = undefined,
            data: [1500 + proxy_mod.max_udp_header]u8 = undefined,
            len: usize = 0,
            remote: net.Address = undefined,
            addr: net.Address = undefined,
            original_family: posix.sa_family_t = 0,
            iov: [1]posix.iovec_const = undefined,
            msg: posix.msghdr_const = undefined,
            completion: io_interface.Completion = .{},
            active: bool = false,
        };

        pub const utp_recv_slot_count: usize = 8;

        pub const UtpRecvSlot = struct {
            data: [1500 + proxy_mod.max_udp_header]u8 = undefined,
            iov: [1]posix.iovec = undefined,
            addr: net.Address = undefined,
            msg: posix.msghdr = undefined,
            completion: io_interface.Completion = .{},
            active: bool = false,
        };

        /// A one-shot timer callback scheduled via scheduleTimer().
        /// Fired when the monotonic clock passes fire_at_ms.
        pub const TimerCallback = struct {
            fire_at_ms: i64, // monotonic clock target in milliseconds
            context: *anyopaque,
            callback: *const fn (*anyopaque) void,
        };

        /// Queued piece block response for batched sending.
        /// Multiple blocks queued in the same tick are combined into one send.
        pub const QueuedBlockResponse = struct {
            slot: u16,
            piece_index: u32,
            block_offset: u32,
            block_length: u32,
            piece_buffer: *PieceBuffer,
            slot_generation: u16 = 0,
        };

        /// Tracks an async piece read for seed mode.
        /// For multi-span pieces, multiple io_uring reads are submitted.
        /// When all reads complete, the piece response is sent.
        pub const PendingPieceRead = struct {
            read_id: u32,
            torrent_id: TorrentId,
            slot: u16,
            piece_index: u32,
            block_offset: u32,
            block_length: u32,
            piece_buffer: *PieceBuffer,
            spans_remaining: u32,
            read_failed: bool = false,
            /// The hasher has the bytes, because the piece is unchecked.
            is_checking: bool = false,
            slot_generation: u16,
            /// `TorrentContext.seed_cache_generation` when this read started.
            cache_generation: u32 = 0,
            /// Piece-scoped invalidation (e.g. an on-disk write replaced this piece).
            stale: bool = false,
            /// Logical scheduler charges held until the read is answered/dropped.
            sched_charges: disk_scheduler.ChargeSet = .{},
            /// Lane chosen at admission, reused for tracking and release.
            sched_lane: disk_scheduler.Lane = .fast_read,
        };

        const ReadFollower = struct {
            read_id: u32,
            slot: u16,
            slot_generation: u16,
            block_offset: u32,
            block_length: u32,
        };

        pub const AnnounceResult = struct {
            torrent_id: TorrentId,
            /// The swarm that the peers are in.
            swarm_hash: [20]u8,
            peers: []net.Address,
        };

        /// `io_interface`-based io_uring backend driving every async op.
        /// Stage 2 replaced the legacy packed-userdata ring with a single
        /// caller-owned-Completion model.
        io: IO,
        allocator: std.mem.Allocator,
        peers: []Peer,
        peer_times: []types.PeerTimes,
        /// Number of peer slots initialized so far. A daemon initializes each
        /// slot when it is first used, so an idle loop does not touch (and make
        /// resident) the whole peer array.
        peer_initialized: usize = 0,
        peer_count: u16 = 0,
        /// A non-local inbound peer completed its BitTorrent handshake since the
        /// listeners last changed. Passive evidence that remote peers can reach
        /// this daemon, as libtorrent's incoming-connection test.
        has_external_inbound_peer: bool = false,
        running: bool = true,
        clock: Clock = .real,
        log_output: ?*@import("log_output.zig") = null,
        status_log: @import("../runtime/status_log.zig") = .{},
        /// Daemon-wide CSPRNG (`runtime.Random`). Both production and
        /// simulation paths read here. Initialized once in `initBare`
        /// from the OS CSPRNG (`Random.realRandom()` reads 32 bytes
        /// from `getrandom(2)` and seeds ChaCha8). Tests driving sim
        /// time should overwrite this field with a
        /// `Random.simRandom(seed)` value before submitting any work
        /// — both non-crypto paths (UDP tracker tx-ids, smart-ban
        /// tie-breaks, jittered delays) and crypto-sensitive paths
        /// (MSE handshake DH keys, peer IDs, DHT node IDs, DHT
        /// tokens, RPC SID) draw from this single source. See
        /// `runtime/random.zig` for the threat model and migration
        /// history.
        random: Random,

        /// Graceful shutdown: when true, the event loop stops accepting new work
        /// and waits for in-flight transfers to complete before setting running=false.
        draining: bool = false,
        /// The hasher takes no more pieces.
        is_deiniting: bool = false,
        /// Wall-clock time when transfer draining ends. The remaining shutdown
        /// budget is reserved for persistence and I/O teardown.
        drain_deadline: i64 = 0,
        /// The entire shutdown uses this monotonic deadline. Its ring timeout
        /// wakes a blocked I/O tick, including ticks in final teardown.
        shutdown_deadline_ms: ?i64 = null,
        shutdown_deadline_completion: io_interface.Completion = .{},
        shutdown_deadline_cancel_completion: io_interface.Completion = .{},
        shutdown_deadline_pending: bool = false,
        shutdown_deadline_cancel_pending: bool = false,
        shutdown_deadline_expired: bool = false,
        /// Requests under way that tell a tracker that we leave a swarm. A drain
        /// waits for them until the deadline, which is short: a tracker that
        /// does not answer must not hold up the exit.
        goodbyes_in_flight: u32 = 0,
        goodbye_deadline: i64 = 0,
        /// Total shutdown budget in seconds. Zero skips the drain and allows
        /// one second for the reply and safe teardown.
        shutdown_timeout: u32 = 10,

        // Multi-torrent contexts
        torrents: std.ArrayList(?TorrentContext),
        free_torrent_ids: std.ArrayList(TorrentId),
        active_torrent_ids: std.ArrayList(TorrentId),
        torrents_with_peers: std.ArrayList(TorrentId),
        /// Torrents that may have a peer to connect to now. The event loop looks
        /// at these in each pass, and at all torrents once a second.
        dialing_torrents: std.AutoArrayHashMapUnmanaged(TorrentId, void) = .empty,
        candidates_checked_at: ?i64 = null,
        /// A candidate waits for the UDP socket. The next pass opens it.
        utp_listener_wanted: bool = false,
        web_seed_torrents: std.AutoArrayHashMapUnmanaged(TorrentId, void) = .empty,
        torrent_speeds_at: ?i64 = null,
        peer_timeouts_at: ?i64 = null,
        peer_keepalives_at: ?i64 = null,
        peer_speeds_at: ?i64 = null,
        /// Some torrent has `new_pieces` that a peer may not know about.
        has_new_pieces: bool = false,
        info_hash_to_torrent: std.AutoHashMap([20]u8, TorrentId),
        mse_req2_to_hash: std.AutoHashMap([20]u8, [20]u8),
        torrent_count: TorrentId = 0,
        next_torrent_context_epoch: u64 = 0,
        // Process counters deliberately exclude restored or rechecked bytes.
        payload_received: u64 = 0,
        payload_submitted: u64 = 0,

        // Listening port for tracker announces
        port: u16 = 6881,

        /// The interface and the address of all sockets that are not of the
        /// WebAPI. The executors borrow it.
        source: bound_socket.Source = .{},
        /// A device received through the WebAPI must outlive the request.
        proxy: ?proxy_mod.Proxy = null,
        proxy_udp: ProxyAssociation = .{},
        proxy_udp_started_at: i64 = 0,
        proxy_udp_retry_at: i64 = 0,
        owned_bind_device: ?[]const u8 = null,
        reconfiguring_peer_network: bool = false,
        /// The service manager owns a copy and controls where it listens.
        inherited_peer_listener: bool = false,
        source_checked_at: i64 = 0,
        /// It could not be started. `checkSource` tries it again.
        tcp_listener_failed: bool = false,
        udp_listener_failed: bool = false,

        // MSE/PE (BEP 6) encryption mode
        encryption_mode: mse.EncryptionMode = .preferred,

        // Runtime feature toggles (can be changed via API)
        pex_enabled: bool = true,
        /// Fine-grained transport control: which TCP/uTP directions are allowed.
        transport_disposition: TransportDisposition = TransportDisposition.tcp_and_utp,
        // signalfd for SIGINT/SIGTERM — produces a CQE via `io.poll` when
        // a shutdown signal arrives. The callback (`signalPollComplete`)
        // sets `running = false` and re-arms after the first signal so a
        // second signal forces immediate shutdown.
        signal_fd: posix.fd_t = -1,
        signal_completion: io_interface.Completion = .{},
        signal_pending: bool = false,

        // Accept socket for seeding (-1 if not seeding)
        listen_fd: posix.fd_t = -1,
        // Caller-owned completion for accept on `listen_fd`. RealIO uses
        // single-shot accept here so the accepted peer address has stable
        // storage; the callback rearms after each completion.
        accept_completion: io_interface.Completion = .{},
        accept_addr: io_interface.AcceptAddressBuffer = .{},
        accept_pending: bool = false,
        /// Ends the accept in `deinit`, which does not own `listen_fd`.
        accept_cancel_completion: io_interface.Completion = .{},

        // uTP over UDP: single UDP socket + connection multiplexer
        udp_fd: posix.fd_t = -1,
        utp_manager: ?*utp_mgr.UtpManager = null,
        /// O(1) mapping from a uTP connection slot to its peer. Checked against
        /// both peer and uTP generations so stale entries are never followed.
        utp_peer_owners: [utp_mgr.max_connections]UtpPeerOwner = @splat(.{}),
        retired_packets: PacketStats = .{},
        utp_settings: utp_mod.UtpSettings = .{},
        utp_preallocate_packet_pool: bool = false,
        // Persistent recv slots and msghdrs for concurrent io_uring RECVMSGs.
        utp_recv_slots: [utp_recv_slot_count]UtpRecvSlot =
            @as([utp_recv_slot_count]UtpRecvSlot, @splat(.{})),
        utp_recv_active: u16 = 0,
        utp_recv_next_slot: u16 = 0,
        // Persistent send slots and msghdrs for concurrent io_uring SENDMSGs.
        utp_send_slots: [utp_send_slot_count]UtpSendSlot =
            @as([utp_send_slot_count]UtpSendSlot, @splat(.{})),
        utp_send_inflight: u16 = 0,
        utp_send_next_slot: u16 = 0,
        utp_send_pending: bool = false,
        udp_ipv6_unreachable: bool = false,
        // Outbound packet queue (when a send is already in flight)
        utp_send_queue: std.Deque(UtpQueuedPacket) = .empty,
        // send completions live in utp_send_slots; recv completions live in utp_recv_slots.

        // DHT (BEP 5): distributed hash table engine for trackerless peer discovery.
        // Shares the UDP socket with uTP. Incoming datagrams starting with 'd'
        // (bencode dict) are routed to DHT; others go to uTP.
        dht_engine: ?*@import("../dht/dht.zig").DhtEngine = null,
        /// Asked when no DHT node answers. Empty in tests, so that they contact
        /// nobody. Needs `udp_tracker_executor`.
        dht_bootstrap_nodes: []const @import("../dht/bootstrap.zig").BootstrapEntry = &.{},

        // API server (shares the event loop's ring)
        api_server: ?*ApiServer = null,

        // Generic HTTP executor (shares the event loop's ring).
        // CQEs for http_socket/http_connect/http_send/http_recv route here.
        http_executor: ?*HttpExecutor = null,

        // UDP tracker executor (shares the event loop's ring, BEP 15).
        // Lives in `src/tracker/` so the dependency points downward
        // (io <- tracker, never io -> daemon). EventLoop calls `tick()` once per loop iteration
        // (see below); construction and lifecycle live in SessionManager.
        udp_tracker_executor: ?*UdpTrackerExecutor = null,

        // Complete pieces bitfield (for seeding -- which pieces we can serve)
        complete_pieces: ?*const Bitfield = null,

        /// Wake-up timeout completion. Used by `submitTimeout` to break a
        /// blocking `io.tick(1)` after a deadline so external callers (tests,
        /// perf, daemon startup) can poll periodically.
        wake_timeout_completion: io_interface.Completion = .{},
        timeout_pending: bool = false,

        // One-shot timer callbacks driven by `io.timeout` on the new
        // io_interface ring. The completion is owned by the EventLoop and
        // re-armed for each next-earliest deadline.
        tick_timeout_completion: io_interface.Completion = .{},
        timer_pending: bool = false,
        timer_callbacks: std.ArrayList(TimerCallback) = std.ArrayList(TimerCallback).empty,

        /// Cancels in flight that `deinit` has submitted.
        shutdown_cancels: u8 = 0,
        shutdown_timer_cancels: [2]io_interface.Completion = @splat(.{}),
        /// Metadata fetches that were destroyed, but still have operations in
        /// flight.
        ending_fetches: usize = 0,

        // Pending disk writes: track buffers that io_uring is writing to disk.
        pending_writes: std.AutoHashMapUnmanaged(u32, PendingWrite),
        pending_write_lookup: std.AutoHashMapUnmanaged(PendingWriteKey, u32),
        next_pending_write_id: u32 = 1,

        // Pending sends: track allocated send buffers (for seed piece responses).
        // The PendingSends themselves live in `pending_send_pool`; this list
        // holds pointers into the pool for O(N) lookup by (slot, send_id).
        pending_sends: std.ArrayList(*PendingSend),
        pending_send_pool: PendingSendPool,
        small_send_pool: SmallSendPool,
        // Monotonic counter for unique PendingSend identification across CQEs.
        // Starts at 1; send_id == 0 is reserved as the pool's "free slot"
        // sentinel (see `PendingSend.send_id` comment).
        next_send_id: u32 = 1,

        // Pending piece reads: async disk reads for seed piece serving.
        pending_reads: std.ArrayList(PendingPieceRead),
        /// Requests for a piece that is being read already.
        read_followers: std.ArrayList(ReadFollower) = .empty,
        next_seed_read_id: u32 = 1,

        // Piece read cache for seed mode (avoid re-reading from disk per block)
        seed_cache: seed_handler.SeedPieceCache = .{},

        // Huge page piece cache buffer pool (optional, configured at init time).
        // When allocated, piece read buffers are served from this pool instead
        // of the general-purpose allocator. Reduces TLB pressure for large torrents.
        huge_page_cache: ?HugePageCache = null,
        piece_buffer_pool: PieceBufferPool = .{},
        download_pool: dp_mod.DownloadPool = .{},
        download_budget: @import("transfer_memory.zig").DownloadBudget = .{},
        vectored_send_pool: VectoredSendPool = .{},
        message_buffers: bp.MessageBufferPool = .{},

        // Queued piece block responses (batched per tick, flushed after CQE dispatch)
        // Each holds a reference to its piece buffer.
        queued_responses: std.ArrayList(QueuedBlockResponse),

        // Connection limits. Those of metadata fetches count too, but a fetch that has
        // none may always open one.
        max_connections: u32 = 500,
        max_peers_per_torrent: u32 = 100,
        max_half_open: u32 = 50,
        peer_connect_timeout_ns: u64 = peer_handler.default_peer_connect_timeout_ns,
        half_open_count: u32 = 0,
        has_stalled_sends: bool = false,

        // Re-announce result handoff: daemon tracker sessions enqueue
        // per-torrent peer results here; the event loop drains them on tick.
        announce_results: std.ArrayList(AnnounceResult),
        announce_mutex: sync.Mutex = .{},

        /// Torrents whose session needs a step before the next periodic scan,
        /// such as after a disk failure or the final piece. The main loop is
        /// empty, and checking it costs one length read.
        urgent_torrents: std.ArrayList(TorrentId) = .empty,

        // Global rate limiter (applies across all torrents, 0 = unlimited)
        global_rate_limiter: RateLimiter = RateLimiter.initComptime(0, 0),
        /// The place in `active_peer_slots` of the peer that is asked next when
        /// a speed limit ends.
        refill_turn: usize = 0,
        /// Some peer has `waiting_requests`.
        requests_wait: bool = false,
        /// The place in `active_peer_slots` of the peer that is served next.
        upload_turn: usize = 0,

        // Peer banning: shared ban list (owned by SessionManager, shared with API handlers)
        ban_list: ?*BanList = null,
        // Atomic flag set by API handlers when bans change; checked in tick()
        ban_list_dirty: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        /// Bans that varuna decided on itself. The session manager saves them.
        unsaved_bans: std.ArrayList(UnsavedBan) = .empty,

        // Smart Ban: per-block SHA-1 attribution for detecting peers that send
        // corrupt data without false-positive-banning other peers on the same piece.
        // Populated at piece completion, consumed at hash result processing.
        smart_ban: ?*SmartBan = null,

        // Background hasher for SHA verification (off event loop thread)
        last_unchoke_recalc: i64 = 0,
        last_optimistic_unchoke: i64 = 0,
        hasher: ?*Hasher = null,
        start_workers: ?*StartWorkers = null,
        hash_result_swap: std.ArrayList(Hasher.Result) = std.ArrayList(Hasher.Result).empty,
        data_files: @import("data_files.zig").Pool(IO) = .{},
        disk_ops: disk_io.DiskOpOf(Self).Pool = .{},
        /// Existing disk operations whose physical completion deadline passed.
        disk_watchdog: disk_deadline.WatchdogOf(IO) = .{},
        /// Fixed-state adaptive per-domain disk scheduler (no work queue/buffers).
        disk_scheduler: disk_scheduler.Scheduler = .{},
        /// Recent `DiskIoTimeout` origins on multi-device pools. One timeout
        /// stops only its source; a second distinct source within 120 s
        /// confirms the whole pool is wedged and stops its siblings.
        timeout_confirmations: [disk_failure.timeout_confirm_slots]disk_failure.TimeoutConfirmation = @splat(.{}),
        timeout_confirmation_next: usize = 0,
        /// Active async BEP 52 Merkle file-hash readers.
        merkle_readers: std.ArrayList(*hash_messages.MerkleReadJob(Self)) = .empty,
        next_merkle_job_id: u64 = 1,
        /// Combined `chunk_buf` + `hashes` bytes currently owned by active Merkle readers.
        merkle_reader_bytes: usize = 0,
        /// Byte budget for concurrent Merkle readers (overridable in tests).
        merkle_reader_bytes_limit: usize = hash_messages.max_merkle_reader_bytes,
        /// Jobs that read files of a torrent, which may be gone by now.
        merkle_jobs_running: u32 = 0,
        hashes_asked_at: i64 = 0,

        // Async piece recheck state machines (multiple rechecks can run in parallel)
        /// In the order in which they get to read.
        rechecks: std.ArrayList(*AsyncRecheck) = std.ArrayList(*AsyncRecheck).empty,
        recheck_budget: recheck_mod.Budget = .{},
        /// Round-robin starting point so rechecks on one domain share grants.
        recheck_fill_cursor: usize = 0,

        /// Running BEP 9 metadata fetches, at most one per magnet link.
        metadata_fetches: std.ArrayList(*AsyncMetadataFetch) = .empty,

        /// Gets the peers that the DHT finds for a torrent that is not in this
        /// event loop yet, which is a magnet link without metadata.
        magnet_peers: ?MagnetPeers = null,

        // BEP 19: web seed download slots
        web_seed_slots: [web_seed_handler.max_web_seed_slots]web_seed_handler.WebSeedSlot =
            @as([web_seed_handler.max_web_seed_slots]web_seed_handler.WebSeedSlot, @splat(.{})),
        /// Maximum bytes per web seed HTTP Range request (batches multiple pieces).
        web_seed_max_request_bytes: u32 = 16 * 1024 * 1024,

        // Compact list of peer slots that are idle (active, unchoked, have
        // availability, and need a piece assignment).  Avoids scanning all
        // max_peers slots every tick in tryAssignPieces.
        idle_peers: std.ArrayList(u16),
        active_peer_slots: std.ArrayList(u16),
        /// How often each peer slot was given up. Work that outlives a peer keeps
        /// the number, so that it is not charged to the next peer in the slot.
        slot_generations: [max_peers]u16 = @splat(0),

        // Multi-source piece assembly: shared per-piece download state.
        // Key = (torrent_id, piece_index), Value = heap-allocated DownloadingPiece.
        downloading_pieces: DownloadingPieceMap = .empty,
        /// Peers may wait for work although their piece has some, see
        /// `peer_policy.refillWaitingPeers`.
        refill_needed: bool = false,

        // ── Periodic durability sync ──────────────────────────
        // Interval (ms) between periodic `submitTorrentSync` sweeps for
        // every torrent with `dirty_writes_since_sync > 0`. 30 s matches
        // the OS dirty-writeback default (`vm.dirty_expire_centisecs` =
        // 3000 by default on Linux) — close enough that we're not adding
        // material write amplification, but tight enough that a
        // SIGKILL'd daemon loses at most ~30 s of pending pieces from
        // pagecache rather than relying on the OS's eventual writeback.
        sync_timer_interval_ms: u64 = 30_000,
        sync_timer_armed: bool = false,
        /// Sync sweeps in flight, including those of removed torrents.
        syncs_in_flight: u32 = 0,
        next_recheck_id: u32 = 1,
        /// Rechecks not yet freed, including cancelled ones that still read.
        open_rechecks: u32 = 0,
        /// Destroyed rechecks that still have physical reads in flight.
        ending_rechecks: std.ArrayList(*AsyncRecheck) = .empty,
        /// Destroyed rechecks that could not be recorded in `ending_rechecks`.
        /// While non-zero, store retirement fails closed.
        untracked_ending_rechecks: usize = 0,
        /// Torrents with an in-flight periodic `submitTorrentSync` sweep.
        syncing_torrents: std.ArrayList(TorrentId) = .empty,
        /// Files of removed torrents, see `closeStore`.
        retired_stores: std.ArrayList(PieceStore) = .empty,
        file_space: file_space_mod.Queue = .{},
        /// See `startLastSync`.
        last_syncs: std.ArrayList(*LastSync) = .empty,

        // ── Lifecycle ──────────────────────────────────────────

        /// Create a bare event loop with no initial torrent (for daemon mode).
        ///
        /// Constructs the backend-selected `RealIO` via
        /// `backend.initEventLoop`, which dispatches on `-Dio=`. Under
        /// the default `-Dio=io_uring` this preserves the historical
        /// 256-entry ring + COOP_TASKRUN/SINGLE_ISSUER flags. SimIO-
        /// backed callers (sim tests) bypass this path entirely via
        /// `initBareWithIO`, passing a SimIO instance configured with
        /// the test's socket pool capacity.
        pub fn initBare(allocator: std.mem.Allocator, hasher_threads: u32) !@This() {
            const io = try backend.initEventLoopFor(IO, allocator);
            return initBareWithIO(allocator, io, hasher_threads);
        }

        /// Like `initBare`, but peer and tracked-send slots become resident only
        /// when first used. The daemon uses this: most daemons have few peers,
        /// and initializing thousands of idle slots costs many MiB of RSS.
        pub fn initBareLazy(allocator: std.mem.Allocator, hasher_threads: u32) !@This() {
            const io = try backend.initEventLoopFor(IO, allocator);
            return initBareWithIOLazy(allocator, io, hasher_threads);
        }

        pub fn initBareWithIOLazy(allocator: std.mem.Allocator, io: IO, hasher_threads: u32) !@This() {
            return initBareWithIOCapacityInternal(allocator, io, hasher_threads, max_peers, false);
        }

        /// Create a bare event loop with a pre-built IO backend instance.
        /// The caller is responsible for constructing the IO appropriate
        /// for the instantiation: `RealIO.init(...)` for the daemon path
        /// or `SimIO.init(allocator, .{...})` for sim tests. The event loop
        /// owns it after this, also if this fails.
        pub fn initBareWithIO(allocator: std.mem.Allocator, io: IO, hasher_threads: u32) !@This() {
            return initBareWithIOCapacity(allocator, io, hasher_threads, max_peers);
        }

        /// Like `initBareWithIO`, but with room for only `peer_capacity` peers.
        /// Tests that create a fresh event loop per case can keep the peer
        /// arrays and send pools small. `peer_capacity` must be in `1..max_peers`.
        pub fn initBareWithIOCapacity(
            allocator: std.mem.Allocator,
            io: IO,
            hasher_threads: u32,
            peer_capacity: usize,
        ) !@This() {
            return initBareWithIOCapacityInternal(allocator, io, hasher_threads, peer_capacity, true);
        }

        fn initBareWithIOCapacityInternal(
            allocator: std.mem.Allocator,
            io: IO,
            hasher_threads: u32,
            peer_capacity: usize,
            eager_peers: bool,
        ) !@This() {
            std.debug.assert(peer_capacity > 0 and peer_capacity <= max_peers);
            var owned_io = io;
            errdefer owned_io.deinit();
            const peers = try allocator.alloc(Peer, peer_capacity);
            errdefer allocator.free(peers);
            const peer_times = try allocator.alloc(types.PeerTimes, peer_capacity);
            errdefer allocator.free(peer_times);
            if (eager_peers) {
                @memset(peers, Peer{});
                @memset(peer_times, .{});
            }

            var torrents = try std.ArrayList(?TorrentContext).initCapacity(allocator, default_torrent_capacity);
            errdefer torrents.deinit(allocator);
            var active_torrent_ids = try std.ArrayList(TorrentId).initCapacity(allocator, default_torrent_capacity);
            errdefer active_torrent_ids.deinit(allocator);
            var queued_responses = try std.ArrayList(QueuedBlockResponse).initCapacity(allocator, 256);
            errdefer queued_responses.deinit(allocator);
            // Pool capacity: peer_capacity * worst-case in-flight tracked
            // sends per peer (4 — pipeline refill + keepalive + piece response
            // + extension handshake leeway). Sized once at init; if the pool
            // exhausts under abnormal load, callers see error.OutOfMemory and
            // the daemon retries on the next refill cycle.
            var pending_send_pool = try PendingSendPool.init(allocator, @intCast(peer_capacity * 4));
            errdefer pending_send_pool.deinit(allocator);
            var small_send_pool = try SmallSendPool.init(allocator, peer_capacity * 2, small_send_capacity);
            errdefer small_send_pool.deinit(allocator);

            // Last, because its threads run from here on.
            const hasher = if (hasher_threads > 0)
                Hasher.realInit(allocator, hasher_threads) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => null,
                }
            else
                null;

            return .{
                .io = owned_io,
                .allocator = allocator,
                .peers = peers,
                .peer_times = peer_times,
                .peer_initialized = if (eager_peers) peer_capacity else 0,
                .random = Random.realRandom(),
                .torrents = torrents,
                .free_torrent_ids = std.ArrayList(TorrentId).empty,
                .active_torrent_ids = active_torrent_ids,
                .torrents_with_peers = std.ArrayList(TorrentId).empty,
                .info_hash_to_torrent = std.AutoHashMap([20]u8, TorrentId).init(allocator),
                .mse_req2_to_hash = std.AutoHashMap([20]u8, [20]u8).init(allocator),
                .pending_writes = .empty,
                .pending_write_lookup = .empty,
                .pending_sends = std.ArrayList(*PendingSend).empty,
                .pending_send_pool = pending_send_pool,
                .small_send_pool = small_send_pool,
                .pending_reads = std.ArrayList(PendingPieceRead).empty,
                .queued_responses = queued_responses,
                .announce_results = std.ArrayList(AnnounceResult).empty,
                .idle_peers = std.ArrayList(u16).empty,
                .active_peer_slots = std.ArrayList(u16).empty,
                .hasher = hasher,
            };
        }

        /// The threads that load torrents and open their files.
        pub fn getStartWorkers(self: *Self) !*StartWorkers {
            if (self.start_workers == null) self.start_workers = try StartWorkers.create(self.allocator, self.data_files.start_workers);
            return self.start_workers.?;
        }

        /// Create a signalfd for SIGINT/SIGTERM and arm a one-shot
        /// `io.poll(POLL_IN)` against it. When a signal arrives, the
        /// completion fires and `signalPollComplete` decides between graceful
        /// drain and immediate shutdown.
        pub fn installSignalFd(self: *Self) !void {
            const signal = @import("signal.zig");
            const fd = try signal.createSignalFd();
            self.signal_fd = fd;
            self.signal_pending = true;
            errdefer self.signal_pending = false;
            try self.io.poll(
                .{ .fd = fd, .events = posix.POLL.IN },
                &self.signal_completion,
                self,
                signalPollComplete,
            );
        }

        /// Start one shutdown budget. Repeated requests cannot extend it.
        /// Reserve up to 10 seconds for final persistence and I/O teardown.
        pub fn startDraining(self: *Self, timeout_s: u32) void {
            if (timeout_s == 0) {
                log.info("immediate shutdown requested", .{});
                if (self.draining) {
                    self.shutdownDeadlineExpired();
                    return;
                }
                self.draining = true;
                self.running = false;
                @import("signal.zig").requestShutdown();
                // Let an API shutdown reply leave the socket, then cap the
                // remaining cleanup rather than waiting on I/O forever.
                self.shutdown_deadline_ms = self.clock.monotonicMs() + std.time.ms_per_s;
                self.shutdown_deadline_pending = true;
                self.io.timeout(.{ .ns = std.time.ns_per_s }, &self.shutdown_deadline_completion, self, shutdownDeadlineComplete) catch {
                    self.shutdown_deadline_pending = false;
                    self.shutdownDeadlineExpired();
                };
                return;
            }
            if (self.draining) return;
            const goodbye_patience_s = 3;
            const reserve_s: u32 = @min(10, @max(1, timeout_s / 3));
            log.info("shutdown deadline armed", .{ .total_s = timeout_s, .transfer_drain_s = timeout_s -| reserve_s });
            self.draining = true;
            self.drain_deadline = self.clock.now() + @as(i64, timeout_s -| reserve_s);
            self.goodbye_deadline = self.clock.now() + goodbye_patience_s;
            self.shutdown_deadline_ms = self.clock.monotonicMs() +| @as(i64, timeout_s) * std.time.ms_per_s;
            self.shutdown_deadline_pending = true;
            self.io.timeout(.{ .ns = @as(u64, timeout_s) * std.time.ns_per_s }, &self.shutdown_deadline_completion, self, shutdownDeadlineComplete) catch {
                self.shutdown_deadline_pending = false;
                self.shutdownDeadlineExpired();
            };
        }

        fn shutdownDeadlineComplete(
            userdata: ?*anyopaque,
            _: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *Self = @ptrCast(@alignCast(userdata.?));
            self.shutdown_deadline_pending = false;
            result.timeout catch |err| {
                if (err == error.OperationCanceled) return .disarm;
            };
            self.shutdownDeadlineExpired();
            return .disarm;
        }

        fn shutdownDeadlineExpired(self: *Self) void {
            self.shutdown_deadline_expired = true;
            // The simulator and unit tests inspect the deadline instead of
            // ending the test runner. Production must leave before freeing
            // buffers that a stalled backend may still own.
            if (comptime @import("builtin").is_test or IO == @import("sim_io.zig").SimIO) {
                self.running = false;
                @import("signal.zig").requestShutdown();
            } else {
                std.process.exit(0);
            }
        }

        fn checkShutdownDeadline(self: *Self) void {
            if (self.shutdown_deadline_ms) |deadline| {
                if (self.clock.monotonicMs() >= deadline and !self.shutdown_deadline_expired) self.shutdownDeadlineExpired();
            }
        }

        fn shutdownDeadlineCancelComplete(
            userdata: ?*anyopaque,
            _: *io_interface.Completion,
            _: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *Self = @ptrCast(@alignCast(userdata.?));
            self.shutdown_deadline_cancel_pending = false;
            return .disarm;
        }

        fn retireShutdownDeadline(self: *Self) void {
            self.checkShutdownDeadline();
            if (self.shutdown_deadline_pending) {
                self.shutdown_deadline_cancel_pending = true;
                self.io.cancel(.{ .target = &self.shutdown_deadline_completion }, &self.shutdown_deadline_cancel_completion, self, shutdownDeadlineCancelComplete) catch
                    @panic("cannot cancel shutdown deadline before freeing event loop");
            }
            while (self.shutdown_deadline_pending or self.shutdown_deadline_cancel_pending) {
                self.io.tick(1) catch @panic("cannot retire shutdown deadline before freeing event loop");
                self.checkShutdownDeadline();
            }
        }

        /// Callback for `signal_completion`. Fires when the kernel posts a
        /// readable signalfd. First fire enters graceful drain (or immediate
        /// shutdown if `shutdown_timeout == 0`); a second fire while draining
        /// forces immediate exit. Re-arms after the first fire so the second
        /// signal is caught.
        fn signalPollComplete(
            userdata: ?*anyopaque,
            _: *io_interface.Completion,
            _: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *Self = @ptrCast(@alignCast(userdata.?));
            const signal = @import("signal.zig");
            self.signal_pending = false;
            if (self.signal_fd < 0) return .disarm; // closed by `deinit`
            signal.consume(self.signal_fd);
            if (self.draining) {
                log.info("second shutdown signal received, forcing immediate exit", .{});
                self.running = false;
                signal.requestShutdown();
                if (comptime !@import("builtin").is_test and IO != @import("sim_io.zig").SimIO) std.process.exit(0);
                return .disarm;
            }
            if (self.shutdown_timeout == 0) {
                log.info("shutdown signal received via signalfd", .{});
                self.startDraining(0);
                return .disarm;
            }
            log.info("shutting down gracefully, draining in-flight transfers", .{});
            self.startDraining(self.shutdown_timeout);
            // Re-arm so a second signal during drain forces immediate exit.
            self.signal_pending = true;
            return .rearm;
        }

        pub fn init(
            allocator: std.mem.Allocator,
            session: *const session_mod.Session,
            piece_tracker: *PieceTracker,
            shared_fds: []const posix.fd_t,
            peer_id: [20]u8,
            hasher_threads: u32,
        ) !Self {
            var el = try initBare(allocator, hasher_threads);
            errdefer el.deinit();

            const tid = try el.addTorrent(session, piece_tracker, shared_fds, peer_id);
            std.debug.assert(tid == 0);

            return el;
        }

        pub fn deinit(self: *Self) void {
            self.checkShutdownDeadline();
            defer if (self.proxy) |proxy| if (proxy.trust) |trust| trust.deinit();
            defer if (self.owned_bind_device) |device| self.allocator.free(device);
            // Mark draining at deinit start. The signal-handler graceful-
            // shutdown path already sets this; tests and crash paths
            // calling deinit directly didn't, which left the picker
            // thinking new work was acceptable.
            self.draining = true;
            // Its owner has freed it already, and datagrams still arrive below.
            self.dht_engine = null;
            // `peer_policy.completePieceDownload` submits no hash from here on.
            self.is_deiniting = true;
            // A pending recheck or Merkle read may complete in any shutdown tick.
            // Stop callbacks from submitting new work through the hasher below.
            self.cancelAllRechecks();
            if (self.start_workers) |workers| workers.destroy();
            self.start_workers = null;
            hash_messages.cancelAll(self);

            // ── Phase -1: Drain hasher → pending_writes ──────────────
            // Before tearing down the hasher, give any verified piece
            // results a chance to land on disk. The graceful-shutdown
            // path drains via the daemon's main loop, but tests and
            // crash paths call deinit directly with hasher.completed_results
            // potentially holding valid bufs whose disk writes haven't
            // been kicked off yet. Run a bounded drain loop:
            //   tick → processHashResults pulls completed_results into
            //   pending_writes → tick fires the writes → repeat.
            // hasher.deinit defensively frees any leftover completed_results
            // bufs (see hasher.deinit) so even if the drain is incomplete
            // we don't leak; it just means some verified data may be lost.
            if (self.hasher) |h| {
                var drain_rounds: u32 = 0;
                while ((h.hasPendingWork() or self.pending_writes.count() > 0) and
                    drain_rounds < 100) : (drain_rounds += 1)
                {
                    self.io.tick(0) catch break;
                    peer_policy.processHashResults(self);
                    hash_messages.takeResults(self);
                    self.io.tick(0) catch break;
                }
                hash_messages.abandonJobs(self);
                h.deinit();
                self.allocator.destroy(h);
                seed_handler.dropChecks(self);
                // Null the pointer so any post-destroy submitVerify
                // attempt (residual CQEs in Phase 2 drainRemainingCqes)
                // hits the `self.hasher == null` guard in
                // completePieceDownload rather than UAFing on freed
                // memory.
                self.hasher = null;
            }

            // ── Phase 0: Flush pending disk writes ────────────────────
            // Belt-and-braces: drain any pending_writes that the hasher
            // drain above queued. The drain loop already ticks them, but
            // this catches any still-in-flight on the legacy path.
            {
                var flush_rounds: u32 = 0;
                while (self.pending_writes.count() > 0 and flush_rounds < 100) : (flush_rounds += 1) {
                    self.io.tick(1) catch break;
                }
            }

            // ── Phase 0.5: Sync dirty torrents to disk ────────────────
            // After every pending write has landed (Phase -1 / Phase 0
            // drained them), submit one fsync sweep per torrent that
            // has un-fsync'd writes. Then tick until those fsyncs
            // complete. Without this the OS pagecache controls
            // durability: a SIGKILL or power loss seconds after
            // shutdown can lose recently-completed pieces. See
            // `submitTorrentSync` for the per-fd mechanics.
            {
                _ = self.submitShutdownSync();
                var sync_rounds: u32 = 0;
                while (self.anySyncInFlight() and sync_rounds < 100) : (sync_rounds += 1) {
                    self.io.tick(1) catch break;
                }
            }

            self.cancelAllMetadataFetches();
            self.resetAllUtpConnections();

            // ── Phase 1: Close all file descriptors ──────────────────
            // Close peer fds, listen fd, and UDP fd so the kernel cancels
            // pending io_uring operations that reference our buffers.
            // Do NOT free buffers yet -- the kernel may still be
            // completing cancelled SQEs that reference them.
            self.listen_fd = -1;
            if (self.accept_pending) self.cancelForShutdown(&self.accept_completion, &self.accept_cancel_completion);
            self.timer_callbacks.clearRetainingCapacity();
            if (self.timeout_pending) self.cancelForShutdown(&self.wake_timeout_completion, &self.shutdown_timer_cancels[0]);
            if (self.timer_pending) self.cancelForShutdown(&self.tick_timeout_completion, &self.shutdown_timer_cancels[1]);
            for (self.peerSlots(), 0..) |*peer, slot_index| {
                // A peer without a socket may wait for one, which is closed
                // when it comes. The kernel has a part of the peer until then.
                if (peer.fd < 0 and !peer.connect_pending) continue;
                const slot: u16 = @intCast(slot_index);
                self.abandonPendingSends(slot);
                const embedded_completions = peerEmbeddedCompletionCount(peer);
                if (embedded_completions > 0 and peer.state != .disconnecting) {
                    peer.state = .disconnecting;
                    peer.disconnecting_completions = embedded_completions;
                }
                if (peer.fd < 0) continue;
                const fd = peer.fd;
                peer.fd = -1;
                self.io.closeSocket(fd);
            }
            // Note: listen_fd is NOT closed here -- it is owned by the caller
            // (e.g. net.Server in client.zig) and will be closed by the caller's defer.
            // The descriptors are forgotten first, because callbacks can run
            // inside `closeSocket`.
            self.proxy_udp.stop(&self.io);
            if (self.udp_fd >= 0) {
                const fd = self.udp_fd;
                self.udp_fd = -1;
                self.io.closeSocket(fd);
            }
            if (self.signal_fd >= 0) {
                @import("signal.zig").releaseSignalFd();
                const fd = self.signal_fd;
                self.signal_fd = -1;
                self.io.closeSocket(fd);
            }

            // ── Phase 2: Drain the ring ──────────────────────────────
            // After closing fds, any in-flight SQEs will complete with
            // errors. Drain all remaining CQEs so the kernel is finished
            // touching our buffer memory before we free it.
            //
            // Null out external references first — stale CQEs from closed
            // fds may route to handlers for already-freed objects (e.g. DHT
            // engine freed by main() before this deinit runs).
            self.dht_engine = null;
            self.http_executor = null;
            self.udp_tracker_executor = null;
            if (!self.drainRemainingCqes()) {
                @panic("event loop shutdown cannot release in-flight I/O buffers safely");
            }

            web_seed_handler.deinit(self);

            for (self.retired_stores.items) |*s| self.freeStore(s);
            self.retired_stores.deinit(self.allocator);
            self.ending_rechecks.deinit(self.allocator);
            self.syncing_torrents.deinit(self.allocator);
            self.data_files.pump();
            while (self.data_files.changes != 0) self.io.tick(1) catch break;
            if (self.data_files.changes != 0) @panic("file pool still has I/O in flight during shutdown");
            // No producer threads remain. Finish while callback targets
            // are still alive and the backend can make progress.
            if (self.log_output) |out| out.finish(&self.io) catch {
                if (out.hasPendingOperations()) @panic("logging output still has I/O in flight during shutdown");
                out.failed = true;
            };
            self.data_files.deinit();
            self.disk_ops.deinit(self.allocator);
            self.download_pool.deinit(self.allocator);
            self.unsaved_bans.deinit(self.allocator);
            self.file_space.deinit(self.allocator);
            // One that is left here waits for an fsync that the kernel still
            // holds, so its memory must stay.
            self.last_syncs.deinit(self.allocator);

            // ── Phase 3: Free all buffers ────────────────────────────
            // Now that the kernel has completed all pending operations,
            // it is safe to free the buffers they referenced.
            // Free piece cache (only if not from huge page pool)
            self.seed_cache.dropAll(self);
            seed_handler.dropQueuedResponses(self);
            // Free huge page cache pool
            {
                var it = self.pending_writes.valueIterator();
                while (it.next()) |pending| {
                    pending.sched_charges.releaseAll(&self.disk_scheduler, .write, self.allocator);
                    self.allocator.free(pending.buf);
                }
            }
            self.pending_writes.deinit(self.allocator);
            self.pending_write_lookup.deinit(self.allocator);
            for (self.pending_sends.items) |ps| {
                self.releasePendingSend(ps);
            }
            self.pending_sends.deinit(self.allocator);
            self.pending_send_pool.deinit(self.allocator);
            self.vectored_send_pool.deinit(self.allocator);
            self.small_send_pool.deinit(self.allocator);
            for (self.pending_reads.items) |*pr| {
                pr.sched_charges.releaseAll(&self.disk_scheduler, pr.sched_lane, self.allocator);
                self.releasePieceBuffer(pr.piece_buffer);
            }
            self.pending_reads.deinit(self.allocator);
            self.read_followers.deinit(self.allocator);
            self.piece_buffer_pool.deinit(self.allocator);
            if (self.huge_page_cache) |*hpc| hpc.deinit();
            self.queued_responses.deinit(self.allocator);
            self.idle_peers.deinit(self.allocator);
            self.active_peer_slots.deinit(self.allocator);
            // Free any abandoned DownloadingPieces (partial downloads that never completed)
            {
                var dp_it = self.downloading_pieces.valueIterator();
                while (dp_it.next()) |dp_ptr| {
                    dp_mod.destroyDownloadingPieceFull(self.allocator, dp_ptr.*);
                }
                self.downloading_pieces.deinit(self.allocator);
            }
            self.torrents_with_peers.deinit(self.allocator);
            self.hash_result_swap.deinit(self.allocator);
            for (self.peerSlots()) |*peer| {
                // fd already closed in Phase 1; free remaining heap buffers
                if (peer.proxy_handshake) |handshake| self.allocator.destroy(handshake);
                if (peer.proxy_tls) |tunnel| tunnel.release();
                self.releaseBody(peer);
                // piece_buf/next_piece_buf: only free if NOT owned by a DownloadingPiece
                // (DownloadingPiece buffers are freed in the downloading_pieces cleanup above)
                if (peer.downloading_piece == null) {
                    if (peer.piece_buf) |buf| self.allocator.free(buf);
                }
                if (peer.next_downloading_piece == null) {
                    if (peer.next_piece_buf) |buf| self.allocator.free(buf);
                }
                for (peer.extra_prefetch_pieces) |slot| {
                    if (slot.downloading_piece == null) {
                        if (slot.buf) |buf| self.allocator.free(buf);
                    }
                }
                if (peer.availability) |*bf| bf.deinit(self.allocator);
                if (peer.pex_state) |ps| {
                    ps.deinit(self.allocator);
                    self.allocator.destroy(ps);
                }
                if (peer.mse_known_hashes) |hashes| self.allocator.free(hashes);
                peer.waiting_requests.deinit(self.allocator);
                // Free async MSE handshake state
                if (peer.mse_initiator) |mi| self.allocator.destroy(mi);
                if (peer.mse_responder) |mr| self.allocator.destroy(mr);
                peer.clearCrypto(self.allocator);
            }
            self.allocator.free(self.peer_times);
            self.allocator.free(self.peers);
            self.message_buffers.deinit(self.allocator);
            // Clean up torrent PEX state and web seed managers
            for (self.active_torrent_ids.items) |torrent_id| {
                if (self.getTorrentContext(torrent_id)) |tc| {
                    tc.piece_tracker = null; // it may be gone
                    hash_messages.forgetTorrent(self, tc);
                    if (tc.pex_state) |tps| {
                        tps.deinit(self.allocator);
                        self.allocator.destroy(tps);
                    }
                    if (tc.web_seed_manager) |wsm| {
                        wsm.deinit();
                        self.allocator.destroy(wsm);
                    }
                    tc.pending_resume_durability.deinit(self.allocator);
                    tc.pending_resume_gen = 0;
                    tc.durable_resume_pieces.deinit(self.allocator);
                    if (tc.super_seed) |ss| {
                        ss.deinit();
                        self.allocator.destroy(ss);
                    }
                    tc.new_pieces.deinit(self.allocator);
                    tc.peer_candidates.deinit(self.allocator);
                    tc.peer_slots.deinit(self.allocator);
                }
            }
            self.torrents.deinit(self.allocator);
            std.debug.assert(self.merkle_readers.items.len == 0);
            std.debug.assert(self.merkle_reader_bytes == 0);
            self.merkle_readers.deinit(self.allocator);
            self.free_torrent_ids.deinit(self.allocator);
            self.active_torrent_ids.deinit(self.allocator);
            self.dialing_torrents.deinit(self.allocator);
            self.web_seed_torrents.deinit(self.allocator);
            self.info_hash_to_torrent.deinit();
            self.mse_req2_to_hash.deinit();
            for (self.announce_results.items) |result| self.allocator.free(result.peers);
            self.announce_results.deinit(self.allocator);
            self.urgent_torrents.deinit(self.allocator);
            // Clean up uTP resources
            if (self.utp_manager) |mgr| mgr.release();
            self.utp_send_queue.deinit(self.allocator);
            self.timer_callbacks.deinit(self.allocator);

            // ── Phase 4: Tear down the ring ──────────────────────────
            self.retireShutdownDeadline();
            self.io.deinit();
        }

        pub fn attachUtpPeerOwner(self: *Self, utp_slot: u16, peer_slot: u16) void {
            if (utp_slot >= self.utp_peer_owners.len or peer_slot >= self.peer_initialized) return;
            self.utp_peer_owners[utp_slot] = .{
                .peer_slot = peer_slot,
                .peer_generation = self.slot_generations[peer_slot],
                .utp_generation = if (self.utp_manager) |mgr| mgr.generations[utp_slot] else 0,
                .occupied = true,
            };
        }

        pub fn detachUtpPeerOwner(self: *Self, utp_slot: u16, peer_slot: u16) void {
            if (utp_slot >= self.utp_peer_owners.len) return;
            const owner = &self.utp_peer_owners[utp_slot];
            if (!owner.occupied or owner.peer_slot != peer_slot) return;
            owner.* = .{};
        }

        pub fn clearAllUtpPeerOwners(self: *Self) void {
            self.utp_peer_owners = @splat(.{});
        }

        /// Tell the peers on uTP that we leave, before their socket is closed.
        fn resetAllUtpConnections(self: *Self) void {
            self.clearAllUtpPeerOwners();
            for (self.peerSlots()) |*peer| {
                if (peer.state == .free or peer.transport != .utp) continue;
                const utp_slot = peer.utp_slot orelse continue;
                peer.utp_slot = null;
                utp_handler.resetUtpConnection(self, utp_slot);
            }
            // The end of a send starts the next one in the queue.
            var rounds: u32 = 0;
            while (self.utp_send_inflight > 0 and rounds < 1000) : (rounds += 1) {
                self.io.tick(1) catch break;
            }
        }

        /// Drain pending CQEs from the io_interface ring after fds are closed.
        /// Used during deinit to ensure the kernel has finished touching any
        /// buffers we're about to free.
        fn drainRemainingCqes(self: *Self) bool {
            var drain_rounds: u32 = 0;
            // Every operation was ended, so this comes to an end. The limit is
            // only there to report a bug instead of hanging.
            while (drain_rounds < 100_000 and self.pendingBufferOperations() > 0) : (drain_rounds += 1) {
                self.data_files.pump();
                self.io.tick(1) catch break;
            }
            // Best-effort non-blocking sweep.
            drain_rounds = 0;
            while (drain_rounds < 32) : (drain_rounds += 1) {
                self.io.tick(0) catch break;
            }

            if (self.pendingBufferOperations() > 0) {
                log.warn("event loop shutdown left operations in flight", .{
                    .writes = self.pending_writes.count(),
                    .sends = self.pending_sends.items.len,
                    .reads = self.pending_reads.items.len,
                    .buffer_operations = self.pendingBufferOperations(),
                });
                return false;
            }
            return true;
        }

        fn pendingBufferOperations(self: *const Self) usize {
            var count = self.pending_writes.count() + self.pending_sends.items.len + self.pending_reads.items.len;
            count += self.utp_recv_active + self.utp_send_inflight + self.data_files.changes;
            count += self.disk_watchdog.pendingOps();
            count += @intFromBool(self.proxy_udp.busy());
            count += self.shutdown_cancels + self.ending_fetches + self.open_rechecks + self.syncs_in_flight + self.merkle_jobs_running;
            for ([_]bool{ self.file_space.current != null, self.timeout_pending, self.timer_pending, self.accept_pending, self.signal_pending }) |pending| {
                count += @intFromBool(pending);
            }
            for (self.peerSlotsConst()) |*peer| count += peerEmbeddedCompletionCount(peer);
            return count;
        }

        fn cancelForShutdown(self: *Self, target: *io_interface.Completion, c: *io_interface.Completion) void {
            self.shutdown_cancels += 1;
            self.io.cancel(.{ .target = target }, c, self, shutdownCancelComplete) catch {
                self.shutdown_cancels -= 1;
            };
        }

        fn shutdownCancelComplete(
            userdata: ?*anyopaque,
            _: *io_interface.Completion,
            _: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *Self = @ptrCast(@alignCast(userdata.?));
            self.shutdown_cancels -= 1;
            return .disarm;
        }

        // ── Torrent management ─────────────────────────────────

        /// Add a new torrent context to the event loop. Returns torrent_id.
        pub fn addTorrent(
            self: *Self,
            session: *const session_mod.Session,
            piece_tracker: *PieceTracker,
            shared_fds: []const posix.fd_t,
            peer_id: [20]u8,
        ) !TorrentId {
            return self.addTorrentWithKey(session, piece_tracker, shared_fds, &.{}, peer_id, null, false);
        }

        /// Add a new torrent context with a tracker key. Returns torrent_id.
        pub fn addTorrentWithKey(
            self: *Self,
            session: *const session_mod.Session,
            piece_tracker: *PieceTracker,
            shared_fds: []const posix.fd_t,
            shared_file_devices: []const ?disk_failure.StorageDevice,
            peer_id: [20]u8,
            tracker_key: ?[8]u8,
            is_private: bool,
        ) !TorrentId {
            // BEP 52: derive truncated v2 info-hash for handshake matching
            const v2_hash: ?[20]u8 = if (session.metainfo.info_hash_v2) |full_v2| blk: {
                var truncated: [20]u8 = undefined;
                @memcpy(&truncated, full_v2[0..20]);
                break :blk truncated;
            } else null;

            return self.addTorrentContext(.{
                .session = session,
                .piece_tracker = piece_tracker,
                .shared_fds = shared_fds,
                .shared_file_devices = shared_file_devices,
                .info_hash = session.metainfo.info_hash,
                .peer_id = peer_id,
                .tracker_key = tracker_key,
                .is_private = is_private,
                .info_hash_v2 = v2_hash,
            });
        }

        pub fn addTorrentContext(self: *Self, tc: TorrentContext) !TorrentId {
            const torrent_id = self.free_torrent_ids.pop() orelse blk: {
                const index = std.math.cast(types.TorrentIndex, self.torrents.items.len) orelse
                    return error.TooManyTorrents;
                try self.torrents.append(self.allocator, null);
                break :blk index;
            };
            errdefer self.free_torrent_ids.append(self.allocator, torrent_id) catch {};

            const entry = &self.torrents.items[torrentIndex(torrent_id)];
            entry.* = tc;
            entry.*.?.id = torrent_id;
            self.next_torrent_context_epoch +%= 1;
            if (self.next_torrent_context_epoch == 0) self.next_torrent_context_epoch = 1;
            entry.*.?.context_epoch = self.next_torrent_context_epoch;
            errdefer entry.* = null;

            try self.registerTorrentHashes(torrent_id, tc.info_hash, tc.info_hash_v2);
            errdefer self.unregisterTorrentHashes(tc.info_hash, tc.info_hash_v2);

            try hash_messages.addTorrent(self, &entry.*.?);
            errdefer hash_messages.forgetTorrent(self, &entry.*.?);

            try self.active_torrent_ids.append(self.allocator, torrent_id);
            self.torrent_count += 1;
            return torrent_id;
        }

        fn torrentIndex(torrent_id: TorrentId) types.TorrentIndex {
            return @truncate(torrent_id);
        }

        /// Wire the data file pool to this loop's watchdog. Called lazily from
        /// methods using a valid `self` address (the loop is returned by value).
        pub fn wireDiskWatchdog(self: *Self) void {
            self.data_files.watchdog = &self.disk_watchdog;
            self.data_files.clock = &self.clock;
            self.data_files.device_timeout_context = self;
            self.data_files.on_device_timeout = dataFilesDeviceTimeout;
            self.disk_watchdog.scheduler = &self.disk_scheduler;
            self.disk_watchdog.clock = &self.clock;
        }

        fn dataFilesDeviceTimeout(context: ?*anyopaque, device: disk_failure.StorageDevice, key: posix.fd_t, owner_torrent_id: ?u32) void {
            const self: *Self = @ptrCast(@alignCast(context.?));
            const failure: disk_failure.Failure = .{
                .operation = .sync,
                .err = error.DiskIoTimeout,
            };
            var origin_tid: ?TorrentId = null;
            var origin_file: ?u32 = null;
            find_owner: for (self.active_torrent_ids.items) |tid| {
                const tc = self.getTorrentContext(tid) orelse continue;
                for (tc.shared_fds, 0..) |fd, index| {
                    if (fd != key) continue;
                    origin_tid = tid;
                    origin_file = std.math.cast(u32, index);
                    break :find_owner;
                }
            }
            if (origin_tid) |tid| {
                disk_io.failTorrent(self, tid, .{
                    .operation = .sync,
                    .err = error.DiskIoTimeout,
                    .file_index = origin_file,
                });
            } else if (owner_torrent_id) |owner| {
                // Every detached file of one torrent shares its owner key.
                disk_io.failDeviceFrom(self, device, failure, null, @as(u64, owner));
            } else {
                disk_io.failDeviceFrom(self, device, failure, null, disk_io.evictionTimeoutSourceKey(key));
            }
        }

        /// Close the files of a torrent that was removed from the event loop. An
        /// op that is prepared but has not reached the kernel names its file
        /// only by fd, and would hit another file that got the same number. So
        /// the files stay open until no op of that torrent is left.
        pub fn closeStore(self: *Self, store: PieceStore) void {
            var s = store;
            if (!self.storeHasPendingDiskOps(&s)) return self.freeStore(&s);
            self.retired_stores.append(self.allocator, s) catch {
                // The kernel can still be using these descriptors.
                log.err("could not retain storage for outstanding I/O", .{});
            };
        }

        fn freeStore(self: *Self, s: *PieceStore) void {
            self.data_files.retire(s.pool_keys);
            s.deinit();
        }

        fn closeRetiredStores(self: *Self) void {
            if (self.retired_stores.items.len == 0) return;
            var i: usize = 0;
            while (i < self.retired_stores.items.len) {
                if (self.storeHasPendingDiskOps(&self.retired_stores.items[i])) {
                    i += 1;
                    continue;
                }
                var s = self.retired_stores.swapRemove(i);
                self.freeStore(&s);
            }
        }

        fn storeHasPendingDiskOps(self: *Self, store: *const PieceStore) bool {
            if (self.untracked_ending_rechecks > 0) return true;
            if (store.pool_keys.len > 0 and self.data_files.hasPendingOpsFor(store.pool_keys)) return true;
            if (store.owner_torrent_id) |tid| {
                var writes = self.pending_writes.valueIterator();
                while (writes.next()) |w| if (w.torrent_id == tid) return true;
                for (self.pending_reads.items) |r| if (r.torrent_id == tid) return true;
                if (self.file_space.current) |file| if (file.torrent_id == tid) return true;
                for (self.syncing_torrents.items) |sync_tid| if (sync_tid == tid) return true;
                for (self.last_syncs.items) |last| if (last.torrent_id == tid) return true;
                for (self.merkle_readers.items) |reader| if (reader.torrent_id == tid) return true;
            }
            for (self.rechecks.items) |recheck| if (recheck.session == store.session) return true;
            for (self.ending_rechecks.items) |recheck| if (recheck.session == store.session) return true;
            return false;
        }

        /// Whether a piece of this torrent is on its way to the disk.
        pub fn isWriting(self: *Self, torrent_id: TorrentId) bool {
            var writes = self.pending_writes.valueIterator();
            while (writes.next()) |write| if (write.torrent_id == torrent_id) return true;
            return false;
        }

        /// A detached torrent can still have writes, allocations or a last sync
        /// in flight. A move must wait for these before inspecting or copying it.
        pub fn hasFileChangesInFlight(self: *Self, torrent_id: TorrentId) bool {
            if (self.file_space.current) |file| if (file.torrent_id == torrent_id) return true;
            for (self.last_syncs.items) |last| if (last.torrent_id == torrent_id) return true;
            return self.isWriting(torrent_id);
        }

        /// Check whether peer discovery (DHT, PEX, LSD) is allowed for a torrent.
        /// Private torrents MUST only use tracker-provided peers.
        pub fn isPeerDiscoveryAllowed(self: *Self, torrent_id: TorrentId) bool {
            if (self.getTorrentContext(torrent_id)) |tc| {
                return !tc.is_private;
            }
            return true;
        }

        /// Set the complete_pieces bitfield for a torrent (enables seed mode).
        pub fn setTorrentCompletePieces(self: *Self, torrent_id: TorrentId, cp: *const Bitfield) void {
            if (self.getTorrentContext(torrent_id)) |tc| {
                tc.complete_pieces = cp;
            }
            // Also set global complete_pieces for backwards compatibility with standalone mode
            self.complete_pieces = cp;
        }

        /// Ask the session manager to step this torrent on its next pass,
        /// without waiting for the periodic scan of all sessions.
        pub fn noteSessionAttention(self: *Self, torrent_id: TorrentId) void {
            self.urgent_torrents.append(self.allocator, torrent_id) catch {};
        }

        /// See `UncheckedPieces`. The caller keeps them until it sets another
        /// value or removes the torrent.
        pub fn setUncheckedPieces(self: *Self, torrent_id: TorrentId, unchecked: ?*UncheckedPieces) void {
            if (self.getTorrentContext(torrent_id)) |tc| tc.unchecked = unchecked;
        }

        /// Ensure the event loop is accepting inbound connections.
        /// Safe to call multiple times -- only sets up accepting once.
        pub fn ensureAccepting(self: *Self, listen_fd: posix.fd_t) !void {
            if (self.listen_fd >= 0) return;
            self.listen_fd = listen_fd;
            try self.submitAccept();
        }

        /// Count the number of active peers for a specific torrent.
        pub fn peerCountForTorrent(self: *const Self, torrent_id: TorrentId) u16 {
            const tc = self.getTorrentContextConst(torrent_id) orelse return 0;
            return @intCast(@min(tc.peer_slots.items.len, std.math.maxInt(u16)));
        }

        /// Connected seeds and leechers, as qBittorrent's `num_seeds`,
        /// `num_leechs` and properties `seeds`/`peers` report them. A peer is a
        /// seed when it has every piece (or says it is upload-only).
        pub fn connectedSeedCounts(self: *const Self, torrent_id: TorrentId) SeedCounts {
            const tc = self.getTorrentContextConst(torrent_id) orelse return .{};
            var counts: SeedCounts = .{};
            for (tc.peer_slots.items) |slot| {
                const peer = &self.peers[slot];
                if (peer.state == .free or peer.state == .connecting or peer.state == .disconnecting) continue;
                const is_seed = if (peer.availability) |bf|
                    bf.piece_count > 0 and bf.count >= bf.piece_count
                else
                    false;
                if (is_seed or peer.upload_only) {
                    counts.seeds +|= 1;
                } else {
                    counts.leechers +|= 1;
                }
            }
            return counts;
        }

        /// Count peers that have moved past the half-open connection phase.
        /// Half-open slots are limited separately by `max_half_open`; counting
        /// them against the per-torrent connected-peer cap makes uTP swarms
        /// under-connect when many SYNs are in flight.
        pub fn establishedPeerCountForTorrent(self: *const Self, torrent_id: TorrentId) u16 {
            const tc = self.getTorrentContextConst(torrent_id) orelse return 0;
            var count: u16 = 0;
            for (tc.peer_slots.items) |slot| {
                const peer = &self.peers[slot];
                if (peer.state == .free or peer.state == .connecting or peer.state == .disconnecting) continue;
                count += 1;
            }
            return count;
        }

        pub fn hasRoomForConnection(self: *const Self) bool {
            var count = self.peer_count;
            for (self.metadata_fetches.items) |fetch| count += fetch.active_slots;
            return count < self.max_connections;
        }

        pub fn hasRoomForHalfOpen(self: *const Self) bool {
            return self.halfOpenCount() < self.max_half_open;
        }

        /// The connections that do not exist yet, of peers and of magnet links.
        pub fn halfOpenCount(self: *const Self) u32 {
            var count = self.half_open_count;
            for (self.metadata_fetches.items) |fetch| count += fetch.halfOpenCount();
            return count;
        }

        /// Get speed and total byte stats for a specific torrent.
        pub fn getSpeedStats(self: *const Self, torrent_id: TorrentId) SpeedStats {
            const tc = self.getTorrentContextConst(torrent_id) orelse return .{};

            return .{
                .dl_speed = tc.current_dl_speed,
                .ul_speed = tc.current_ul_speed,
                .dl_total = tc.downloaded_bytes,
                .ul_total = tc.uploaded_bytes,
                .wasted_total = tc.wasted_bytes,
            };
        }

        pub fn accountTorrentBytes(self: *Self, torrent_id: TorrentId, dl_bytes: usize, ul_bytes: usize) void {
            if (self.getTorrentContext(torrent_id)) |tc| {
                self.payload_received +|= dl_bytes;
                self.payload_submitted +|= ul_bytes;
                if (dl_bytes != 0) tc.downloaded_bytes +%= @intCast(dl_bytes);
                if (ul_bytes != 0) tc.uploaded_bytes +%= @intCast(ul_bytes);
            }
        }

        /// Invalidate cached seed pieces of `torrent_id` and advance its
        /// generation so in-flight reads that started earlier cannot repopulate
        /// the cache with stale bytes.
        pub fn invalidateSeedCacheForTorrent(self: *Self, torrent_id: TorrentId) void {
            if (self.getTorrentContext(torrent_id)) |tc| {
                tc.seed_cache_generation +%= 1;
            }
            self.seed_cache.dropForTorrent(self, torrent_id);
        }

        /// Invalidate only `piece_index` of `torrent_id` without disturbing
        /// cached or in-flight reads of other pieces of the same torrent.
        pub fn invalidateSeedCacheForPiece(self: *Self, torrent_id: TorrentId, piece_index: u32) void {
            self.seed_cache.dropPiece(self, .{ .torrent_id = torrent_id, .piece_index = piece_index });
            for (self.pending_reads.items) |*pending| {
                if (pending.torrent_id == torrent_id and pending.piece_index == piece_index) {
                    pending.stale = true;
                }
            }
        }

        /// Remove a torrent context, disconnect all its peers, and drop what they
        /// downloaded of unfinished pieces. Reads, writes and hashes that are
        /// running end later; they find no torrent then, because its id is never
        /// used again.
        pub fn removeTorrent(self: *Self, torrent_id: TorrentId) void {
            // Smart Ban: free any per-block records / pending attribution for
            // this torrent (otherwise they'd leak).
            if (self.smart_ban) |sb| sb.clearTorrent(torrent_id);

            web_seed_handler.cancelTorrent(self, torrent_id);

            // Membership indexing can fail under allocation pressure. Scan
            // the fixed peer array so teardown never misses an attached peer.
            for (self.peerSlots(), 0..) |*peer, i| {
                if (peer.state == .free or peer.state == .disconnecting) continue;
                if (peer.torrent_id == torrent_id) self.removePeer(@intCast(i));
            }
            self.discardDownloadingPieces(torrent_id);
            // Clean up PEX state
            if (self.getTorrentContext(torrent_id)) |tc| {
                // It points into the piece tracker, which the caller may free.
                if (self.complete_pieces == tc.complete_pieces) self.complete_pieces = null;
                if (tc.web_seed_manager) |wsm| {
                    wsm.deinit();
                    self.allocator.destroy(wsm);
                    tc.web_seed_manager = null;
                }
                if (tc.pex_state) |tps| {
                    tps.deinit(self.allocator);
                    self.allocator.destroy(tps);
                }
                tc.peer_slots.deinit(self.allocator);
                tc.peer_slots = std.ArrayList(u16).empty;
                tc.torrent_peer_list_index = null;
                // Clean up BEP 16 super-seed state
                if (tc.super_seed) |ss| {
                    ss.deinit();
                    self.allocator.destroy(ss);
                    tc.super_seed = null;
                }
                hash_messages.forgetTorrent(self, tc);
                tc.pending_resume_durability.deinit(self.allocator);
                tc.pending_resume_durability = std.ArrayList(u32).empty;
                tc.pending_resume_gen = 0;
                tc.new_pieces.deinit(self.allocator);
                tc.new_pieces = .empty;
                tc.durable_resume_pieces.deinit(self.allocator);
                tc.durable_resume_pieces = std.ArrayList(u32).empty;
                tc.peer_candidates.deinit(self.allocator);
                tc.peer_candidates = .{};
                self.unregisterTorrentHashes(tc.info_hash, tc.info_hash_v2);
            }
            self.invalidateSeedCacheForTorrent(torrent_id);
            if (self.getTorrentContext(torrent_id) == null) return;
            self.torrents.items[torrentIndex(torrent_id)] = null;
            self.removeActiveTorrentId(torrent_id);
            _ = self.dialing_torrents.swapRemove(torrent_id);
            _ = self.web_seed_torrents.swapRemove(torrent_id);
            // A slot whose ids are used up stays empty.
            const next_id = @addWithOverflow(torrent_id, types.torrent_generation_step);
            if (next_id[1] == 0) self.free_torrent_ids.append(self.allocator, next_id[0]) catch {};
            if (self.torrent_count > 0) self.torrent_count -= 1;
            if (self.torrent_count == 0) self.download_pool.clearPayloads(self.allocator);
        }

        /// Drop the partly downloaded pieces of a torrent without peers.
        fn discardDownloadingPieces(self: *Self, torrent_id: TorrentId) void {
            const tc = self.getTorrentContext(torrent_id) orelse return;
            // Removing an entry does not move the others.
            var it = self.downloading_pieces.iterator();
            while (it.next()) |entry| {
                const dp = entry.value_ptr.*;
                if (dp.torrent_id != torrent_id) continue;
                if (tc.piece_tracker) |pt| pt.releasePiece(dp.piece_index);
                self.downloading_pieces.removeByPtr(entry.key_ptr);
                dp_mod.destroyDownloadingPieceFull(self.allocator, dp);
            }
        }

        /// See `peer_policy.dropDownloadingPiece`.
        pub fn dropDownloadingPiece(self: *Self, torrent_id: TorrentId, piece_index: u32) void {
            peer_policy.dropDownloadingPiece(self, torrent_id, piece_index);
        }

        pub fn attachPeerToTorrent(self: *Self, torrent_id: TorrentId, slot: u16) void {
            const tc = self.getTorrentContext(torrent_id) orelse return;
            const peer = &self.peers[slot];
            if (peer.torrent_peer_index) |idx| {
                std.debug.assert(peer.torrent_id == torrent_id);
                std.debug.assert(tc.peer_slots.items[idx] == slot);
                return;
            }

            peer.torrent_peer_index = @intCast(tc.peer_slots.items.len);
            tc.peer_slots.append(self.allocator, slot) catch {
                peer.torrent_peer_index = null;
                return;
            };

            peer.new_pieces_told = @intCast(tc.new_pieces.items.len);

            if (tc.peer_slots.items.len == 1) {
                tc.torrent_peer_list_index = @intCast(self.torrents_with_peers.items.len);
                self.torrents_with_peers.append(self.allocator, torrent_id) catch {
                    _ = tc.peer_slots.pop();
                    peer.torrent_peer_index = null;
                    tc.torrent_peer_list_index = null;
                };
            }
        }

        fn detachPeerFromTorrent(self: *Self, torrent_id: TorrentId, slot: u16) void {
            const tc = self.getTorrentContext(torrent_id) orelse return;
            const peer = &self.peers[slot];
            const idx = peer.torrent_peer_index orelse return;
            // Otherwise this would remove another peer and leave this one.
            std.debug.assert(tc.peer_slots.items[idx] == slot);
            _ = tc.peer_slots.swapRemove(idx);
            if (idx < tc.peer_slots.items.len) self.peers[tc.peer_slots.items[idx]].torrent_peer_index = idx;
            peer.torrent_peer_index = null;

            if (tc.peer_slots.items.len == 0) {
                if (tc.torrent_peer_list_index) |list_idx| {
                    if (list_idx + 1 < self.torrents_with_peers.items.len) {
                        const moved_tid = self.torrents_with_peers.items[self.torrents_with_peers.items.len - 1];
                        _ = self.torrents_with_peers.swapRemove(list_idx);
                        if (self.getTorrentContext(moved_tid)) |moved_tc| {
                            moved_tc.torrent_peer_list_index = list_idx;
                        }
                    } else {
                        _ = self.torrents_with_peers.swapRemove(list_idx);
                    }
                }
                tc.torrent_peer_list_index = null;
            }
        }

        // ── Peer management ────────────────────────────────────

        /// The transport for the first connection to a peer. With both allowed
        /// it is TCP, and uTP comes when that fails
        /// (`PeerCandidateList.connectFailed`). libtorrent does it the other way
        /// round, but over TCP we need less CPU time.
        pub fn selectTransport(self: *Self) Transport {
            const disp = self.transport_disposition;
            if (disp.outgoing_tcp) return .tcp;
            if (disp.outgoing_utp) return .utp;
            // Default to TCP (includes the case where neither is enabled,
            // which is a misconfiguration but safe to fall back to TCP).
            return .tcp;
        }

        fn contextDefaultOutboundSwarmHash(tc: *const TorrentContext) [20]u8 {
            if (tc.info_hash_v2) |v2_hash| {
                if (tc.session) |session| {
                    if (session.metainfo.version == .v2) return v2_hash;
                }
            }
            return tc.info_hash;
        }

        fn contextHasSwarmHash(tc: *const TorrentContext, swarm_hash: [20]u8) bool {
            if (std.mem.eql(u8, swarm_hash[0..], tc.info_hash[0..])) return true;
            if (tc.info_hash_v2) |v2_hash| {
                return std.mem.eql(u8, swarm_hash[0..], v2_hash[0..]);
            }
            return false;
        }

        fn storePeerSwarmHash(_: *const Self, peer: *Peer, swarm_hash: [20]u8) void {
            @memcpy(peer.handshake_buf[28..48], &swarm_hash);
        }

        pub fn defaultOutboundSwarmHash(self: *const Self, torrent_id: TorrentId) ![20]u8 {
            const tc = self.getTorrentContextConst(torrent_id) orelse return error.TorrentNotFound;
            return contextDefaultOutboundSwarmHash(tc);
        }

        pub fn normalizeOutboundSwarmHash(self: *const Self, torrent_id: TorrentId, swarm_hash: [20]u8) ![20]u8 {
            const tc = self.getTorrentContextConst(torrent_id) orelse return error.TorrentNotFound;
            if (!contextHasSwarmHash(tc, swarm_hash)) return error.InvalidSwarmHash;
            return swarm_hash;
        }

        pub fn selectedPeerSwarmHash(self: *const Self, peer: *const Peer) [20]u8 {
            var selected: [20]u8 = undefined;
            @memcpy(&selected, peer.handshake_buf[28..48]);

            const tc = self.getTorrentContextConst(peer.torrent_id) orelse return selected;
            if (contextHasSwarmHash(tc, selected)) return selected;
            return contextDefaultOutboundSwarmHash(tc);
        }

        pub fn enqueuePeerCandidate(
            self: *Self,
            address: net.Address,
            torrent_id: TorrentId,
            source: PeerCandidateSource,
        ) !bool {
            const swarm_hash = try self.defaultOutboundSwarmHash(torrent_id);
            return self.enqueuePeerCandidateWithSwarmHash(address, torrent_id, swarm_hash, source);
        }

        pub fn enqueuePeerCandidateWithSwarmHash(
            self: *Self,
            address: net.Address,
            torrent_id: TorrentId,
            swarm_hash: [20]u8,
            source: PeerCandidateSource,
        ) !bool {
            const tc = self.getTorrentContext(torrent_id) orelse return error.TorrentNotFound;
            if (tc.is_private and source != .tracker) {
                return error.PrivateTorrentPeerDiscoveryDisabled;
            }

            const family = address.any.family;
            if (family != posix.AF.INET and family != posix.AF.INET6) {
                return error.InvalidAddressFamily;
            }
            if (!self.source.mayReach(self.proxy_endpoint(address))) {
                log.debug("peer address family does not match binding", .{ .address = address, .source = self.source });
                return error.BindAddressFamily;
            }
            if (addr_mod.isSelfAnnounceEndpoint(self.source.address, self.port, &address)) return false;
            if (self.isPeerAddressKnown(torrent_id, address)) return false;
            if (self.ban_list) |bl| {
                if (bl.isBanned(address)) return false;
            }

            const selected_hash = try self.normalizeOutboundSwarmHash(torrent_id, swarm_hash);
            const added = try tc.peer_candidates.add(self.allocator, address, selected_hash, source, self.clock.now());
            // Without memory for this, the check of each second finds it.
            if (added) self.dialing_torrents.put(self.allocator, torrent_id, {}) catch {};
            return added;
        }

        /// For a candidate that answers over uTP, perhaps only there. If that fails,
        /// or the settings forbid it, it is dialed over TCP.
        pub fn dialOverUtpFirst(self: *Self, address: net.Address, torrent_id: TorrentId) void {
            const tc = self.getTorrentContext(torrent_id) orelse return;
            const swarm_hash = self.defaultOutboundSwarmHash(torrent_id) catch return;
            tc.peer_candidates.dialOverUtpFirst(address, swarm_hash);
        }

        pub fn peerCandidateCount(self: *const Self, torrent_id: TorrentId) usize {
            const tc = self.getTorrentContextConst(torrent_id) orelse return 0;
            return tc.peer_candidates.count();
        }

        /// BEP 27 requires disconnection before another tracker supplies peers.
        pub fn dropPrivateTrackerPeers(self: *Self, torrent_id: TorrentId) void {
            const tc = self.getTorrentContext(torrent_id) orelse return;
            std.debug.assert(tc.is_private);
            tc.peer_candidates.clear();
            _ = self.dialing_torrents.swapRemove(torrent_id);
            while (tc.peer_slots.items.len > 0) self.removePeer(tc.peer_slots.items[tc.peer_slots.items.len - 1]);
        }

        fn isPeerAddressKnown(self: *const Self, torrent_id: TorrentId, addr: net.Address) bool {
            const tc = self.getTorrentContextConst(torrent_id) orelse return false;
            for (tc.peer_slots.items) |slot| {
                const peer = &self.peers[slot];
                if (peer.state == .free or peer.state == .disconnecting) continue;
                if (addr_mod.addressEql(&peer.address, &addr)) return true;
            }
            return false;
        }

        /// The UDP socket is only noted as wanted here. Opening it runs the
        /// callbacks of other operations, and those can remove torrents or
        /// need a lock that the caller holds.
        pub fn processPeerCandidates(self: *Self) void {
            // They would all fail, and then wait longer than the VPN is down.
            if (self.source.trouble != null) return;
            // The times to try again are whole seconds.
            const now = self.clock.now();
            if (self.candidates_checked_at != now) {
                self.candidates_checked_at = now;
                for (self.active_torrent_ids.items) |torrent_id| {
                    const tc = self.getTorrentContext(torrent_id) orelse continue;
                    if (tc.peer_candidates.nextConnectableIndex(now) == null) continue;
                    self.dialing_torrents.put(self.allocator, torrent_id, {}) catch {};
                }
            }
            var i: usize = 0;
            while (i < self.dialing_torrents.count()) {
                if (self.processPeerCandidatesForTorrent(self.dialing_torrents.keys()[i])) {
                    i += 1;
                } else {
                    self.dialing_torrents.swapRemoveAt(i);
                }
            }
        }

        /// Open the UDP socket that a candidate waits for, and dial.
        fn startWantedUtpListener(self: *Self) void {
            if (!self.utp_listener_wanted) return;
            self.utp_listener_wanted = false;
            if (self.draining or self.source.trouble != null) return;
            self.startUtpListener() catch |err| log.warn("no uTP without a UDP socket", .{ .reason = err });
            self.processPeerCandidates();
        }

        /// After a failure `checkSource` tries again, and nobody waits for it.
        fn mustWaitForUtpListener(self: *const Self) bool {
            return self.udp_fd < 0 and !self.udp_listener_failed and !self.draining and self.udp_supported();
        }

        /// Returns whether a limit or the UDP socket leaves a candidate waiting.
        fn processPeerCandidatesForTorrent(self: *Self, torrent_id: TorrentId) bool {
            while (self.hasRoomForConnection() and self.hasRoomForHalfOpen()) {
                if (self.establishedPeerCountForTorrent(torrent_id) >= self.max_peers_per_torrent) return true;
                const now = self.clock.now();
                const disp = self.transport_disposition;
                const has_choice = disp.outgoing_tcp and disp.outgoing_utp;
                const candidate = blk: {
                    const tc = self.getTorrentContext(torrent_id) orelse return false;
                    var idx_opt = tc.peer_candidates.nextConnectableIndex(now);
                    while (idx_opt) |idx| {
                        const entry = tc.peer_candidates.entries.items[idx];
                        if (self.isPeerAddressKnown(torrent_id, entry.address) or
                            addr_mod.isSelfAnnounceEndpoint(self.source.address, self.port, &entry.address) or
                            (self.ban_list != null and self.ban_list.?.isBanned(entry.address)))
                        {
                            tc.peer_candidates.markAttempt(idx, now);
                            idx_opt = tc.peer_candidates.nextConnectableIndex(now);
                            continue;
                        }
                        const transport = if (has_choice) entry.transport else self.selectTransport();
                        if (transport == .utp and self.mustWaitForUtpListener()) {
                            self.utp_listener_wanted = true;
                            return true;
                        }
                        tc.peer_candidates.markAttempt(idx, now);
                        break :blk entry;
                    }
                    return false;
                };

                const transport = if (has_choice) candidate.transport else self.selectTransport();
                _ = self.addPeerAutoTransportWithSwarmHash(
                    candidate.address,
                    torrent_id,
                    candidate.swarm_hash,
                    transport,
                ) catch |err| switch (err) {
                    error.ConnectionLimitReached,
                    error.TorrentConnectionLimitReached,
                    error.HalfOpenLimitReached,
                    error.TooManyPeers,
                    => return true,
                    else => {
                        // Without a UDP socket it must not stay with uTP.
                        if (transport == .tcp) continue;
                        const tc = self.getTorrentContext(torrent_id) orelse return false;
                        tc.peer_candidates.connectFailed(candidate.address, candidate.swarm_hash, transport, now);
                    },
                };
            }
            return true;
        }

        /// The torrent owns `manager` after this.
        pub fn setWebSeeds(self: *Self, torrent_id: TorrentId, manager: *@import("../net/web_seed.zig").WebSeedManager) !void {
            const tc = self.getTorrentContext(torrent_id) orelse return error.TorrentNotFound;
            try self.web_seed_torrents.put(self.allocator, torrent_id, {});
            tc.web_seed_manager = manager;
        }

        /// A peer refused the connection or did not answer.
        pub fn connectFailed(self: *Self, slot: u16) void {
            const peer = &self.peers[slot];
            const has_other_way = self.transport_disposition.outgoing_tcp and self.transport_disposition.outgoing_utp;
            // Without our network it says nothing about the peer.
            if (has_other_way and self.source.trouble == null) {
                if (self.getTorrentContext(peer.torrent_id)) |tc|
                    tc.peer_candidates.connectFailed(peer.address, self.selectedPeerSwarmHash(peer), peer.transport, self.clock.now());
            }
            self.removePeer(slot);
        }

        /// Add a peer using the transport selected by `selectTransport()`.
        pub fn addPeerAutoTransport(self: *Self, address: net.Address, torrent_id: TorrentId) !u16 {
            const swarm_hash = try self.defaultOutboundSwarmHash(torrent_id);
            return self.addPeerAutoTransportWithSwarmHash(address, torrent_id, swarm_hash, self.selectTransport());
        }

        /// Add a peer using a caller-selected 20-byte swarm hash. DHT v2
        /// lookups use this to preserve the selected v2 truncated SHA-256
        /// hash through transport selection and into the outbound handshake.
        pub fn addPeerAutoTransportWithSwarmHash(
            self: *Self,
            address: net.Address,
            torrent_id: TorrentId,
            swarm_hash: [20]u8,
            transport: Transport,
        ) !u16 {
            const selected_hash = try self.normalizeOutboundSwarmHash(torrent_id, swarm_hash);
            if (transport == .utp) return self.addUtpPeerWithSwarmHash(address, torrent_id, selected_hash);
            return self.addPeerForTorrentWithSwarmHash(address, torrent_id, selected_hash);
        }

        pub fn addPeer(self: *Self, address: net.Address) !u16 {
            return self.addPeerForTorrent(address, 0);
        }

        pub fn addPeerForTorrent(self: *Self, address: net.Address, torrent_id: TorrentId) !u16 {
            const swarm_hash = try self.defaultOutboundSwarmHash(torrent_id);
            return self.addPeerForTorrentWithSwarmHash(address, torrent_id, swarm_hash);
        }

        pub fn addPeerForTorrentWithSwarmHash(
            self: *Self,
            address: net.Address,
            torrent_id: TorrentId,
            swarm_hash: [20]u8,
        ) !u16 {
            // Reject new outbound connections during graceful shutdown drain
            if (self.draining) return error.ShuttingDown;

            // Validate address family
            const family = address.any.family;
            if (family != posix.AF.INET and family != posix.AF.INET6) {
                return error.InvalidAddressFamily;
            }
            if (!self.source.mayReach(self.proxy_endpoint(address))) return error.BindAddressFamily;

            // Check ban list before creating socket
            if (self.ban_list) |bl| {
                if (bl.isBanned(address)) {
                    return error.BannedPeer;
                }
            }

            const selected_hash = try self.normalizeOutboundSwarmHash(torrent_id, swarm_hash);

            // Enforce global connection limit
            if (!self.hasRoomForConnection()) {
                log.warn("global connection limit reached", .{ .peers = self.peer_count, .limit = self.max_connections });
                return error.ConnectionLimitReached;
            }

            // Enforce per-torrent established-peer limit. Half-open
            // connection attempts are governed by `max_half_open`.
            if (self.establishedPeerCountForTorrent(torrent_id) >= self.max_peers_per_torrent) {
                log.warn("per-torrent connection limit reached", .{
                    .torrent_id = torrent_id,
                    .peers = self.establishedPeerCountForTorrent(torrent_id),
                    .limit = self.max_peers_per_torrent,
                });
                return error.TorrentConnectionLimitReached;
            }

            // Enforce half-open connection limit
            if (!self.hasRoomForHalfOpen()) {
                return error.HalfOpenLimitReached;
            }

            // Log warning when approaching global limit (>90%)
            const threshold = self.max_connections / 10 * 9;
            if (self.peer_count >= threshold and self.peer_count < self.max_connections) {
                log.warn("approaching global connection limit", .{ .peers = self.peer_count, .limit = self.max_connections });
            }

            const slot = self.allocSlot() orelse return error.TooManyPeers;
            const peer = &self.peers[slot];
            peer.* = Peer{
                .state = .connecting,
                .torrent_id = torrent_id,
                .address = address,
            };
            self.storePeerSwarmHash(peer, selected_hash);

            peer.connect_pending = true;
            self.peer_count += 1;
            self.startHalfOpen(peer);
            self.markActivePeer(slot);
            self.attachPeerToTorrent(torrent_id, slot);

            // Submit async socket creation via io_interface. The callback
            // (peer_handler.peerSocketCompleteFor(Self)) configures the fd
            // and chains the connect.
            bound_socket.open(
                &self.io,
                &self.source,
                &peer.opening,
                .{ .connect_tcp = self.proxy_endpoint(address) },
                &peer.connect_completion,
                self,
                peer_handler.peerSocketCompleteFor(Self),
            ) catch |err| {
                peer.connect_pending = false;
                self.removePeer(slot);
                return err;
            };
            return slot;
        }

        /// Register a pre-connected fd as an outbound peer for `torrent_id`.
        /// Bypasses the async socket/connect SQE chain — intended for testing
        /// with socketpairs. MSE is skipped; the peer uses plaintext BitTorrent.
        pub fn addConnectedPeer(self: *Self, fd: posix.fd_t, torrent_id: TorrentId) !u16 {
            return self.addConnectedPeerWithAddress(fd, torrent_id, null);
        }

        /// Variant of `addConnectedPeer` that lets the caller supply the peer
        /// address used for ban tracking. Sim tests that spin up many SimPeer
        /// seeders need distinct addresses so per-peer ban state doesn't bleed
        /// across peers (BanList keys on address). When `address_opt` is null,
        /// defaults to 127.0.0.1 like the original entry point.
        pub fn addConnectedPeerWithAddress(
            self: *Self,
            fd: posix.fd_t,
            torrent_id: TorrentId,
            address_opt: ?net.Address,
        ) !u16 {
            const swarm_hash = try self.defaultOutboundSwarmHash(torrent_id);
            return self.addConnectedPeerWithSwarmHash(fd, torrent_id, address_opt, swarm_hash);
        }

        pub fn addConnectedPeerWithSwarmHash(
            self: *Self,
            fd: posix.fd_t,
            torrent_id: TorrentId,
            address_opt: ?net.Address,
            swarm_hash: [20]u8,
        ) !u16 {
            const selected_hash = try self.normalizeOutboundSwarmHash(torrent_id, swarm_hash);
            if (!self.hasRoomForConnection()) return error.ConnectionLimitReached;

            const slot = self.allocSlot() orelse return error.TooManyPeers;
            const peer = &self.peers[slot];
            peer.* = Peer{
                .fd = fd,
                .state = .connecting,
                .mode = .outbound,
                .torrent_id = torrent_id,
                .address = address_opt orelse net.Address.initIp4(.{ 127, 0, 0, 1 }, 0),
            };
            self.storePeerSwarmHash(peer, selected_hash);
            self.peer_times[slot].last_activity = self.clock.now();

            self.peer_count += 1;
            self.markActivePeer(slot);
            self.attachPeerToTorrent(torrent_id, slot);
            peer_steps.sendOutboundHandshake(self, slot);
            return slot;
        }

        /// Register a pre-connected inbound fd. Test/sim-only
        /// shortcut around the production accept path: the caller
        /// (typically a `Simulator` driver) has already set up a socketpair
        /// and assigned one end to a SimPeer; this routes the other end into
        /// an EventLoop peer slot in the post-accept inbound state, ready to
        /// receive the BitTorrent handshake from the peer side.
        ///
        /// Mirrors `peer_handler.handleAccepted` but skips ban-list / drain /
        /// disposition / connection-limit checks (the caller is the sim, not
        /// the network). As there, the handshake alone tells which torrent the
        /// peer joins. `torrent_id` only has to exist.
        pub fn addInboundPeer(
            self: *Self,
            torrent_id: TorrentId,
            fd: posix.fd_t,
            peer_addr: net.Address,
        ) !u16 {
            if (self.getTorrentContext(torrent_id) == null) return error.TorrentNotFound;
            if (!self.hasRoomForConnection()) return error.ConnectionLimitReached;

            const slot = self.allocSlot() orelse return error.TooManyPeers;
            const peer = &self.peers[slot];
            peer.* = Peer{
                .fd = fd,
                .state = .inbound_handshake_recv,
                .mode = .inbound,
                .address = peer_addr,
            };
            peer.handshake_offset = 0;
            self.peer_times[slot].last_activity = self.clock.now();

            self.peer_count += 1;
            self.markActivePeer(slot);

            // Start receiving the peer's handshake. On submission failure,
            // unwind the slot so the caller doesn't see a half-formed peer.
            peer_handler.submitPeerRecv(self, slot, peer_steps.receiveRoom(peer)) catch |err| {
                self.removePeer(slot);
                return err;
            };
            return slot;
        }

        /// Read-only view of a peer slot's interesting fields. Used by sim
        /// tests that assert on smart-ban / trust / piece-progress state
        /// without reaching into the private `Peer` struct.
        pub const PeerView = struct {
            address: net.Address,
            trust_points: i8,
            hashfails: u8,
            is_banned: bool,
            blocks_received: u32,
            bytes_downloaded: u64,
            bytes_uploaded: u64,
        };

        /// Return a snapshot of the peer at `slot`, or null if the slot is
        /// unused. `is_banned` consults the shared `BanList` if one is
        /// installed, else reports false.
        pub fn getPeerView(self: *Self, slot: u16) ?PeerView {
            if (slot >= self.peer_initialized) return null;
            const peer = &self.peers[slot];
            if (peer.state == .free) return null;
            const banned = if (self.ban_list) |bl| bl.isBanned(peer.address) else false;
            return .{
                .address = peer.address,
                .trust_points = peer.trust_points,
                .hashfails = peer.hashfails,
                .is_banned = banned,
                .blocks_received = peer.blocks_received,
                .bytes_downloaded = peer.bytes_downloaded_from,
                .bytes_uploaded = peer.bytes_uploaded_to,
            };
        }

        /// Returns true if the torrent's piece tracker reports this piece as
        /// complete (downloaded + verified). Returns false if the torrent
        /// doesn't exist or has no piece tracker attached.
        pub fn isPieceComplete(self: *Self, torrent_id: TorrentId, piece_index: u32) bool {
            const tc = self.getTorrentContext(torrent_id) orelse return false;
            const pt = tc.piece_tracker orelse return false;
            return pt.isPieceComplete(piece_index);
        }

        /// Sentinel value for `getBlockAttribution` entries whose block
        /// is in `.none` state (not yet requested by any peer). Tests
        /// distinguish unattributed blocks from real slot indices via
        /// this value rather than `0`, since slot 0 is a valid peer.
        pub const attribution_unset: u16 = std.math.maxInt(u16);

        /// Snapshot per-block peer attribution for the active download
        /// of `piece_index` in `torrent_id`. Each entry in the returned
        /// slice is the slot that requested or delivered the
        /// corresponding block (or `attribution_unset` for `.none`-
        /// state blocks). Returns null if the torrent has no active
        /// `DownloadingPiece` for this piece (e.g. the piece is
        /// complete, has been abandoned, or hasn't been claimed yet).
        ///
        /// Caller-allocated `out` buffer must be at least
        /// `dp.blocks_total` long; the returned slice is a sub-slice
        /// of `out`. Caller-buffered to avoid heap allocation in the
        /// hot test loop and to let the test hold the snapshot across
        /// ticks even after the underlying DP is destroyed (e.g. piece
        /// completed, attribution copied into smart-ban records).
        ///
        /// Test-only API. Slot indices are stable across `removePeer`
        /// (peer.state goes `.free` until `allocSlot` reuses), which
        /// gives tests precise mid-tick attribution observability.
        /// Resolve slot → address via `getPeerView(slot).?.address` if
        /// the test wants to compare against `BanList.isBanned`.
        pub fn getBlockAttribution(
            self: *Self,
            torrent_id: TorrentId,
            piece_index: u32,
            out: []u16,
        ) ?[]const u16 {
            const key = DownloadingPieceKey{
                .torrent_id = torrent_id,
                .piece_index = piece_index,
            };
            const dp = self.downloading_pieces.get(key) orelse return null;
            if (out.len < dp.block_infos.len) return null;
            for (dp.block_infos, 0..) |bi, i| {
                out[i] = if (bi.state == .none) attribution_unset else bi.peer_slot;
            }
            return out[0..dp.block_infos.len];
        }

        /// Initiate an outbound uTP connection to a peer. Creates the uTP
        /// socket via the UtpManager, sends the SYN packet, and allocates a
        /// peer slot in the event loop. The UDP socket must be open.
        pub fn addUtpPeer(self: *Self, address: net.Address, torrent_id: TorrentId) !u16 {
            const swarm_hash = try self.defaultOutboundSwarmHash(torrent_id);
            return self.addUtpPeerWithSwarmHash(address, torrent_id, swarm_hash);
        }

        pub fn addUtpPeerWithSwarmHash(
            self: *Self,
            address: net.Address,
            torrent_id: TorrentId,
            swarm_hash: [20]u8,
        ) !u16 {
            // Reject new outbound connections during graceful shutdown drain
            if (self.draining) return error.ShuttingDown;
            const selected_hash = try self.normalizeOutboundSwarmHash(torrent_id, swarm_hash);
            if (!self.source.mayReach(self.proxy_endpoint(address))) return error.BindAddressFamily;

            // Check ban list before allocating uTP socket
            if (self.ban_list) |bl| {
                if (bl.isBanned(address)) {
                    return error.BannedPeer;
                }
            }

            if (!self.udp_supported()) return error.ProxyUdpUnsupported;
            if (self.udp_fd < 0) return error.NoUtpListener;
            if (self.proxy != null and self.proxy_udp.relay == null) return error.ProxyUdpNotReady;

            const mgr = self.utp_manager orelse return error.NoUtpManager;

            if (!self.hasRoomForConnection()) {
                return error.ConnectionLimitReached;
            }
            if (self.establishedPeerCountForTorrent(torrent_id) >= self.max_peers_per_torrent) {
                return error.TorrentConnectionLimitReached;
            }
            if (!self.hasRoomForHalfOpen()) {
                return error.HalfOpenLimitReached;
            }

            const now_us = self.clock.nowUs32();
            const conn = mgr.connect(&self.random, address, now_us) catch |err| {
                log.warn("uTP connect failed", .{ .reason = err });
                return error.UtpConnectFailed;
            };

            // Allocate a peer slot.
            const peer_slot = self.allocSlot() orelse {
                // Clean up the uTP connection.
                _ = mgr.reset(conn.slot, now_us);
                return error.TooManyPeers;
            };

            const peer = &self.peers[peer_slot];
            peer.* = Peer{
                .fd = -1,
                .state = .connecting,
                .mode = .outbound,
                .transport = .utp,
                .torrent_id = torrent_id,
                .utp_slot = conn.slot,
                .address = address,
            };
            self.attachUtpPeerOwner(conn.slot, peer_slot);
            self.storePeerSwarmHash(peer, selected_hash);
            self.peer_count += 1;
            self.startHalfOpen(peer);
            self.markActivePeer(peer_slot);
            self.attachPeerToTorrent(torrent_id, peer_slot);

            // Send the SYN packet via the UDP socket.
            utp_handler.utpSendPacket(self, &conn.syn_packet, address);

            log.info("initiating outbound uTP connection", .{ .address = address });
            return peer_slot;
        }

        /// Start accepting inbound connections for seeding.
        pub fn startAccepting(self: *Self, listen_fd: posix.fd_t, complete_pieces: *const Bitfield) !void {
            self.listen_fd = listen_fd;
            self.complete_pieces = complete_pieces;
            try self.submitAccept();
        }

        const StartupWaitCtx = struct {
            allocator: std.mem.Allocator,
            completion: io_interface.Completion = .{},
            done: bool = false,
            abandoned: bool = false,
            err: ?anyerror = null,
            fd: posix.fd_t = -1,
        };

        fn newStartupWait(self: *Self) !*StartupWaitCtx {
            const ctx = try self.allocator.create(StartupWaitCtx);
            ctx.* = .{ .allocator = self.allocator };
            return ctx;
        }

        fn startupWaitComplete(
            userdata: ?*anyopaque,
            _: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const ctx: *StartupWaitCtx = @ptrCast(@alignCast(userdata.?));
            ctx.done = true;
            ctx.err = switch (result) {
                .socket => |r| if (r) |fd| blk: {
                    ctx.fd = fd;
                    break :blk null;
                } else |err| err,
                .bind => |r| if (r) |_| null else |err| err,
                .close => |r| if (r) |_| null else |err| err,
                .cancel => |r| if (r) |_| null else |err| err,
                .listen => |r| if (r) |_| null else |err| err,
                .setsockopt => |r| if (r) |_| null else |err| err,
                else => error.UnexpectedResult,
            };
            if (ctx.abandoned) ctx.allocator.destroy(ctx);
            return .disarm;
        }

        fn waitStartupOp(self: *Self, ctx: *StartupWaitCtx) !void {
            while (!ctx.done) self.io.tick(1) catch |err| {
                if (!ctx.done) {
                    ctx.abandoned = true;
                    return err;
                }
            };
            const err = ctx.err;
            self.allocator.destroy(ctx);
            if (err) |failure| return failure;
        }

        fn listenForStartup(self: *Self, op: io_interface.ListenOp) !void {
            const ctx = try self.newStartupWait();
            self.io.listen(op, &ctx.completion, ctx, startupWaitComplete) catch |err| {
                self.allocator.destroy(ctx);
                return err;
            };
            try self.waitStartupOp(ctx);
        }

        fn setsockoptForStartup(self: *Self, op: io_interface.SetsockoptOp) !void {
            const ctx = try self.newStartupWait();
            self.io.setsockopt(op, &ctx.completion, ctx, startupWaitComplete) catch |err| {
                self.allocator.destroy(ctx);
                return err;
            };
            try self.waitStartupOp(ctx);
        }

        /// Start listening for inbound uTP/DHT connections on a UDP socket.
        /// Without `bind_address` it serves IPv4 and IPv6. If this fails, it is
        /// tried again later.
        pub fn udp_supported(self: *const Self) bool {
            return if (self.proxy) |proxy| proxy.mode == .socks5 else true;
        }

        pub fn startUtpListener(self: *Self) !void {
            if (!self.udp_supported()) return error.ProxyUdpUnsupported;
            if (self.udp_fd >= 0) return; // already listening
            if (self.reconfiguring_peer_network) return error.NetworkSettingsBusy;

            self.udp_listener_failed = true;
            const fd = try self.openUtpListener(&self.source, self.port);
            errdefer self.io.closeSocket(fd);
            const mgr = try self.createUtpManager();
            errdefer mgr.release();
            try self.useUtpListener(fd, mgr);
        }

        /// An abandoned request still has these bytes.
        const udp_recv_buffer_size = std.mem.toBytes(@as(c_int, 8 * 1024 * 1024));

        fn openUtpListener(self: *Self, source: *bound_socket.Source, port: u16) !posix.fd_t {
            const fd = try bound_socket.openAndWait(&self.io, source, .{ .listen_udp = if (self.proxy != null) 0 else port });
            // uTP and DHT share this UDP socket. The Linux default receive
            // buffer (~208 KiB on many systems) drops packets under public
            // swarm fan-in well before the daemon saturates the link. Ask for
            // a larger buffer; the kernel may cap it at net.core.rmem_max.
            self.setsockoptForStartup(.{
                .fd = fd,
                .level = posix.SOL.SOCKET,
                .optname = posix.SO.RCVBUF,
                .optval = &udp_recv_buffer_size,
            }) catch |err| {
                log.warn("UDP socket SO_RCVBUF failed", .{ .reason = err });
            };
            return fd;
        }

        const PacketStats = @import("../net/utp_packet_pool.zig").PoolStats;

        /// Capacity and use describe the current listener. Keep pressure
        /// history even when the interface goes away or uTP is disabled.
        pub fn packetStats(self: *const Self) PacketStats {
            var current = if (self.utp_manager) |mgr| mgr.packet_pool.stats() else PacketStats{};
            current.peak_bytes = @max(current.peak_bytes, self.retired_packets.peak_bytes);
            current.growth_count +|= self.retired_packets.growth_count;
            current.growth_failures +|= self.retired_packets.growth_failures;
            current.allocation_failures +|= self.retired_packets.allocation_failures;
            return current;
        }

        fn createUtpManager(self: *Self) !*utp_mgr.UtpManager {
            const mgr = try self.allocator.create(utp_mgr.UtpManager);
            errdefer self.allocator.destroy(mgr);
            mgr.* = try utp_mgr.UtpManager.initWithSettings(
                self.allocator,
                self.utp_settings,
                self.utp_preallocate_packet_pool,
            );
            return mgr;
        }

        fn useUtpListener(self: *Self, fd: posix.fd_t, mgr: *utp_mgr.UtpManager) !void {
            self.udp_fd = fd;
            errdefer self.udp_fd = -1;

            // Keep multiple RECVMSG SQEs posted so the shared DHT/uTP UDP
            // socket can drain public-swarm bursts without serializing each
            // datagram on a fresh submit/complete cycle.
            try utp_handler.submitInitialUtpRecvs(self);
            self.clearAllUtpPeerOwners();
            self.utp_manager = mgr;
            self.udp_listener_failed = false;
            if (self.proxy == null) log.info("uTP listener started", .{ .port = self.port });
        }

        /// Stop the UDP listener (uTP/DHT). Closing the fd completes pending
        /// RECVMSG/SENDMSG SQEs with errors; setting udp_fd = -1 immediately
        /// ensures callbacks do not re-arm receives.
        pub fn stopUtpListener(self: *Self) void {
            const fd = self.detachUtpListener() orelse return;
            self.io.closeSocket(fd);
        }

        fn detachUtpListener(self: *Self) ?posix.fd_t {
            self.proxy_udp.stop(&self.io);
            self.proxy_udp_retry_at = 0;
            self.udp_listener_failed = false;
            self.has_external_inbound_peer = false;
            if (self.udp_fd < 0) return null;
            const fd = self.udp_fd;
            self.udp_fd = -1;
            // The next connections get the same slots of the next manager.
            for (self.peerSlots(), 0..) |*peer, slot| {
                if (peer.state != .free and peer.transport == .utp) self.removePeer(@intCast(slot));
            }
            self.utp_send_queue.len = 0;
            // Now, because they dial again at once.
            var i = self.metadata_fetches.items.len;
            while (i > 0) {
                i -= 1;
                self.metadata_fetches.items[i].utpStopped();
            }

            self.clearAllUtpPeerOwners();
            if (self.utp_manager) |mgr| {
                self.retired_packets = self.packetStats();
                mgr.release();
                self.utp_manager = null;
            }
            log.info("uTP listener stopped", .{});
            return fd;
        }

        /// Accept peers over TCP. If this fails, it is tried again later.
        pub fn proxy_endpoint(self: *const Self, address: net.Address) net.Address {
            return if (self.proxy) |proxy| proxy.endpoint else address;
        }

        pub fn startTcpListener(self: *Self) !void {
            if (self.proxy != null) return;
            if (self.listen_fd >= 0) return; // already listening
            if (self.reconfiguring_peer_network) return error.NetworkSettingsBusy;

            self.tcp_listener_failed = true;
            const fd = try self.openTcpListener(&self.source, self.port);
            errdefer self.io.closeSocket(fd);
            try self.useTcpListener(fd);
        }

        fn openTcpListener(self: *Self, source: *bound_socket.Source, port: u16) !posix.fd_t {
            const fd = try bound_socket.openAndWait(&self.io, source, .{ .listen_tcp = port });
            errdefer self.io.closeSocket(fd);
            try self.listenForStartup(.{ .fd = fd, .backlog = tcp_listen_backlog });
            return fd;
        }

        fn useTcpListener(self: *Self, fd: posix.fd_t) !void {
            self.listen_fd = fd;
            errdefer self.listen_fd = -1;
            try self.submitAccept();
            self.tcp_listener_failed = false;
            log.info("TCP listener started", .{ .port = self.port });
        }

        /// Stop the TCP listener. Closing the socket also ends the accept.
        /// `listen_fd` is -1 before that, so its callback knows to stop.
        pub fn stopTcpListener(self: *Self) void {
            const fd = self.detachTcpListener() orelse return;
            self.io.closeSocket(fd);
        }

        fn detachTcpListener(self: *Self) ?posix.fd_t {
            self.tcp_listener_failed = false;
            self.has_external_inbound_peer = false;
            if (self.listen_fd < 0) return null;
            const fd = self.listen_fd;
            self.listen_fd = -1;

            log.info("TCP listener stopped", .{});
            return fd;
        }

        pub const PeerNetworkChange = enum { unchanged, port, interface };

        /// Run between completion batches. A new port can be staged before
        /// closing the old sockets. An interface change on the same port
        /// releases the old bind after probing the new interface.
        pub fn rebindPeerNetwork(self: *Self, new_port: ?u16, new_device: ?[]const u8, new_transport: ?TransportDisposition, new_dht: ?bool) !PeerNetworkChange {
            if (self.reconfiguring_peer_network or self.draining) return error.NetworkSettingsBusy;
            const port = new_port orelse self.port;
            if (new_port == 0) return error.InvalidListenPort;
            const device_changed = if (new_device) |device| !std.mem.eql(u8, device, self.source.device orelse "") else false;
            if (port == self.port and !device_changed) return .unchanged;
            if (self.inherited_peer_listener) return error.PeerListenerManagedBySystemd;

            self.reconfiguring_peer_network = true;
            defer self.reconfiguring_peer_network = false;
            self.has_external_inbound_peer = false;

            var source = self.source;
            source.is_quiet = true;
            var new_device_owned: ?[]const u8 = null;
            errdefer if (new_device_owned) |device| self.allocator.free(device);
            if (device_changed) {
                const requested = new_device.?;
                if (requested.len != 0) {
                    _ = try bound_socket.Source.init(requested, null);
                    new_device_owned = try self.allocator.dupe(u8, requested);
                }
                source.device = new_device_owned;
                source.generation +%= 1;
                const probe = try bound_socket.openAndWait(&self.io, &source, .probe);
                self.io.closeSocket(probe);
            }

            const old_transport = self.transport_disposition;
            const transport = new_transport orelse old_transport;
            const had_tcp = self.listen_fd >= 0 or (self.proxy == null and old_transport.incoming_tcp);
            const dht_enabled = self.dhtEnabled();
            const had_udp = self.udp_supported() and (self.udp_fd >= 0 or old_transport.incoming_utp or dht_enabled);
            const wants_udp = self.udp_supported() and (transport.incoming_utp or (new_dht orelse dht_enabled) or (had_udp and transport.outgoing_utp));
            const mgr = if (wants_udp) try self.createUtpManager() else null;
            var mgr_installed = false;
            defer if (!mgr_installed) if (mgr) |unowned| unowned.release();

            var retired = port == self.port;
            errdefer if (retired) {
                // If another process acquired the original port meanwhile,
                // checkSource retries that bind as it would at startup.
                self.reconfiguring_peer_network = false;
                if (had_tcp) self.startTcpListener() catch |err| log.warn("could not restore TCP listener", .{ .port = self.port, .reason = err });
                if (had_udp) self.startUtpListener() catch |err| log.warn("could not restore UDP listener", .{ .port = self.port, .reason = err });
            };
            if (retired) try self.retirePeerListeners();

            var tcp = if (self.proxy == null and transport.incoming_tcp) try self.openTcpListener(&source, port) else null;
            defer if (tcp) |fd| self.io.closeSocket(fd);
            var udp = if (wants_udp) try self.openUtpListener(&source, port) else null;
            defer if (udp) |fd| self.io.closeSocket(fd);

            if (!retired) {
                retired = true;
                try self.retirePeerListeners();
            }

            const old_port = self.port;
            self.port = port;
            errdefer self.port = old_port;
            if (tcp) |fd| {
                try self.useTcpListener(fd);
                tcp = null;
            }
            errdefer self.stopTcpListener();
            if (udp) |fd| {
                try self.useUtpListener(fd, mgr.?);
                mgr_installed = true;
                udp = null;
            }

            source.is_quiet = self.source.is_quiet;
            self.source = source;
            self.transport_disposition = transport;
            self.udp_ipv6_unreachable = false;
            if (device_changed) {
                if (self.owned_bind_device) |device| self.allocator.free(device);
                self.owned_bind_device = new_device_owned;
                if (self.proxy == null) @import("dns.zig").reportBinding(&self.source, &self.status_log, self.clock.now());
                for (self.peerSlots(), 0..) |*peer, slot| {
                    if (peer.state != .free) self.removePeer(@intCast(slot));
                }
            }
            if (self.dht_engine) |engine| engine.listen_port = port;
            return if (device_changed) .interface else .port;
        }

        fn dhtEnabled(self: *const Self) bool {
            return if (self.dht_engine) |engine| engine.enabled else false;
        }

        fn retirePeerListeners(self: *Self) !void {
            var tcp = self.detachTcpListener();
            errdefer if (tcp) |fd| self.io.closeSocket(fd);
            var udp = self.detachUtpListener();
            errdefer if (udp) |fd| self.io.closeSocket(fd);

            if (self.accept_pending) try self.cancelListenerOperation(&self.accept_completion);
            for (&self.utp_recv_slots) |*slot| if (slot.active) try self.cancelListenerOperation(&slot.completion);
            for (&self.utp_send_slots) |*slot| if (slot.active) try self.cancelListenerOperation(&slot.completion);
            // Close does not retire pending io_uring operations. Wait for
            // their references to the old listener before binding again.
            while (self.accept_pending or self.utp_recv_active != 0 or self.utp_send_inflight != 0) try self.io.tick(1);
            try self.waitForListenerClose(&tcp);
            try self.waitForListenerClose(&udp);
        }

        fn cancelListenerOperation(self: *Self, target: *io_interface.Completion) !void {
            const ctx = try self.newStartupWait();
            self.io.cancel(.{ .target = target }, &ctx.completion, ctx, startupWaitComplete) catch |err| {
                self.allocator.destroy(ctx);
                return err;
            };
            self.waitStartupOp(ctx) catch |err| switch (err) {
                error.AlreadyCompleted, error.OperationNotFound => {},
                else => return err,
            };
        }

        fn waitForListenerClose(self: *Self, fd: *?posix.fd_t) !void {
            const closing_fd = fd.* orelse return;
            const ctx = try self.newStartupWait();
            self.io.close(.{ .fd = closing_fd }, &ctx.completion, ctx, startupWaitComplete) catch |err| {
                self.allocator.destroy(ctx);
                return err;
            };
            fd.* = null; // close consumes the descriptor even when it reports an error
            try self.waitStartupOp(ctx);
        }

        /// The session manager has removed old announce requests before this
        /// call, so transport resets cannot count as tracker failures.
        pub fn finishPeerNetworkChange(self: *Self, change: PeerNetworkChange) void {
            if (change == .interface) {
                if (self.http_executor) |executor| executor.sourceChanged();
                if (self.udp_tracker_executor) |executor| executor.sourceChanged();
                var i = self.metadata_fetches.items.len;
                while (i > 0) {
                    i -= 1;
                    self.metadata_fetches.items[i].sourceChanged(self.port);
                }
            } else if (change == .port) {
                for (self.metadata_fetches.items) |fetch| fetch.port = self.port;
            }
        }

        /// Ensure listeners match the current transport disposition.
        /// Call after changing transport_disposition at runtime.
        /// Starts or stops TCP and UDP listeners as needed.
        pub fn reconcileListeners(self: *Self) void {
            if (self.reconfiguring_peer_network) return;
            const disp = self.transport_disposition;

            // TCP listener
            if (disp.incoming_tcp) {
                if (self.listen_fd < 0) {
                    self.startTcpListener() catch |err| {
                        log.warn("failed to start TCP listener on transport change", .{ .reason = err });
                    };
                }
            } else {
                self.stopTcpListener();
            }

            if (self.udp_supported() and (disp.incoming_utp or self.dhtEnabled())) {
                if (self.udp_fd < 0) {
                    self.startUtpListener() catch |err| {
                        log.warn("failed to start UDP listener on transport change", .{ .reason = err });
                    };
                } else if (disp.toEnableUtp()) {
                    if (self.utp_manager) |mgr| {
                        mgr.ensurePacketPoolPreallocated() catch |err| {
                            log.warn("failed to preallocate uTP packet pool on transport change", .{ .reason = err });
                        };
                    }
                }
            } else {
                self.stopUtpListener();
            }
        }

        fn tick_proxy_udp(self: *Self) void {
            const proxy = self.proxy orelse return;
            if (self.udp_fd < 0 or self.source.trouble != null or self.is_deiniting) return;
            const now = self.clock.now();
            if (self.proxy_udp.busy()) {
                if (self.proxy_udp.negotiating() and now - self.proxy_udp_started_at >= 10) {
                    self.proxy_udp_retry_at = now + 5;
                    self.proxy_udp.stop(&self.io);
                    log.warn("SOCKS5 UDP association negotiation timed out", .{});
                }
                return;
            }
            if (self.draining or now < self.proxy_udp_retry_at) return;
            self.proxy_udp_started_at = now;
            self.proxy_udp.start(&self.io, &self.source, proxy, self, proxy_udp_event) catch |err| {
                self.proxy_udp_retry_at = now + 5;
                log.warn("SOCKS5 UDP association failed", .{ .reason = err });
            };
        }

        fn proxy_udp_event(context: *anyopaque, _: *ProxyAssociation, event: ProxyAssociation.Event) void {
            const self: *Self = @ptrCast(@alignCast(context));
            switch (event) {
                .ready => |relay| {
                    if (!self.source.mayReach(relay)) {
                        self.proxy_udp_retry_at = self.clock.now() + 5;
                        self.proxy_udp.stop(&self.io);
                        log.warn("SOCKS5 UDP relay is outside the configured bind address family", .{ .relay = relay });
                    } else {
                        if (self.dht_engine) |engine| engine.ask_bootstrap_at = 0;
                        log.info("SOCKS5 UDP association ready", .{ .relay = relay });
                    }
                },
                .failed => |err| {
                    self.proxy_udp_retry_at = self.clock.now() + 5;
                    log.warn("SOCKS5 UDP association failed", .{ .reason = err });
                },
                .closed => {},
            }
        }

        /// Notice when `bind_device` or `bind_address` stops working or works
        /// again, and start the listeners that are missing.
        fn checkSource(self: *Self) void {
            const now = self.clock.now();
            if (self.draining or now - self.source_checked_at < source_check_interval_s) return;
            self.source_checked_at = now;

            if (self.api_server) |server| server.checkListeners();
            if (self.source.isSet()) {
                const lost_tcp = self.listen_fd >= 0 and self.source.hasLostDevice(&self.io, self.listen_fd);
                const lost_udp = self.udp_fd >= 0 and self.source.hasLostDevice(&self.io, self.udp_fd);
                if (lost_tcp) self.stopTcpListener();
                if (lost_udp) self.stopUtpListener();
                self.tcp_listener_failed = self.tcp_listener_failed or lost_tcp;
                self.udp_listener_failed = self.udp_listener_failed or lost_udp;
                // This tells `source` how it went.
                const probe = bound_socket.openAndWait(&self.io, &self.source, .probe) catch {
                    if (self.source.trouble != null) self.has_external_inbound_peer = false;
                    return;
                };
                self.io.closeSocket(probe);
            }
            if (self.source.trouble != null) self.has_external_inbound_peer = false;
            if (self.tcp_listener_failed) self.startTcpListener() catch |err| log.debug("still no TCP listener", .{ .reason = err });
            if (self.udp_listener_failed) self.startUtpListener() catch |err| log.debug("still no UDP listener", .{ .reason = err });
        }

        pub fn startHalfOpen(self: *Self, peer: *Peer) void {
            if (peer.half_open) return;
            peer.half_open = true;
            self.half_open_count += 1;
        }

        /// The connection exists now, or never will.
        pub fn endHalfOpen(self: *Self, peer: *Peer) void {
            if (!peer.half_open) return;
            peer.half_open = false;
            self.half_open_count -= 1;
        }

        pub fn removePeer(self: *Self, slot: u16) void {
            const peer = &self.peers[slot];
            std.debug.assert(peer.state != .free);
            if (peer.state == .disconnecting) return;
            // Tells how far a peer came that is in no list when somebody looks.
            log.debug("closing peer connection", .{
                .slot = slot,
                .mode = peer.mode,
                .transport = peer.transport,
                .address = peer.address,
                .state = peer.state,
            });
            self.slot_generations[slot] +%= 1;
            self.endHalfOpen(peer);
            // Detach from DownloadingPiece (releases requested blocks, manages lifecycle)
            if (peer.downloading_piece != null) {
                peer_policy.detachPeerFromDownloadingPiece(self, peer);
            } else if (peer.current_piece) |piece_index| {
                // Legacy path: no DownloadingPiece
                if (self.getTorrentContext(peer.torrent_id)) |tc| {
                    if (tc.piece_tracker) |pt| pt.releasePiece(piece_index);
                }
            }
            peer_policy.detachPeerFromPrefetchPieces(self, peer);
            // Decrement per-piece availability counters so rarest-first stays accurate
            if (peer.availability_known) {
                if (peer.availability) |*bf| {
                    if (self.getTorrentContext(peer.torrent_id)) |tc| {
                        if (tc.piece_tracker) |pt| pt.removeBitfieldAvailability(bf);
                    }
                }
            }
            // BEP 11: notify torrent PEX state that this peer disconnected
            if (peer.state != .free and peer.state != .connecting) {
                if (self.getTorrentContext(peer.torrent_id)) |tc| {
                    if (tc.pex_state) |tps| {
                        tps.removePeer(peer.address);
                    }
                }
            }
            // BEP 16: clean up super-seed tracking for this peer
            if (self.getTorrentContext(peer.torrent_id)) |tc| {
                if (tc.super_seed) |ss| ss.removePeer(slot);
                // BEP 52: discard pending Merkle hash requests for this peer
                if (tc.merkle_cache) |mc| mc.removePendingRequestsForSlot(slot);
                if (tc.missing_hashes) |missing| _ = missing.giveUp(slot, std.math.maxInt(i64));
            }
            self.detachPeerFromTorrent(peer.torrent_id, slot);
            self.unmarkIdle(slot);
            self.unmarkActivePeer(slot);

            self.abandonPendingSends(slot);

            const torrent_id = peer.torrent_id;
            const embedded_completions = peerEmbeddedCompletionCount(peer);
            if (embedded_completions > 0) {
                const fd = peer.fd;
                const transport = peer.transport;
                peer.state = .disconnecting;
                peer.disconnecting_completions = embedded_completions;
                if (fd >= 0) {
                    if (transport == .tcp) {
                        self.shutdownPeerFd(fd);
                    }
                    peer.fd = -1;
                    self.io.closeSocket(fd);
                }
            } else {
                self.cleanupPeer(slot, peer);
                peer.* = Peer{};
            }
            if (self.peer_count > 0) self.peer_count -= 1;

            if (self.peerCountForTorrent(torrent_id) == 0) {
                if (self.getTorrentContext(torrent_id)) |tc| {
                    tc.current_dl_speed = 0;
                    tc.current_ul_speed = 0;
                    tc.last_dl_bytes = 0;
                    tc.last_ul_bytes = 0;
                    tc.last_speed_check = 0;
                }
            }
        }

        fn peerEmbeddedCompletionCount(peer: *const Peer) u8 {
            var count: u8 = 0;
            if (peer.connect_pending) count += 1;
            if (peer.recv_pending) count += 1;
            if (peer.untracked_send_pending) count += 1;
            return count;
        }

        pub fn completeDisconnectingPeerCompletion(self: *Self, slot: u16) void {
            const peer = &self.peers[slot];
            if (peer.state != .disconnecting) return;
            if (peer.disconnecting_completions > 0) {
                peer.disconnecting_completions -= 1;
            }
            if (peer.disconnecting_completions != 0) return;

            self.cleanupPeer(slot, peer);
            peer.* = Peer{};
        }

        // ── Run loop ───────────────────────────────────────────

        pub fn run(self: *Self) !void {
            const signal = @import("signal.zig");
            while (self.running and !(if (self.getTorrentContext(0)) |tc| if (tc.piece_tracker) |pt| pt.isComplete() else false else false)) {
                if (signal.isShutdownRequested()) {
                    self.running = false;
                    break;
                }
                try self.tick();
                if (self.peer_count == 0) break;
            }
        }

        pub fn pumpLogs(self: *Self) void {
            if (self.log_output) |out| {
                const failed = out.failed;
                const retrying = out.journalRetrying();
                const recoveries = out.retry.recoveries;
                out.pump(&self.io, self.clock);
                if (out.journalRetrying()) {
                    if (!failed and out.failed) {
                        _ = self.status_log.add(self.clock.now(), .critical, "All daemon log outputs are unavailable. Varuna will retry the journal automatically.", .{});
                    } else if (!retrying) {
                        _ = self.status_log.add(self.clock.now(), .warning, "Journal logging interrupted. Varuna will retry automatically.", .{});
                    }
                } else if (out.failed and (!failed or retrying)) {
                    _ = self.status_log.add(self.clock.now(), .critical, "All daemon log outputs failed. Check the configured destinations, then restart to resume logging.", .{});
                } else if (out.retry.recoveries != recoveries) {
                    _ = self.status_log.add(self.clock.now(), .info, "Journal logging resumed.", .{});
                }
            }
        }

        pub fn tick(self: *Self) !void {
            const was_draining = self.draining;
            self.wireDiskWatchdog();
            self.disk_watchdog.expire(&self.io, self.clock.monotonicMs());
            if (self.api_server) |server| server.dispatchDeferredRequests();

            // Check if ban list was updated by API handlers
            if (self.ban_list_dirty.swap(false, .acquire)) {
                self.enforceBans();
            }

            // Not earlier, because the backend must not move from here on.
            if (self.hasher) |h| if (!h.hasWaker()) h.setWaker(self.io.waker());
            self.closeRetiredStores();
            self.data_files.pump();
            file_space_mod.step(self);
            self.retryStalledSends();
            peer_policy.processHashResults(self);
            hash_messages.tick(self);
            peer_policy.checkPeerTimeouts(self);
            peer_policy.checkReannounce(self);
            peer_policy.recalculateUnchokes(self);
            seed_handler.serveWaitingRequests(self);
            peer_policy.tryAssignPieces(self);
            web_seed_handler.tryAssignWebSeedPieces(self);
            have.tellPeers(self);
            peer_policy.updateSpeedCounters(self);
            peer_policy.sendKeepAlives(self);
            peer_policy.checkPex(self);
            peer_policy.checkPartialSeed(self);
            self.tick_proxy_udp();
            utp_handler.utpTick(self);
            dht_handler.dhtTick(self);
            self.checkSource();
            if (self.source.trouble != null) self.has_external_inbound_peer = false;
            self.processPeerCandidates();
            self.startWantedUtpListener();
            if (self.http_executor) |he| he.tick();
            if (self.udp_tracker_executor) |ute| ute.tick();
            self.tickMetadataFetches();
            self.fillRechecks();
            if (self.download_pool.payload_count != 0) self.download_pool.trim(self.allocator, self.clock.now());

            self.pumpLogs();

            // Send what the passes above queued before the ring blocks. A
            // completed hash check (skip_checking) or a waiting request that
            // got upload tokens has its blocks in `queued_responses`; without
            // this they would wait the whole idle timeout before leaving.
            seed_handler.flushQueuedResponses(self);

            // Block on the io_interface ring — every active op type lives
            // there (peer recv/send/connect/socket, accept, disk r/w,
            // timer, signal poll, HTTP/RPC/metadata/uTP/UDP tracker).
            // Callbacks fire from inside the tick.
            self.io.tick(1) catch |err| {
                log.warn("io tick (wait)", .{ .reason = err });
            };

            // Batch-send any queued piece block responses
            seed_handler.flushQueuedResponses(self);

            // Drain any io_interface CQEs that were produced by callbacks
            // re-arming during the dispatch above (e.g. peer_steps.receiveMore
            // chained from a body-recv callback).
            self.io.flush() catch |err| {
                log.warn("io tick (post-flush)", .{ .reason = err });
            };

            // Graceful shutdown drain check. Not in the pass in which it began:
            // the main loop has yet to say goodbye to the trackers.
            if (was_draining) {
                // What just arrived must reach the disk too. A torrent whose
                // sync fails has nothing in flight and does not hold up the exit.
                const transfers_done = !self.hasPendingTransferWork();
                if (transfers_done) _ = self.submitShutdownSync();
                const goodbyes_done = self.goodbyes_in_flight == 0 or self.clock.now() >= self.goodbye_deadline;
                if (transfers_done and goodbyes_done and !self.anySyncInFlight()) {
                    log.info("drain complete, all in-flight transfers finished", .{});
                    const signal = @import("signal.zig");
                    signal.requestShutdown();
                    self.running = false;
                } else if (self.clock.now() >= self.drain_deadline) {
                    log.info("transfer drain ended; starting final shutdown", .{});
                    const signal = @import("signal.zig");
                    signal.requestShutdown();
                    self.running = false;
                }
            }
        }

        /// Returns true if there is in-flight transfer work that should complete
        /// before a graceful shutdown. Checks pending disk writes, hasher work,
        /// and peers with active piece downloads.
        pub fn hasPendingTransferWork(self: *Self) bool {
            // Pending disk writes
            if (self.pending_writes.count() > 0) return true;

            // Hasher has pending jobs or results, or async Merkle reads in flight
            if (self.merkle_jobs_running > 0) return true;
            if (self.hasher) |h| {
                if (h.hasPendingWork()) return true;
            }

            // Peers with in-flight piece downloads
            for (self.active_peer_slots.items) |slot| {
                const peer = &self.peers[slot];
                if (peer.current_piece != null) return true;
            }

            return false;
        }

        /// Submit a timeout SQE so that submit_and_wait returns even if
        /// no I/O completes. This allows the caller to do periodic work.
        pub fn submitTimeout(self: *Self, timeout_ns: u64) !void {
            if (self.timeout_pending) return; // previous timeout still in flight
            self.timeout_pending = true;
            errdefer self.timeout_pending = false;
            try self.io.timeout(
                .{ .ns = timeout_ns },
                &self.wake_timeout_completion,
                self,
                wakeTimeoutComplete,
            );
        }

        fn wakeTimeoutComplete(
            userdata: ?*anyopaque,
            _: *io_interface.Completion,
            _: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *Self = @ptrCast(@alignCast(userdata.?));
            self.timeout_pending = false;
            return .disarm;
        }

        // ── io.timeout-based one-shot timers ────────────────────

        /// Schedule a one-shot timer that fires `delay_ms` milliseconds from now.
        /// When the timer fires, `callback(context)` is invoked from the event
        /// loop thread during CQE dispatch.
        pub fn scheduleTimer(self: *Self, delay_ms: u64, context: *anyopaque, callback: *const fn (*anyopaque) void) !void {
            const now_ms = nowMonotonicMs();
            const fire_at_ms: i64 = now_ms +| @as(i64, @intCast(@min(delay_ms, std.math.maxInt(i63))));

            try self.timer_callbacks.append(self.allocator, .{
                .fire_at_ms = fire_at_ms,
                .context = context,
                .callback = callback,
            });

            self.armNextTimer();
        }

        /// Arm `tick_timeout_completion` against the earliest pending callback's
        /// deadline. If a timeout is already in flight we leave it; the next
        /// callback dispatch (`tickTimeoutComplete`) re-arms with the up-to-date
        /// soonest deadline, which is sufficient because `fireExpiredTimers`
        /// drains *all* expired entries every wakeup.
        fn armNextTimer(self: *Self) void {
            if (self.timer_callbacks.items.len == 0) return;
            if (self.timer_pending) return; // CQE will fire fireExpiredTimers + re-arm.

            // Find earliest deadline.
            var earliest_ms: i64 = std.math.maxInt(i64);
            for (self.timer_callbacks.items) |cb| {
                if (cb.fire_at_ms < earliest_ms) earliest_ms = cb.fire_at_ms;
            }

            const now_ms = nowMonotonicMs();
            const delta_ms: i64 = @max(earliest_ms - now_ms, 1); // at least 1ms
            const ns: u64 = @as(u64, @intCast(delta_ms)) * std.time.ns_per_ms;

            self.io.timeout(
                .{ .ns = ns },
                &self.tick_timeout_completion,
                self,
                tickTimeoutComplete,
            ) catch |err| {
                log.warn("io.timeout submit", .{ .reason = err });
                return;
            };
            self.timer_pending = true;
        }

        /// Callback for `tick_timeout_completion`. Fires expired timers and
        /// re-arms the completion if more callbacks remain.
        fn tickTimeoutComplete(
            userdata: ?*anyopaque,
            _: *io_interface.Completion,
            _: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *Self = @ptrCast(@alignCast(userdata.?));
            self.timer_pending = false;
            self.fireExpiredTimers();
            return .disarm;
        }

        /// Fire all timer callbacks whose deadline has passed, then re-arm
        /// for the next pending timer (if any).
        fn fireExpiredTimers(self: *Self) void {
            const now_ms = nowMonotonicMs();

            var i: usize = 0;
            while (i < self.timer_callbacks.items.len) {
                if (self.timer_callbacks.items[i].fire_at_ms <= now_ms) {
                    const cb = self.timer_callbacks.swapRemove(i);
                    cb.callback(cb.context);
                    // don't increment i -- swapRemove moved the last element here
                } else {
                    i += 1;
                }
            }

            // Re-arm for next pending timer
            if (self.timer_callbacks.items.len > 0) {
                self.armNextTimer();
            }
        }

        /// Return the current monotonic clock in milliseconds.
        /// Uses CLOCK_MONOTONIC to match the timerfd clock source.
        fn nowMonotonicMs() i64 {
            const ts = posix.clock_gettime(.MONOTONIC) catch return 0;
            return @as(i64, @intCast(ts.sec)) * std.time.ms_per_s + @divFloor(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
        }

        pub fn stop(self: *Self) void {
            self.running = false;
        }

        // ── Per-torrent durability sync ──────────────────────────

        /// Per-submission tracking for an in-flight `submitTorrentSync`.
        /// Heap-allocated when the sweep starts; freed when the last
        /// fsync CQE lands. The completions slab lives alongside so a
        /// single allocation pair drops at the end.
        ///
        /// Why a heap-allocated context instead of a stack one: the
        /// callback can fire long after the submitter returns (we don't
        /// block on `io.tick` like `PieceStore.sync` does), so the ctx
        /// must outlive the call frame.
        const TorrentSyncCtx = struct {
            el: *Self,
            torrent_id: TorrentId,
            pending: u32,
            /// Snapshot of `dirty_writes_since_sync` at submit time. On
            /// successful drain we subtract this (saturating at 0)
            /// rather than zeroing — writes that completed *during*
            /// the fsync sweep are still un-fsync'd and should remain
            /// dirty for the next sync sweep to flush.
            dirty_snapshot: u32,
            /// Number of pending resume-completion pieces covered by this
            /// sweep. Pieces appended after submission remain pending.
            pending_resume_snapshot_len: usize,
            /// First fsync error seen across the sweep, and its file.
            first_error: ?anyerror = null,
            failed_file: ?u32 = null,
            timed_out: bool = false,
            completions: []SyncFile,

            // The set of dirty files can change before the callbacks arrive.
            const SyncFile = struct {
                completion: io_interface.Completion = .{},
                watch: disk_deadline.Watch = .{},
                index: u32 = undefined,
                device: ?disk_failure.StorageDevice = null,
                owner: *TorrentSyncCtx = undefined,
                sched_charge: disk_scheduler.Charge = .{},
            };

            fn noteError(ctx: *TorrentSyncCtx, err: anyerror, file_index: u32) void {
                // A sweep cut short by a full queue may still hit a real error.
                if (ctx.first_error) |first| if (disk_failure.classify(first) != .busy) return;
                ctx.first_error = err;
                ctx.failed_file = file_index;
            }
        };

        fn torrentSyncTimeout(userdata: ?*anyopaque) void {
            const file: *TorrentSyncCtx.SyncFile = @ptrCast(@alignCast(userdata.?));
            const ctx = file.owner;
            const self = ctx.el;
            ctx.timed_out = true;
            ctx.noteError(error.DiskIoTimeout, file.index);
            const failure: disk_failure.Failure = .{
                .operation = .sync,
                .err = error.DiskIoTimeout,
                .file_index = file.index,
            };
            if (self.getTorrentContext(ctx.torrent_id) != null) {
                disk_io.failTorrent(self, ctx.torrent_id, failure);
            } else if (file.device) |device| {
                disk_io.failDeviceFrom(self, device, failure, null, @as(u64, ctx.torrent_id));
            }
        }

        /// Submit one async fsync per open file in `tc.shared_fds` for
        /// the given torrent, datasync mode (skip metadata, like the
        /// existing `PieceStore.sync` shape). The sweep is fire-and-
        /// forget at the call-site level: the per-fsync CQEs land later
        /// and the last one frees the heap-allocated context, clears
        /// `tc.sync_in_flight`, and decrements `dirty_writes_since_sync`
        /// by the snapshotted count.
        ///
        /// Idempotent: if a sweep is already in flight for this torrent
        /// (`tc.sync_in_flight`), returns immediately so periodic timer
        /// + completion-hook + shutdown drain don't pile parallel
        /// fsyncs on the same fds. Also returns if `dirty_writes_since_sync`
        /// is zero (nothing to flush).
        ///
        /// Caller may pass `force_even_if_clean = true` to fsync regardless
        /// of dirty count — used by the shutdown drain so a clean torrent
        /// still flushes any earlier-session pagecache before exit.
        pub fn submitTorrentSync(
            self: *Self,
            torrent_id: TorrentId,
            force_even_if_clean: bool,
        ) void {
            self.wireDiskWatchdog();
            const tc = self.getTorrentContext(torrent_id) orelse return;
            if (tc.sync_in_flight or tc.disk.failure != null) return;
            if (!force_even_if_clean and tc.dirty_writes_since_sync == 0) return;

            // Eviction syncs dirty handles before closing them.
            var open_count: u32 = 0;
            for (tc.shared_fds) |fd| {
                if (self.data_files.needsSync(fd)) open_count += 1;
            }
            if (open_count == 0 and (self.data_files.limit == 0 or tc.dirty_writes_since_sync == 0)) return;

            const completions = self.allocator.alloc(TorrentSyncCtx.SyncFile, open_count) catch |err| {
                log.warn("cannot allocate sync completions", .{ .torrent_id = torrent_id, .reason = err });
                return;
            };
            @memset(completions, .{});

            const ctx = self.allocator.create(TorrentSyncCtx) catch |err| {
                log.warn("cannot allocate sync context", .{ .torrent_id = torrent_id, .reason = err });
                self.allocator.free(completions);
                return;
            };
            ctx.* = .{
                .el = self,
                .torrent_id = torrent_id,
                .pending = open_count,
                .dirty_snapshot = tc.dirty_writes_since_sync,
                .pending_resume_snapshot_len = tc.pending_resume_durability.items.len,
                .completions = completions,
            };
            self.syncing_torrents.append(self.allocator, torrent_id) catch |err| {
                log.warn("cannot track sync torrent", .{ .torrent_id = torrent_id, .reason = err });
                self.allocator.free(completions);
                self.allocator.destroy(ctx);
                return;
            };
            tc.sync_in_flight = true;
            self.syncs_in_flight += 1;

            var i: usize = 0;
            for (tc.shared_fds, 0..) |fd, index| {
                if (!self.data_files.needsSync(fd)) continue;
                completions[i].index = @intCast(index);
                completions[i].device = disk_io.deviceForFile(self, tc, @intCast(index));
                completions[i].owner = ctx;
                const now_ms = self.clock.monotonicMs();
                const domain = self.disk_scheduler.resolve(completions[i].device, now_ms);
                if (domain != 0) {
                    self.disk_scheduler.admitUnconditional(domain, .write, 1, now_ms);
                    completions[i].sched_charge = .{
                        .domain = domain,
                        .generation = self.disk_scheduler.domains[domain].generation,
                        .spans = 1,
                    };
                }
                self.data_files.submitWatched(
                    &self.io,
                    .{ .fsync = .{ .fd = fd, .datasync = true } },
                    &completions[i].completion,
                    ctx,
                    torrentSyncCallback,
                    &completions[i].watch,
                    &self.disk_watchdog,
                    &completions[i],
                    torrentSyncTimeout,
                    &self.clock,
                    .{ .device = completions[i].device, .lane = .write },
                ) catch |err| {
                    self.releaseSyncCharge(&completions[i].sched_charge);
                    log.warn("failed to submit fsync", .{ .torrent_id = torrent_id, .fd = fd, .reason = err });
                    ctx.noteError(err, completions[i].index);
                    ctx.pending -= 1;
                };
                i += 1;
            }

            // If every submit failed before arming any completion, the
            // pending counter is already at 0 — clean up here since the
            // callback will never fire.
            if (ctx.pending == 0) finishTorrentSync(ctx);
        }

        fn releaseSyncCharge(self: *Self, charge: *disk_scheduler.Charge) void {
            if (charge.domain == 0) return;
            self.disk_scheduler.releaseCharged(charge.*, .write);
            charge.* = .{};
        }

        fn torrentSyncCallback(
            userdata: ?*anyopaque,
            completion: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const ctx: *TorrentSyncCtx = @ptrCast(@alignCast(userdata.?));
            std.debug.assert(ctx.pending > 0);
            ctx.pending -= 1;
            const file: *TorrentSyncCtx.SyncFile = @fieldParentPtr("completion", completion);
            ctx.el.releaseSyncCharge(&file.sched_charge);
            switch (result) {
                .fsync => |r| _ = r catch |err| {
                    if (ctx.timed_out) {
                        ctx.noteError(error.DiskIoTimeout, file.index);
                    } else {
                        ctx.noteError(err, file.index);
                    }
                    log.warn("fsync failed", .{ .torrent_id = ctx.torrent_id, .reason = err });
                },
                else => {
                    // Defensive: an unexpected result variant means a
                    // backend mis-routed our completion. Log and
                    // continue draining so we don't deadlock the ctx
                    // refcount.
                    log.warn("unexpected sync result variant", .{ .torrent_id = ctx.torrent_id });
                },
            }

            if (ctx.pending == 0) finishTorrentSync(ctx);
            return .disarm;
        }

        fn finishTorrentSync(ctx: *TorrentSyncCtx) void {
            const self = ctx.el;
            defer {
                self.syncs_in_flight -= 1;
                if (std.mem.findScalar(TorrentId, self.syncing_torrents.items, ctx.torrent_id)) |slot| {
                    _ = self.syncing_torrents.swapRemove(slot);
                }
                self.allocator.free(ctx.completions);
                self.allocator.destroy(ctx);
            }
            const tc = self.getTorrentContext(ctx.torrent_id) orelse {
                self.resumeLastSync(ctx.torrent_id, ctx.first_error);
                return;
            };
            tc.sync_in_flight = false;

            if (ctx.timed_out) {
                disk_io.failTorrent(self, ctx.torrent_id, .{
                    .operation = .sync,
                    .err = error.DiskIoTimeout,
                    .file_index = ctx.failed_file,
                });
                return;
            }

            if (ctx.first_error) |err| {
                // The sweep never reached the disk: the next one covers the
                // same pieces.
                if (disk_failure.classify(err) == .busy) return;
                // Any other error may have lost writes that no later fsync
                // will report. The pieces stay in `pending_resume_durability`,
                // so the session knows which ones to verify.
                disk_io.failTorrent(self, ctx.torrent_id, .{
                    .operation = .sync,
                    .err = err,
                    .file_index = ctx.failed_file,
                });
                return;
            }

            const pending = &tc.pending_resume_durability;
            const ready_count = @min(ctx.pending_resume_snapshot_len, pending.items.len);
            tc.durable_resume_pieces.appendSlice(self.allocator, pending.items[0..ready_count]) catch |err| {
                log.warn("cannot queue durable resume state", .{ .torrent_id = ctx.torrent_id, .reason = err });
                return;
            };
            pending.replaceRangeAssumeCapacity(0, ready_count, &.{});
            if (ready_count > 0) tc.pending_resume_gen +%= 1;
            // Writes that completed during the sweep stay dirty.
            tc.dirty_writes_since_sync -|= ctx.dirty_snapshot;
        }

        /// The sync of a torrent that leaves the event loop. It has its own
        /// copies, because the torrent context goes away at once.
        const LastSync = struct {
            el: *Self,
            torrent_id: TorrentId,
            /// Null once `cancelLastSync` was called.
            owner: ?*anyopaque,
            on_synced: *const fn (owner: *anyopaque, pieces: []const u32) void,
            pieces: []u32,
            files: []LastSyncFile,
            pending: u32 = 0,
            failed: bool = false,
            /// An earlier sweep of the same files still runs. The kernel reports
            /// a lost write only once, perhaps to that sweep, so its result
            /// must be known first.
            waiting: bool,

            const LastSyncFile = struct {
                last: *LastSync = undefined,
                fd: posix.fd_t = -1,
                index: u32 = 0,
                device: ?disk_failure.StorageDevice = null,
                completion: io_interface.Completion = .{},
                watch: disk_deadline.Watch = .{},
                sched_charge: disk_scheduler.Charge = .{},
            };

            const OpenFile = struct {
                fd: posix.fd_t,
                index: u32,
                device: ?disk_failure.StorageDevice,
            };

            fn submit(self: *LastSync) void {
                std.debug.assert(self.pending == 0);
                self.waiting = false;
                self.el.wireDiskWatchdog();
                // Held so that the loop cannot free `self`.
                self.pending = 1;
                for (self.files) |*file| {
                    self.pending += 1;
                    const now_ms = self.el.clock.monotonicMs();
                    const domain = self.el.disk_scheduler.resolve(file.device, now_ms);
                    if (domain != 0) {
                        self.el.disk_scheduler.admitUnconditional(domain, .write, 1, now_ms);
                        file.sched_charge = .{
                            .domain = domain,
                            .generation = self.el.disk_scheduler.domains[domain].generation,
                            .spans = 1,
                        };
                    }
                    self.el.data_files.submitWatched(
                        &self.el.io,
                        .{ .fsync = .{ .fd = file.fd, .datasync = true } },
                        &file.completion,
                        self,
                        onFsync,
                        &file.watch,
                        &self.el.disk_watchdog,
                        file,
                        onFsyncTimeout,
                        &self.el.clock,
                        .{ .device = file.device, .lane = .write },
                    ) catch |err| {
                        self.el.releaseSyncCharge(&file.sched_charge);
                        log.warn("failed to submit last fsync", .{ .torrent_id = self.torrent_id, .reason = err });
                        self.failed = true;
                        self.pending -= 1;
                    };
                }
                self.release();
            }

            fn onFsyncTimeout(userdata: ?*anyopaque) void {
                const file: *LastSyncFile = @ptrCast(@alignCast(userdata.?));
                const self = file.last;
                self.failed = true;
                const el = self.el;
                const failure: disk_failure.Failure = .{
                    .operation = .sync,
                    .err = error.DiskIoTimeout,
                    .file_index = file.index,
                };
                if (el.getTorrentContext(self.torrent_id) != null) {
                    disk_io.failTorrent(el, self.torrent_id, failure);
                } else if (file.device) |device| {
                    disk_io.failDeviceFrom(el, device, failure, null, @as(u64, self.torrent_id));
                }
            }

            fn onFsync(userdata: ?*anyopaque, completion: *io_interface.Completion, result: io_interface.Result) io_interface.CallbackAction {
                const self: *LastSync = @ptrCast(@alignCast(userdata.?));
                const file: *LastSyncFile = @fieldParentPtr("completion", completion);
                self.el.releaseSyncCharge(&file.sched_charge);
                result.fsync catch |err| {
                    log.warn("last fsync failed", .{ .torrent_id = self.torrent_id, .reason = err });
                    self.failed = true;
                };
                self.release();
                return .disarm;
            }

            fn release(self: *LastSync) void {
                std.debug.assert(self.pending > 0);
                self.pending -= 1;
                if (self.pending == 0) self.finish();
            }

            fn finish(self: *LastSync) void {
                const el = self.el;
                const index = std.mem.findScalar(*LastSync, el.last_syncs.items, self).?;
                _ = el.last_syncs.swapRemove(index);
                el.syncs_in_flight -= 1;
                if (!self.failed) if (self.owner) |owner| self.on_synced(owner, self.pieces);
                self.destroy();
            }

            fn destroy(self: *LastSync) void {
                const allocator = self.el.allocator;
                allocator.free(self.pieces);
                allocator.free(self.files);
                allocator.destroy(self);
            }
        };

        /// Sync the files of a torrent once more. Call this just before
        /// `removeTorrent`, and close the files with `closeStore`. `on_synced`
        /// gets the pieces that no sync had covered. It is not called if the
        /// sync fails or cannot start: the caller must have those pieces noted
        /// as unverified already.
        pub fn startLastSync(
            self: *Self,
            torrent_id: TorrentId,
            owner: *anyopaque,
            on_synced: *const fn (owner: *anyopaque, pieces: []const u32) void,
        ) !void {
            self.wireDiskWatchdog();
            const tc = self.getTorrentContext(torrent_id) orelse return;
            if (tc.pending_resume_durability.items.len == 0 or tc.disk.failure != null) return;

            const allocator = self.allocator;
            const pieces = try allocator.dupe(u32, tc.pending_resume_durability.items);
            errdefer allocator.free(pieces);
            var open_files: std.ArrayList(LastSync.OpenFile) = .empty;
            defer open_files.deinit(allocator);
            for (tc.shared_fds, 0..) |fd, index| {
                if (!self.data_files.needsSync(fd)) continue;
                try open_files.append(allocator, .{
                    .fd = fd,
                    .index = @intCast(index),
                    .device = disk_io.deviceForFile(self, tc, @intCast(index)),
                });
            }
            const files = try allocator.alloc(LastSync.LastSyncFile, open_files.items.len);
            errdefer allocator.free(files);
            @memset(files, .{});
            const last = try allocator.create(LastSync);
            errdefer allocator.destroy(last);
            last.* = .{
                .el = self,
                .torrent_id = torrent_id,
                .owner = owner,
                .on_synced = on_synced,
                .pieces = pieces,
                .files = files,
                .waiting = tc.sync_in_flight,
                // Without an open file nothing proves that the pieces are safe.
                .failed = files.len == 0 and self.data_files.limit == 0,
            };
            for (files, open_files.items) |*file, open| {
                file.* = .{
                    .last = last,
                    .fd = open.fd,
                    .index = open.index,
                    .device = open.device,
                };
            }
            try self.last_syncs.append(allocator, last);
            self.syncs_in_flight += 1;
            if (!last.waiting) last.submit();
        }

        /// `owner` starts again or goes away.
        pub fn cancelLastSync(self: *Self, owner: *anyopaque) void {
            for (self.last_syncs.items) |last| if (last.owner == owner) {
                last.owner = null;
            };
        }

        /// The sweep that ran when the torrent left has ended. The id is not
        /// in use again, see `takeFreeTorrentId`.
        fn resumeLastSync(self: *Self, torrent_id: TorrentId, earlier_error: ?anyerror) void {
            for (self.last_syncs.items) |last| {
                if (last.torrent_id != torrent_id or !last.waiting) continue;
                // A fatal error from the earlier sweep (including a timed-out
                // hung disk) must not submit a second fsync onto that disk.
                if (earlier_error) |err| if (disk_failure.classify(err) != .busy) {
                    last.failed = true;
                    last.waiting = false;
                    const slot = std.mem.findScalar(*LastSync, self.last_syncs.items, last).?;
                    _ = self.last_syncs.swapRemove(slot);
                    self.syncs_in_flight -= 1;
                    last.destroy();
                    return;
                };
                return last.submit();
            }
        }

        pub fn markPieceAwaitingDurability(
            self: *Self,
            torrent_id: TorrentId,
            piece_index: u32,
        ) !void {
            const tc = self.getTorrentContext(torrent_id) orelse return error.TorrentNotFound;
            tc.dirty_writes_since_sync +|= 1;
            try tc.pending_resume_durability.append(self.allocator, piece_index);
            tc.pending_resume_gen +%= 1;
        }

        pub fn drainDurableResumePieces(
            self: *Self,
            torrent_id: TorrentId,
            allocator: std.mem.Allocator,
            out: *std.ArrayList(u32),
        ) !void {
            const tc = self.getTorrentContext(torrent_id) orelse return error.TorrentNotFound;
            if (tc.durable_resume_pieces.items.len == 0) return;
            try out.appendSlice(allocator, tc.durable_resume_pieces.items);
            tc.durable_resume_pieces.clearRetainingCapacity();
        }

        /// Schedule the periodic torrent-sync sweep. Self-rescheduling:
        /// each fire iterates every torrent and submits a sync sweep
        /// for those with `dirty_writes_since_sync > 0`, then re-arms
        /// the timer. Idempotent — repeated calls don't stack timers
        /// thanks to the `sync_timer_armed` flag.
        ///
        /// Called once from the daemon's startup path after the
        /// EventLoop is fully wired. Stops re-arming itself when the
        /// loop enters drain (`self.draining = true`); the shutdown
        /// path runs its own final sync sweep through `submitTorrentSync`.
        pub fn startPeriodicSync(self: *Self) void {
            if (self.sync_timer_armed) return;
            self.armPeriodicSync();
        }

        fn armPeriodicSync(self: *Self) void {
            if (self.draining) return;
            self.scheduleTimer(self.sync_timer_interval_ms, self, periodicSyncFire) catch |err| {
                log.warn("periodic sync arm failed", .{ .reason = err });
                self.sync_timer_armed = false;
                return;
            };
            self.sync_timer_armed = true;
        }

        fn periodicSyncFire(ctx: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.sync_timer_armed = false;

            // Stop self-rearming once we're draining — the shutdown path
            // submits its own sync sweep that includes every dirty torrent.
            if (self.draining) return;

            for (self.torrents.items) |maybe_tc| {
                if (maybe_tc) |tc| {
                    if (tc.active and tc.dirty_writes_since_sync > 0 and !tc.sync_in_flight) {
                        self.submitTorrentSync(tc.id, false);
                    }
                }
            }

            // Re-arm for the next interval.
            self.armPeriodicSync();
        }

        /// Submit a sync sweep for every torrent. Used by the shutdown
        /// drain path so any pieces that landed in the pagecache during
        /// the session reach disk before fds close. Returns the number
        /// of sweeps submitted so the caller can decide whether to tick
        /// the ring waiting for completions.
        pub fn submitShutdownSync(self: *Self) u32 {
            var submitted: u32 = 0;
            for (self.torrents.items) |maybe_tc| {
                if (maybe_tc) |tc| {
                    if (tc.dirty_writes_since_sync > 0 and !tc.sync_in_flight) {
                        self.submitTorrentSync(tc.id, false);
                        submitted += 1;
                    }
                }
            }
            return submitted;
        }

        /// True iff any torrent has an in-flight sync sweep. Used by
        /// `deinit` to drain shutdown syncs before closing fds.
        pub fn anySyncInFlight(self: *const Self) bool {
            return self.syncs_in_flight > 0;
        }

        /// Process completed hash results from the background hasher.
        /// Public wrapper for external callers (e.g. torrent_session).
        pub fn processHashResults(self: *Self) void {
            peer_policy.processHashResults(self);
        }

        // ── Async piece recheck ────────────────────────────

        /// Start an asynchronous piece recheck for a torrent.
        /// The recheck runs concurrently with normal event loop operation,
        /// using io_uring reads and the background hasher thread pool.
        /// Multiple rechecks may run in parallel for different torrents.
        /// `caller_ctx` is an opaque pointer stored on the AsyncRecheck for
        /// the on_complete callback to retrieve its parent object.
        pub fn startRecheck(
            self: *Self,
            session: *const @import("../torrent/session.zig").Session,
            fds: []const posix.fd_t,
            torrent_id: TorrentId,
            known_complete: ?*const Bitfield,
            on_complete: ?*const fn (*AsyncRecheck) void,
            caller_ctx: ?*anyopaque,
        ) !void {
            return self.startRecheckOf(session, fds, &.{}, torrent_id, known_complete, null, on_complete, caller_ctx);
        }

        /// Like `startRecheck`, but read exactly the pieces in `candidates`,
        /// even known ones. Pieces in neither set are reported as missing.
        pub fn startRecheckOf(
            self: *Self,
            session: *const @import("../torrent/session.zig").Session,
            fds: []const posix.fd_t,
            file_devices: []const ?disk_failure.StorageDevice,
            torrent_id: TorrentId,
            known_complete: ?*const Bitfield,
            candidates: ?*const Bitfield,
            on_complete: ?*const fn (*AsyncRecheck) void,
            caller_ctx: ?*anyopaque,
        ) !void {
            return self.startRecheckInternal(session, fds, file_devices, torrent_id, known_complete, candidates, on_complete, caller_ctx, null);
        }

        /// Like `startRecheckOf`, but for a live recheck attached to
        /// `owner_torrent_id`. Share that torrent's origin key so concurrent
        /// recheck and disk-op timeouts cannot confirm a multi-device pool.
        pub fn startLiveRecheckOf(
            self: *Self,
            session: *const @import("../torrent/session.zig").Session,
            fds: []const posix.fd_t,
            file_devices: []const ?disk_failure.StorageDevice,
            torrent_id: TorrentId,
            known_complete: ?*const Bitfield,
            candidates: ?*const Bitfield,
            on_complete: ?*const fn (*AsyncRecheck) void,
            caller_ctx: ?*anyopaque,
        ) !void {
            return self.startRecheckInternal(session, fds, file_devices, torrent_id, known_complete, candidates, on_complete, caller_ctx, torrent_id);
        }

        fn startRecheckInternal(
            self: *Self,
            session: *const @import("../torrent/session.zig").Session,
            fds: []const posix.fd_t,
            file_devices: []const ?disk_failure.StorageDevice,
            torrent_id: TorrentId,
            known_complete: ?*const Bitfield,
            candidates: ?*const Bitfield,
            on_complete: ?*const fn (*AsyncRecheck) void,
            caller_ctx: ?*anyopaque,
            owner_torrent_id: ?TorrentId,
        ) !void {
            if (self.is_deiniting) return error.Canceled;
            self.wireDiskWatchdog();
            const h = self.hasher orelse return error.NoHasher;

            const rc = try AsyncRecheck.create(
                self.allocator,
                session,
                fds,
                &self.io,
                h,
                torrent_id,
                known_complete,
                on_complete,
                caller_ctx,
            );
            // Reserve slots for every active and ending recheck plus this
            // one so destroying them together cannot fail open on OOM.
            self.ending_rechecks.ensureTotalCapacity(
                self.allocator,
                self.ending_rechecks.items.len + self.rechecks.items.len + 1,
            ) catch |err| {
                rc.destroy();
                return err;
            };
            rc.file_devices = file_devices;
            rc.owner_torrent_id = owner_torrent_id;
            // Rechecks at startup run before the torrent has an id, so hash
            // results are routed by this one.
            rc.id = self.next_recheck_id;
            self.next_recheck_id +%= 1;
            rc.candidates = candidates;
            rc.watchdog = &self.disk_watchdog;
            rc.scheduler = &self.disk_scheduler;
            rc.clock = &self.clock;
            rc.event_loop = self;
            self.recheck_budget.admission = .{ .context = self, .ready = canVerifyRecheck };
            rc.budget = &self.recheck_budget;
            rc.data_files = &self.data_files;
            rc.open_count = &self.open_rechecks;
            self.open_rechecks += 1;
            self.rechecks.append(self.allocator, rc) catch |err| {
                self.destroyRecheck(rc);
                return err;
            };
            rc.start();
        }

        /// Count every possible producer before admitting more I/O. Reads
        /// already hashing can be counted twice. This only defers new work.
        pub fn verificationRoom(self: *const Self) usize {
            const h = self.hasher orelse return std.math.maxInt(usize);
            var room = h.verifyRoom() -| self.downloading_pieces.count() -| self.pending_reads.items.len -| self.recheck_budget.reads;
            if (self.download_budget.web_reserved != 0) {
                for (&self.web_seed_slots) |*slot| room -|= slot.piece_count;
            }
            return room;
        }

        fn canVerifyRecheck(context: *anyopaque) bool {
            const self: *Self = @ptrCast(@alignCast(context));
            return self.verificationRoom() != 0;
        }

        /// Give the room in the budget to rechecks that want it. The starting
        /// point rotates after a recheck makes progress so multiple rechecks on
        /// one domain share admission grants instead of always favoring 0.
        fn fillRechecks(self: *Self) void {
            var scanned: usize = 0;
            var offset: usize = 0;
            var start: usize = if (self.rechecks.items.len > 0)
                self.recheck_fill_cursor % self.rechecks.items.len
            else
                0;
            while (scanned < self.rechecks.items.len and self.recheck_budget.hasRoom()) : (scanned += 1) {
                const old_len = self.rechecks.items.len;
                if (old_len == 0) break;
                if (start >= old_len) start = self.recheck_fill_cursor % old_len;
                const idx = (start + offset) % old_len;
                const rc = self.rechecks.items[idx];
                const progressed = rc.fillWithProgress();
                const new_len = self.rechecks.items.len;
                if (new_len == 0) break;
                if (new_len < old_len) {
                    self.recheck_fill_cursor = idx % new_len;
                    start = self.recheck_fill_cursor;
                    offset = 0;
                } else {
                    if (progressed) self.recheck_fill_cursor = (idx + 1) % new_len;
                    offset += 1;
                }
            }
        }

        /// Whether a recheck of the torrent of `session` still runs.
        pub fn isRechecking(self: *const Self, session: *const @import("../torrent/session.zig").Session) bool {
            for (self.rechecks.items) |rc| if (rc.session == session) return true;
            return false;
        }

        fn destroyRecheck(self: *Self, rc: *AsyncRecheck) void {
            if (rc.destroy_requested) {
                rc.destroy();
                return;
            }
            rc.destroy_notify = recheckDestroyed;
            rc.destroy_notify_ctx = self;
            if (self.ending_rechecks.items.len < self.ending_rechecks.capacity) {
                self.ending_rechecks.appendAssumeCapacity(rc);
                rc.ending_in_list = true;
            } else {
                self.untracked_ending_rechecks += 1;
                rc.ending_in_list = false;
            }
            rc.destroy();
        }

        fn recheckDestroyed(context: ?*anyopaque, rc: *AsyncRecheck) void {
            const self: *Self = @ptrCast(@alignCast(context.?));
            if (rc.ending_in_list) {
                const slot = std.mem.findScalar(*AsyncRecheck, self.ending_rechecks.items, rc).?;
                _ = self.ending_rechecks.swapRemove(slot);
                rc.ending_in_list = false;
            } else {
                std.debug.assert(self.untracked_ending_rechecks > 0);
                self.untracked_ending_rechecks -= 1;
            }
        }

        fn adjustRecheckCursorForRemoval(self: *Self, removed_idx: usize, old_len: usize) void {
            if (old_len <= 1) {
                self.recheck_fill_cursor = 0;
                return;
            }
            if (self.recheck_fill_cursor > removed_idx) self.recheck_fill_cursor -= 1;
            const new_len = old_len - 1;
            if (self.recheck_fill_cursor >= new_len) self.recheck_fill_cursor = 0;
        }

        /// Cancel the rechecks started with `caller_ctx`. Returns whether
        /// there were any.
        pub fn cancelRechecksOf(self: *Self, caller_ctx: *anyopaque) bool {
            var cancelled = false;
            var i: usize = 0;
            while (i < self.rechecks.items.len) {
                if (self.rechecks.items[i].caller_ctx == caller_ctx) {
                    const old_len = self.rechecks.items.len;
                    const rc = self.rechecks.orderedRemove(i);
                    self.adjustRecheckCursorForRemoval(i, old_len);
                    self.destroyRecheck(rc);
                    cancelled = true;
                } else {
                    i += 1;
                }
            }
            return cancelled;
        }

        /// Cancel and destroy the recheck for a specific torrent. Safe to call
        /// if no recheck is active for that torrent.
        pub fn cancelRecheckForTorrent(self: *Self, torrent_id: TorrentId) void {
            var i: usize = 0;
            while (i < self.rechecks.items.len) {
                if (self.rechecks.items[i].torrent_id == torrent_id) {
                    const old_len = self.rechecks.items.len;
                    const rc = self.rechecks.orderedRemove(i);
                    self.adjustRecheckCursorForRemoval(i, old_len);
                    self.destroyRecheck(rc);
                } else {
                    i += 1;
                }
            }
        }

        /// Cancel and destroy all active rechecks. Used during shutdown.
        pub fn cancelAllRechecks(self: *Self) void {
            for (self.rechecks.items) |rc| {
                self.destroyRecheck(rc);
            }
            self.rechecks.deinit(self.allocator);
            self.rechecks = std.ArrayList(*AsyncRecheck).empty;
        }

        // ── Async metadata fetch ─────────────────────────────

        /// Start an async BEP 9 metadata fetch for a magnet link. `on_complete`
        /// fires once, when the metadata is there or no peer is left, perhaps
        /// already inside this call. It must end the fetch.
        pub fn startMetadataFetch(
            self: *Self,
            info_hash: [20]u8,
            /// All of the hash, if the metadata must have this one.
            info_hash_v2: ?[32]u8,
            peer_id: [20]u8,
            port: u16,
            is_private: bool,
            peers: []const net.Address,
            on_complete: ?*const fn (*AsyncMetadataFetch) void,
            caller_ctx: ?*anyopaque,
        ) !void {
            if (self.metadata_fetches.items.len >= max_metadata_fetches) return error.TooManyMetadataFetches;
            try self.metadata_fetches.ensureUnusedCapacity(self.allocator, 1);
            const fetch = try AsyncMetadataFetch.create(
                self.allocator,
                &self.io,
                info_hash,
                peer_id,
                port,
                is_private,
                peers,
                on_complete,
                caller_ctx,
            );
            fetch.event_loop = self;
            fetch.info_hash_v2 = info_hash_v2;
            fetch.source = &self.source;
            fetch.proxy = self.proxy;
            fetch.encryption_mode = self.encryption_mode;
            fetch.random = &self.random;
            self.metadata_fetches.appendAssumeCapacity(fetch);
            fetch.start();
        }

        pub fn metadataFetchOf(self: *const Self, caller_ctx: *const anyopaque) ?*AsyncMetadataFetch {
            for (self.metadata_fetches.items) |fetch| {
                if (fetch.caller_ctx == caller_ctx) return fetch;
            }
            return null;
        }

        /// End a fetch, whether it has finished or not. It does not call back.
        pub fn endMetadataFetch(self: *Self, fetch: *AsyncMetadataFetch) void {
            const i = std.mem.findScalar(*AsyncMetadataFetch, self.metadata_fetches.items, fetch) orelse return;
            _ = self.metadata_fetches.swapRemove(i);
            self.destroyMetadataFetch(fetch);
        }

        /// Its memory goes when the last of its operations has ended.
        fn destroyMetadataFetch(self: *Self, fetch: *AsyncMetadataFetch) void {
            self.ending_fetches += 1;
            fetch.ending_count = &self.ending_fetches;
            fetch.destroy();
        }

        pub fn cancelAllMetadataFetches(self: *Self) void {
            while (self.metadata_fetches.pop()) |fetch| self.destroyMetadataFetch(fetch);
            self.metadata_fetches.clearAndFree(self.allocator);
        }

        fn tickMetadataFetches(self: *Self) void {
            // A tick can end the fetch, which moves the last one to its place.
            var i = self.metadata_fetches.items.len;
            // Not when they dial, because that can be in the callback of an operation.
            const wants_udp = for (self.metadata_fetches.items) |fetch| {
                if (fetch.wantsUdp()) break true;
            } else false;
            if (wants_udp) self.startUtpListener() catch |err| {
                log.warn("metadata: no uTP without a UDP socket", .{ .reason = err });
                i = self.metadata_fetches.items.len;
                while (i > 0 and self.source.trouble == null) {
                    i -= 1;
                    self.metadata_fetches.items[i].giveUpUdp();
                }
            };
            i = self.metadata_fetches.items.len;
            while (i > 0) {
                i -= 1;
                self.metadata_fetches.items[i].tick(self.clock.now());
            }
        }

        // ── Peer banning ────────────────────────────────────

        pub const UnsavedBan = struct { address: net.Address, reason: []const u8 };

        /// Ban the address of a peer that sent bad data, for all torrents.
        pub fn banBadPeer(self: *Self, address: net.Address, reason: []const u8) void {
            const bl = self.ban_list orelse return;
            const is_new = bl.banIp(address, reason, .manual) catch return;
            // Other torrents may use the same peer.
            self.ban_list_dirty.store(true, .release);
            if (is_new) self.unsaved_bans.append(self.allocator, .{ .address = address, .reason = reason }) catch {};
        }

        /// Scan all connected peers and disconnect any that are banned.
        /// Called from tick() when the ban_list_dirty flag is set.
        pub fn enforceBans(self: *Self) void {
            const bl = self.ban_list orelse return;
            for (self.peerSlots(), 0..) |*peer, i| {
                if (peer.state == .free) continue;
                if (bl.isBanned(peer.address)) {
                    log.info("disconnecting banned peer", .{ .address = peer.address });
                    self.removePeer(@intCast(i));
                }
            }
            var i = self.metadata_fetches.items.len;
            while (i > 0) {
                i -= 1;
                self.metadata_fetches.items[i].dropBannedPeers();
            }
        }

        // ── Rate limiting ────────────────────────────────────

        /// Set global download rate limit (bytes/sec). 0 = unlimited.
        pub fn setGlobalDlLimit(self: *Self, rate: u64) void {
            self.global_rate_limiter.setDownloadRate(rate, self.clock.nowNs());
        }

        /// Set global upload rate limit (bytes/sec). 0 = unlimited.
        pub fn setGlobalUlLimit(self: *Self, rate: u64) void {
            self.global_rate_limiter.setUploadRate(rate, self.clock.nowNs());
        }

        /// Get global download rate limit (bytes/sec). 0 = unlimited.
        pub fn getGlobalDlLimit(self: *const Self) u64 {
            return self.global_rate_limiter.download.rate;
        }

        /// Get global upload rate limit (bytes/sec). 0 = unlimited.
        pub fn getGlobalUlLimit(self: *const Self) u64 {
            return self.global_rate_limiter.upload.rate;
        }

        /// Get the number of nodes in the DHT routing table.
        /// Returns 0 if DHT is not enabled.
        pub fn getDhtNodeCount(self: *const Self) usize {
            if (self.dht_engine) |engine| {
                return engine.table.nodeCount();
            }
            return 0;
        }

        /// Remember that a remote address reached our listener with a valid
        /// BitTorrent handshake. Local networks and loopback do not count.
        pub fn noteInboundHandshake(self: *Self, address: *const net.Address) void {
            if (self.source.trouble == null and !addr_mod.isLocal(address)) {
                self.has_external_inbound_peer = true;
            }
        }

        /// Passive inbound reachability for the WebAPI, as libtorrent reports
        /// it: a non-local inbound handshake proves our listener is reachable.
        pub fn connectionStatus(self: *Self) ConnectionStatus {
            if (self.source.trouble != null) {
                self.has_external_inbound_peer = false;
                return .disconnected;
            }
            if (self.has_external_inbound_peer) return .connected;
            if (self.peer_count > 0 or self.getDhtNodeCount() > 0) return .firewalled;
            return .disconnected;
        }

        /// Set per-torrent download rate limit (bytes/sec). 0 = unlimited.
        pub fn setTorrentDlLimit(self: *Self, torrent_id: TorrentId, rate: u64) void {
            if (self.getTorrentContext(torrent_id)) |tc| {
                tc.rate_limiter.setDownloadRate(rate, self.clock.nowNs());
            }
        }

        /// Set per-torrent upload rate limit (bytes/sec). 0 = unlimited.
        pub fn setTorrentUlLimit(self: *Self, torrent_id: TorrentId, rate: u64) void {
            if (self.getTorrentContext(torrent_id)) |tc| {
                tc.rate_limiter.setUploadRate(rate, self.clock.nowNs());
            }
        }

        /// Get per-torrent download rate limit (bytes/sec). 0 = unlimited.
        pub fn getTorrentDlLimit(self: *const Self, torrent_id: TorrentId) u64 {
            const tc = self.getTorrentContextConst(torrent_id) orelse return 0;
            return tc.rate_limiter.download.rate;
        }

        /// Get per-torrent upload rate limit (bytes/sec). 0 = unlimited.
        pub fn getTorrentUlLimit(self: *const Self, torrent_id: TorrentId) u64 {
            const tc = self.getTorrentContextConst(torrent_id) orelse return 0;
            return tc.rate_limiter.upload.rate;
        }

        /// Enable BEP 16 super-seeding for a torrent. The seeder will send
        /// individual HAVE messages instead of a full bitfield, tracking
        /// which pieces each peer has seen to maximize piece diversity.
        pub fn enableSuperSeed(self: *Self, torrent_id: TorrentId) !void {
            const tc = self.getTorrentContext(torrent_id) orelse return error.TorrentNotFound;
            if (tc.super_seed != null) return; // already enabled
            const sess = tc.session orelse return error.NoSession;

            const ss = try self.allocator.create(SuperSeedState);
            errdefer self.allocator.destroy(ss);
            ss.* = try SuperSeedState.init(self.allocator, try sess.metainfo.pieceCount());
            tc.super_seed = ss;
        }

        /// Disable BEP 16 super-seeding for a torrent.
        pub fn disableSuperSeed(self: *Self, torrent_id: TorrentId) void {
            const tc = self.getTorrentContext(torrent_id) orelse return;
            const ss = tc.super_seed orelse return;
            // First, because a peer that cannot be told is removed.
            tc.super_seed = null;
            var peers = ss.advertised.iterator();
            while (peers.next()) |peer| have.tellTheRest(self, peer.key_ptr.*, tc.complete_pieces.?, peer.value_ptr) catch {
                self.removePeer(peer.key_ptr.*);
            };
            ss.deinit();
            self.allocator.destroy(ss);
        }

        /// Check if super-seeding is enabled for a torrent.
        pub fn isSuperSeedEnabled(self: *const Self, torrent_id: TorrentId) bool {
            const tc = self.getTorrentContextConst(torrent_id) orelse return false;
            return tc.super_seed != null;
        }

        /// Configure the huge page piece cache. Call after init, before tick.
        /// `capacity` is the desired cache size in bytes (0 = default 64 MB).
        pub fn initHugePageCache(self: *Self, capacity: u64) void {
            const default_cache_size: usize = 64 * 1024 * 1024; // 64 MB
            const size: usize = if (capacity > 0) @intCast(@min(capacity, 1 << 32)) else default_cache_size;
            self.huge_page_cache = HugePageCache.init(self.allocator, size);
            if (self.huge_page_cache.?.isAllocated()) {
                log.info("piece cache initialized", .{
                    .size_mib = self.huge_page_cache.?.capacity / (1024 * 1024),
                    .huge_page_hint = self.huge_page_cache.?.huge_page_hint_enabled,
                });
            }
        }

        const Direction = enum { download, upload };

        fn bucketsOf(self: *Self, torrent_id: TorrentId, comptime direction: Direction) [2]?*TokenBucket {
            return .{
                &@field(self.global_rate_limiter, @tagName(direction)),
                if (self.getTorrentContext(torrent_id)) |tc| &@field(tc.rate_limiter, @tagName(direction)) else null,
            };
        }

        /// How many bytes the limits of the torrent and of the daemon let us
        /// transfer now. Something larger may start as well, unless this is 0.
        /// Call `spend` when it starts, not when its bytes arrive: until then,
        /// everybody else would start something with the same tokens.
        pub fn allowance(self: *Self, torrent_id: TorrentId, comptime direction: Direction) u64 {
            const now_ns = self.clock.nowNs();
            var least: u64 = std.math.maxInt(u64);
            for (self.bucketsOf(torrent_id, direction)) |maybe| {
                if (maybe) |bucket| least = @min(least, bucket.availableAt(now_ns));
            }
            return least;
        }

        pub fn spend(self: *Self, torrent_id: TorrentId, comptime direction: Direction, bytes: u64) void {
            const now_ns = self.clock.nowNs();
            for (self.bucketsOf(torrent_id, direction)) |maybe| if (maybe) |bucket| bucket.spendAt(bytes, now_ns);
        }

        /// A transfer that was paid for with `spend` does not take place.
        pub fn giveBack(self: *Self, torrent_id: TorrentId, comptime direction: Direction, bytes: u64) void {
            for (self.bucketsOf(torrent_id, direction)) |maybe| if (maybe) |bucket| bucket.giveBack(bytes);
        }

        /// Check if download is currently throttled for a torrent.
        pub fn isDownloadThrottled(self: *Self, torrent_id: TorrentId) bool {
            return self.allowance(torrent_id, .download) == 0;
        }

        // ── Idle-peer tracking (for efficient tryAssignPieces) ─

        /// Returns true when a slot is eligible for piece assignment.
        pub fn isIdleCandidate(peer: *const Peer) bool {
            return (peer.state == .active_recv_header or peer.state == .active_recv_body) and
                peer.current_piece == null and
                !peer.peer_choking and
                peer.availability_known;
        }

        /// Add a slot to the idle_peers list if it is eligible and not already present.
        /// Immediately tries to claim a piece and start downloading so that a peer
        /// that sends UNCHOKE + HAVE + EOF in rapid succession still gets served
        /// before the EOF CQE lands and removes the slot.
        pub fn markIdle(self: *Self, slot: u16) void {
            const peer = &self.peers[slot];
            if (!isIdleCandidate(peer)) return;
            if (peer.idle_peer_index != null) return;

            const policy = @import("peer_policy.zig");
            // Another peer may have finished the current piece of this one,
            // which leaves the prefetched pieces without anyone in charge.
            if (policy.hasPrefetchedPiece(peer)) return policy.promoteNextPieceOrMarkIdle(self, slot);

            // Try to claim a piece and start the download immediately rather than
            // waiting for the next tick's processIdlePeers pass.
            if (self.getTorrentContext(peer.torrent_id)) |tc| {
                if (!tc.upload_only and !self.draining and tc.disk.acceptsDownloads() and !self.isDownloadThrottled(peer.torrent_id)) {
                    if (tc.piece_tracker) |pt| {
                        if (policy.resumeAbandonedPiece(self, slot, pt)) return;
                        const peer_bf: ?*const Bitfield = if (peer.availability) |*bf| bf else null;
                        if (pt.claimPiece(peer_bf)) |piece_index| {
                            if (policy.startPieceDownload(self, slot, piece_index)) {
                                return; // piece claimed and started; don't add to idle queue
                            } else |_| {
                                pt.releasePiece(piece_index);
                                // startPieceDownload failed; fall through to add to idle queue
                            }
                        }
                    }
                    // If no fresh piece is claimable, join an in-flight piece
                    // as a fallback. This preserves multi-source assembly for
                    // scarce pieces without crowding every idle peer onto work
                    // that could instead proceed independently.
                    if (policy.tryJoinExistingPiece(self, slot, peer)) {
                        return; // joined existing download; don't add to idle queue
                    }
                }
            }

            // No piece available right now -- add to idle queue for next tick.
            const idx: u16 = @intCast(self.idle_peers.items.len);
            self.idle_peers.append(self.allocator, slot) catch |err| {
                log.debug("cannot track idle peer", .{ .slot = slot, .reason = err });
                return;
            };
            peer.idle_peer_index = idx;
        }

        /// Remove a slot from the idle_peers list (swap-remove for O(1)).
        pub fn unmarkIdle(self: *Self, slot: u16) void {
            const peer = &self.peers[slot];
            const idx = peer.idle_peer_index orelse return;
            if (idx + 1 < self.idle_peers.items.len) {
                const moved_slot = self.idle_peers.items[self.idle_peers.items.len - 1];
                _ = self.idle_peers.swapRemove(idx);
                self.peers[moved_slot].idle_peer_index = idx;
            } else {
                _ = self.idle_peers.swapRemove(idx);
            }
            peer.idle_peer_index = null;
        }

        pub fn markActivePeer(self: *Self, slot: u16) void {
            const peer = &self.peers[slot];
            if (peer.active_peer_index != null) return;
            const idx: u16 = @intCast(self.active_peer_slots.items.len);
            self.active_peer_slots.append(self.allocator, slot) catch |err| {
                log.debug("cannot track active peer", .{ .slot = slot, .reason = err });
                return;
            };
            peer.active_peer_index = idx;
            // A new active peer needs its speed baseline on the next pass,
            // even when the speed counters already ran in this second.
            self.peer_speeds_at = null;
        }

        pub fn unmarkActivePeer(self: *Self, slot: u16) void {
            const peer = &self.peers[slot];
            const idx = peer.active_peer_index orelse return;
            if (idx + 1 < self.active_peer_slots.items.len) {
                const moved_slot = self.active_peer_slots.items[self.active_peer_slots.items.len - 1];
                _ = self.active_peer_slots.swapRemove(idx);
                self.peers[moved_slot].active_peer_index = idx;
            } else {
                _ = self.active_peer_slots.swapRemove(idx);
            }
            peer.active_peer_index = null;
        }

        // ── Internal helpers ─────────────────────────────────

        pub fn submitAccept(self: *Self) !void {
            if (self.listen_fd < 0) return;
            // Still ending on the previous listener. Its callback comes here.
            if (self.accept_pending) return;
            self.accept_pending = true;
            errdefer self.accept_pending = false;
            try self.io.accept(
                .{ .fd = self.listen_fd, .addr = &self.accept_addr },
                &self.accept_completion,
                self,
                peer_handler.peerAcceptCompleteFor(Self),
            );
        }

        pub fn createPieceBuffer(self: *Self, size: usize) !*PieceBuffer {
            return self.piece_buffer_pool.acquire(self.allocator, if (self.huge_page_cache) |*hpc| hpc else null, size);
        }

        pub fn acquireVectoredSendState(self: *Self, batch_len: usize) !*VectoredSendState {
            const state = try self.vectored_send_pool.acquire(self.allocator, batch_len);
            const layout = vectoredSendLayout(state.backing_capacity);
            const headers_bytes = @sizeOf([13]u8) * batch_len;
            const iovecs_len = batch_len * 2;
            const refs_len = batch_len;

            state.headers = std.mem.bytesAsSlice([13]u8, state.backing[layout.headers_offset .. layout.headers_offset + headers_bytes]);
            state.iovecs = @as([*]posix.iovec_const, @ptrCast(@alignCast(state.backing.ptr + layout.iovecs_offset)))[0..iovecs_len];
            state.piece_buffers = @as([*]*PieceBuffer, @ptrCast(@alignCast(state.backing.ptr + layout.refs_offset)))[0..refs_len];
            state.msg = .{
                .name = null,
                .namelen = 0,
                .iov = state.iovecs.ptr,
                .iovlen = @intCast(state.iovecs.len),
                .control = null,
                .controllen = 0,
                .flags = 0,
            };
            state.iov_index = 0;
            state.next_free = null;
            return state;
        }

        pub fn retainPieceBuffer(self: *Self, piece_buffer: *PieceBuffer) void {
            _ = self;
            piece_buffer.ref_count += 1;
        }

        pub fn releasePieceBuffer(self: *Self, piece_buffer: *PieceBuffer) void {
            std.debug.assert(piece_buffer.ref_count > 0);
            piece_buffer.ref_count -= 1;
            if (piece_buffer.ref_count != 0) return;

            self.piece_buffer_pool.release(self.allocator, if (self.huge_page_cache) |*hpc| hpc else null, piece_buffer);
        }

        /// Allocate a unique send_id for a new PendingSend.
        /// `send_id` is never 0; legacy callers used context=0 to mean
        /// "untracked send", a distinction now expressed as
        /// `Peer.send_completion` vs a heap-allocated `PendingSend`.
        pub fn nextSendId(self: *Self) u32 {
            const id = self.next_send_id;
            self.next_send_id +%= 1;
            if (self.next_send_id == 0) self.next_send_id = 1;
            return id;
        }

        /// Find a PendingSend by (slot, send_id). Returns null if not present.
        /// Walks only the peer's FIFO; abandoned sends (detached from that
        /// FIFO while their CQE is outstanding) are found in the fallback.
        pub fn findPendingSend(self: *Self, slot: u16, send_id: u32) ?*PendingSend {
            var node = self.peers[slot].send_head;
            while (node) |ps| : (node = ps.next_for_peer) {
                if (ps.send_id == send_id) return ps;
            }
            for (self.pending_sends.items) |ps| {
                if (ps.slot == slot and ps.send_id == send_id) return ps;
            }
            return null;
        }

        /// Free ONE pending send buffer matching the send_id.
        /// Called when a single send CQE completes -- each CQE corresponds to
        /// exactly one buffer.  Freeing all buffers for a slot here would be a
        /// use-after-free when multiple tracked sends are in flight for the
        /// same peer (e.g. extension handshake + piece response).
        pub fn freeOnePendingSend(self: *Self, slot: u16, send_id: u32) void {
            const ps = self.findPendingSend(slot, send_id) orelse return;
            std.debug.assert(!ps.in_flight);
            self.freePendingSend(ps);
        }

        /// Remove `ps` from the per-peer FIFO and update the peer's exact
        /// queued-send accounting. O(1).
        fn unlinkFromPeerSendQueue(self: *Self, ps: *PendingSend) void {
            const peer = &self.peers[ps.slot];
            if (ps.prev_for_peer) |prev| {
                prev.next_for_peer = ps.next_for_peer;
            } else {
                std.debug.assert(peer.send_head == ps);
                peer.send_head = ps.next_for_peer;
            }
            if (ps.next_for_peer) |next| {
                next.prev_for_peer = ps.prev_for_peer;
            } else {
                std.debug.assert(peer.send_tail == ps);
                peer.send_tail = ps.prev_for_peer;
            }
            ps.prev_for_peer = null;
            ps.next_for_peer = null;
            if (peer.send_inflight == ps) peer.send_inflight = null;
            std.debug.assert(peer.unsent_messages > 0);
            peer.unsent_messages -= 1;
            switch (ps.storage) {
                .owned => |owned| {
                    std.debug.assert(peer.unsent_owned_bytes >= owned.buf.len);
                    peer.unsent_owned_bytes -= owned.buf.len;
                },
                .vectored => {},
                .free => unreachable, // active PendingSend can't be in `free` state
            }
        }

        /// Remove `ps` from the global live-send list with an O(1) swap-remove.
        fn unlinkFromGlobalPendingSends(self: *Self, ps: *PendingSend) void {
            const idx: usize = ps.active_index;
            std.debug.assert(idx < self.pending_sends.items.len);
            std.debug.assert(self.pending_sends.items[idx] == ps);
            const removed = self.pending_sends.swapRemove(idx);
            std.debug.assert(removed == ps);
            if (idx < self.pending_sends.items.len) {
                const moved = self.pending_sends.items[idx];
                moved.active_index = @intCast(idx);
            }
            ps.active_index = PendingSend.invalid_active_index;
        }

        /// Free one tracked send. O(1). Abandoned sends have already left the
        /// peer FIFO and must not touch the slot, which may belong to another
        /// peer now.
        pub fn freePendingSend(self: *Self, ps: *PendingSend) void {
            std.debug.assert(!ps.in_flight);
            if (!ps.abandoned) self.unlinkFromPeerSendQueue(ps);
            self.unlinkFromGlobalPendingSends(ps);
            self.releasePendingSend(ps);
        }

        /// Give up all sends of a peer that is about to be removed. One that is
        /// in flight stays in `pending_sends` until its callback, because the
        /// kernel still has its completion and reads its buffer.
        fn abandonPendingSends(self: *Self, slot: u16) void {
            const peer = &self.peers[slot];
            var node = peer.send_head;
            peer.send_head = null;
            peer.send_tail = null;
            peer.send_inflight = null;
            peer.unsent_messages = 0;
            peer.unsent_owned_bytes = 0;
            while (node) |ps| {
                const next = ps.next_for_peer;
                ps.prev_for_peer = null;
                ps.next_for_peer = null;
                if (ps.in_flight) {
                    ps.abandoned = true;
                } else {
                    self.unlinkFromGlobalPendingSends(ps);
                    self.releasePendingSend(ps);
                }
                node = next;
            }
        }

        pub fn hasPendingSendForSlot(self: *const Self, slot: u16) bool {
            return self.peers[slot].send_head != null;
        }

        fn releaseVectoredSendState(self: *Self, state: *VectoredSendState) void {
            for (state.piece_buffers) |piece_buffer| {
                self.releasePieceBuffer(piece_buffer);
            }
            self.vectored_send_pool.release(self.allocator, state);
        }

        fn releasePendingSend(self: *Self, pending_send: *PendingSend) void {
            switch (pending_send.storage) {
                .owned => |owned| {
                    if (owned.small_slot) |small_slot| {
                        self.small_send_pool.release(small_slot);
                    } else if (owned.message_class) |class| {
                        self.message_buffers.release(self.allocator, .{ .buf = owned.buf, .class = class });
                    } else {
                        self.allocator.free(owned.buf);
                    }
                },
                .vectored => |state| self.releaseVectoredSendState(state),
                .free => unreachable, // releasing an already-released PendingSend
            }
            self.pending_send_pool.release(pending_send);
        }

        /// Claim a PendingSend slot from the per-EventLoop pool and append it to
        /// the active list. Zero-alloc on the hot path (the pool's storage is
        /// pre-allocated at init); the kernel sees stable Completion addresses
        /// because pool slots never move.
        fn appendPendingSend(self: *Self, ps: PendingSend) !*PendingSend {
            const slot = self.pending_send_pool.claim() orelse return error.OutOfMemory;
            slot.* = ps;
            // Reset the embedded Completion to a fresh state. Pool slots are
            // reused; the previous tenant's `_backend_state` (RealState) had
            // `in_flight = false` set by `dispatchCqe` before its callback fired,
            // but explicit reset is cheap and defensive.
            slot.completion = .{};
            const global_index = self.pending_sends.items.len;
            self.pending_sends.append(self.allocator, slot) catch |err| {
                self.pending_send_pool.release(slot);
                return err;
            };
            slot.active_index = @intCast(global_index);
            const peer = &self.peers[slot.slot];
            slot.prev_for_peer = peer.send_tail;
            slot.next_for_peer = null;
            if (peer.send_tail) |tail| {
                tail.next_for_peer = slot;
            } else {
                peer.send_head = slot;
            }
            peer.send_tail = slot;
            peer.unsent_messages += 1;
            switch (slot.storage) {
                .owned => |owned| peer.unsent_owned_bytes += owned.buf.len,
                .vectored, .free => {},
            }
            return slot;
        }

        /// Send `ps` after everything else that was submitted for its peer.
        ///
        /// Only one send of a connection is in flight at a time. A send can be
        /// short, and the kernel gives no order to sends that wait for space
        /// in the socket, so a second one could end up inside the first.
        ///
        /// This also encrypts it, now that nothing can fail any more. A message
        /// that is encrypted but never sent breaks the stream, because the peer
        /// then decrypts everything after it with the wrong key bytes.
        pub fn submitPendingSend(self: *Self, ps: *PendingSend) void {
            const peer = &self.peers[ps.slot];
            switch (ps.storage) {
                .owned => |owned| peer.encryptBuf(owned.buf),
                .vectored => std.debug.assert(!peer.isEncrypted()),
                .free => unreachable, // active PendingSend can't be in `free` state
            }
            peer.send_pending = true;
            if (peer.send_stalled or peer.untracked_send_pending or self.hasSendInFlight(ps.slot)) return;
            self.startPendingSend(ps) catch {
                peer.send_stalled = true;
                self.has_stalled_sends = true;
            };
        }

        /// The queue of the backend was full, or the like. A peer whose send is
        /// refused again is dropped.
        fn retryStalledSends(self: *Self) void {
            if (!self.has_stalled_sends) return;
            self.has_stalled_sends = false;
            for (self.peerSlots(), 0..) |*peer, slot| {
                if (!peer.send_stalled) continue;
                peer.send_stalled = false;
                self.submitNextPendingSend(@intCast(slot)) catch self.removePeer(@intCast(slot));
            }
        }

        /// Start the oldest send that waits for its turn, once the one before
        /// it has ended.
        pub fn submitNextPendingSend(self: *Self, slot: u16) !void {
            const peer = &self.peers[slot];
            const ps = peer.send_head orelse return;
            std.debug.assert(!ps.in_flight and !ps.abandoned);
            std.debug.assert(peer.send_inflight == null);
            try self.startPendingSend(ps);
        }

        fn hasSendInFlight(self: *const Self, slot: u16) bool {
            return self.peers[slot].send_inflight != null;
        }

        /// Hand what is left of `ps` to the kernel.
        fn startPendingSend(self: *Self, ps: *PendingSend) !void {
            const peer = &self.peers[ps.slot];
            const callback = peer_handler.pendingSendCompleteFor(Self);
            std.debug.assert(peer.send_inflight == null);
            std.debug.assert(peer.send_head == ps);
            ps.in_flight = true;
            peer.send_inflight = ps;
            errdefer {
                ps.in_flight = false;
                if (peer.send_inflight == ps) peer.send_inflight = null;
            }
            const stream = proxy_tls.transport(&self.io, peer.proxy_tls);
            switch (ps.storage) {
                .owned => |owned| try stream.send(
                    .{ .fd = peer.fd, .buf = owned.buf[ps.sent..] },
                    &ps.completion,
                    self,
                    callback,
                ),
                .vectored => |state| try stream.sendmsg(
                    .{ .fd = peer.fd, .msg = &state.msg },
                    &ps.completion,
                    self,
                    callback,
                ),
                .free => unreachable, // active PendingSend can't be in `free` state
            }
            peer.send_pending = true;
        }

        /// Account for the bytes that one submission of `ps` has sent. Returns
        /// true if there is more, which is then on its way.
        pub fn continuePendingSend(self: *Self, ps: *PendingSend, bytes_sent: usize) !bool {
            ps.sent += bytes_sent;
            const more = switch (ps.storage) {
                .owned => |owned| ps.sent < owned.buf.len,
                .vectored => |state| state.advance(bytes_sent),
                .free => unreachable, // active PendingSend can't be in `free` state
            };
            if (more) try self.startPendingSend(ps);
            return more;
        }

        pub fn trackPendingSendCopy(self: *Self, slot: u16, send_id: u32, data: []const u8) !*PendingSend {
            if (self.small_send_pool.alloc(data, small_send_capacity)) |entry| {
                errdefer self.small_send_pool.release(entry.slot);
                return try self.appendPendingSend(.{
                    .slot = slot,
                    .send_id = send_id,
                    .storage = .{
                        .owned = .{
                            .buf = entry.buf,
                            .small_slot = entry.slot,
                        },
                    },
                });
            }

            const heap_buf = try self.allocator.dupe(u8, data);
            errdefer self.allocator.free(heap_buf);
            return try self.appendPendingSend(.{
                .slot = slot,
                .send_id = send_id,
                .storage = .{ .owned = .{ .buf = heap_buf } },
            });
        }

        pub fn trackPendingSendOwned(self: *Self, slot: u16, send_id: u32, buf: []u8) !*PendingSend {
            if (self.small_send_pool.alloc(buf, small_send_capacity)) |entry| {
                errdefer self.small_send_pool.release(entry.slot);
                const ps = try self.appendPendingSend(.{
                    .slot = slot,
                    .send_id = send_id,
                    .storage = .{
                        .owned = .{
                            .buf = entry.buf,
                            .small_slot = entry.slot,
                        },
                    },
                });
                self.allocator.free(buf);
                return ps;
            }

            return try self.appendPendingSend(.{
                .slot = slot,
                .send_id = send_id,
                .storage = .{ .owned = .{ .buf = buf } },
            });
        }

        /// Takes a buffer of `message_buffers`, unless it fails.
        pub fn trackPendingSendPooled(self: *Self, slot: u16, send_id: u32, buffer: bp.MessageBufferPool.Buffer) !*PendingSend {
            return try self.appendPendingSend(.{
                .slot = slot,
                .send_id = send_id,
                .storage = .{ .owned = .{ .buf = buffer.buf, .message_class = buffer.class } },
            });
        }

        pub fn trackPendingSendVectored(self: *Self, slot: u16, send_id: u32, state: *VectoredSendState) !*PendingSend {
            errdefer self.releaseVectoredSendState(state);
            return try self.appendPendingSend(.{
                .slot = slot,
                .send_id = send_id,
                .storage = .{ .vectored = state },
            });
        }

        const vectoredSendLayout = bp.vectoredSendLayout;

        pub fn nextPendingWriteId(self: *Self) u32 {
            var attempts: usize = 0;
            while (attempts < std.math.maxInt(u32)) : (attempts += 1) {
                const write_id = self.next_pending_write_id;
                self.next_pending_write_id +%= 1;
                if (self.next_pending_write_id == 0) self.next_pending_write_id = 1;
                if (!self.pending_writes.contains(write_id)) return write_id;
            }
            unreachable;
        }

        pub fn createPendingWrite(self: *Self, key: PendingWriteKey, pending_write: PendingWrite) !u32 {
            const write_id = self.nextPendingWriteId();

            try self.pending_writes.put(self.allocator, write_id, pending_write);
            errdefer _ = self.pending_writes.remove(write_id);

            try self.pending_write_lookup.put(self.allocator, key, write_id);
            self.pending_writes.getPtr(write_id).?.write_id = write_id;
            self.download_budget.writing += pending_write.buf.len;
            return write_id;
        }

        pub fn getPendingWrite(self: *Self, key: PendingWriteKey) ?*PendingWrite {
            const write_id = self.pending_write_lookup.get(key) orelse return null;
            return self.pending_writes.getPtr(write_id);
        }

        pub fn hasPendingWrite(self: *const Self, key: PendingWriteKey) bool {
            return self.pending_write_lookup.contains(key);
        }

        pub fn removePendingWrite(self: *Self, key: PendingWriteKey) ?PendingWrite {
            const write_id = self.pending_write_lookup.get(key) orelse return null;
            return self.removePendingWriteById(write_id);
        }

        pub fn getPendingWriteById(self: *Self, write_id: u32) ?*PendingWrite {
            return self.pending_writes.getPtr(write_id);
        }

        pub fn removePendingWriteById(self: *Self, write_id: u32) ?PendingWrite {
            const removed = self.pending_writes.fetchRemove(write_id) orelse return null;
            self.download_budget.writing -= removed.value.buf.len;
            _ = self.pending_write_lookup.remove(.{
                .piece_index = removed.value.piece_index,
                .torrent_id = removed.value.torrent_id,
            });
            return removed.value;
        }

        pub fn getTorrentContext(self: *Self, torrent_id: TorrentId) ?*TorrentContext {
            const index = torrentIndex(torrent_id);
            if (index >= self.torrents.items.len) return null;
            const tc = if (self.torrents.items[index]) |*tc| tc else return null;
            return if (tc.id == torrent_id) tc else null;
        }

        pub fn getTorrentContextConst(self: *const Self, torrent_id: TorrentId) ?*const TorrentContext {
            const index = torrentIndex(torrent_id);
            if (index >= self.torrents.items.len) return null;
            const tc = if (self.torrents.items[index]) |*tc| tc else return null;
            return if (tc.id == torrent_id) tc else null;
        }

        pub fn enqueueAnnounceResult(self: *Self, torrent_id: TorrentId, swarm_hash: [20]u8, peers: []net.Address) !void {
            self.announce_mutex.lock();
            defer self.announce_mutex.unlock();
            try self.announce_results.append(self.allocator, .{
                .torrent_id = torrent_id,
                .swarm_hash = swarm_hash,
                .peers = peers,
            });
        }

        pub fn findTorrentIdByInfoHash(self: *const Self, info_hash: []const u8) ?TorrentId {
            if (info_hash.len != 20) return null;
            var key: [20]u8 = undefined;
            @memcpy(&key, info_hash[0..20]);
            return self.info_hash_to_torrent.get(key);
        }

        /// Peer slots that have been initialized and may hold peers.
        pub fn peerSlots(self: *Self) []Peer {
            return self.peers[0..self.peer_initialized];
        }

        pub fn peerSlotsConst(self: *const Self) []const Peer {
            return self.peers[0..self.peer_initialized];
        }

        pub fn allocSlot(self: *Self) ?u16 {
            for (self.peerSlots(), 0..) |*peer, i| {
                if (peer.state == .free) {
                    self.peer_times[i] = .{};
                    return @intCast(i);
                }
            }
            if (self.peer_initialized >= self.peers.len) return null;
            const i = self.peer_initialized;
            self.peers[i] = .{};
            self.peer_times[i] = .{};
            self.peer_initialized = i + 1;
            return @intCast(i);
        }

        /// Room for the message that `peer` starts to send.
        pub fn acquireBody(self: *Self, peer: *Peer, len: u32) !void {
            const room: []u8 = if (len > types.small_body_len) blk: {
                const buffer = try self.message_buffers.acquire(self.allocator, @as(usize, len) + types.next_header_len);
                peer.body_class = buffer.class;
                break :blk buffer.buf;
            } else &peer.small_body_buf;
            // The first slice checks that there is room.
            peer.body_buf = room[0 .. @as(usize, len) + types.next_header_len][0..len];
            peer.body_offset = 0;
            peer.body_expected = len;
        }

        pub fn releaseBody(self: *Self, peer: *Peer) void {
            if (peer.body_class) |class| self.message_buffers.release(self.allocator, .{
                .buf = peer.body_buf.?.ptr[0 .. peer.body_buf.?.len + types.next_header_len],
                .class = class,
            });
            peer.body_buf = null;
            peer.body_class = null;
        }

        fn cleanupPeer(self: *Self, peer_slot: u16, peer: *Peer) void {
            if (peer.proxy_handshake) |handshake| self.allocator.destroy(handshake);
            if (peer.proxy_tls) |tunnel| tunnel.release();
            // Clean up uTP slot if this is a uTP peer
            if (peer.transport == .utp) {
                if (peer.utp_slot) |utp_slot| {
                    self.detachUtpPeerOwner(utp_slot, peer_slot);
                    utp_handler.resetUtpConnection(self, utp_slot);
                }
            }
            if (peer.fd >= 0) {
                // Clean TCP shutdown before close -- signal peer we are done,
                // allowing them to drain any buffered data (IORING_OP_SHUTDOWN).
                if (peer.transport == .tcp) {
                    self.shutdownPeerFd(peer.fd);
                }
                self.io.closeSocket(peer.fd);
            }
            self.releaseBody(peer);
            // piece_buf/next_piece_buf: only free if NOT owned by a DownloadingPiece
            if (peer.downloading_piece == null) {
                if (peer.piece_buf) |buf| self.allocator.free(buf);
            }
            if (peer.next_downloading_piece == null) {
                if (peer.next_piece_buf) |buf| self.allocator.free(buf);
            }
            for (peer.extra_prefetch_pieces) |slot| {
                if (slot.downloading_piece == null) {
                    if (slot.buf) |buf| self.allocator.free(buf);
                }
            }
            if (peer.availability) |*bf| bf.deinit(self.allocator);
            if (peer.pex_state) |ps| {
                ps.deinit(self.allocator);
                self.allocator.destroy(ps);
            }
            if (peer.mse_known_hashes) |hashes| self.allocator.free(hashes);
            peer.waiting_requests.deinit(self.allocator);
            // Free async MSE handshake state
            if (peer.mse_initiator) |mi| self.allocator.destroy(mi);
            if (peer.mse_responder) |mr| self.allocator.destroy(mr);
            peer.clearCrypto(self.allocator);
        }

        fn registerTorrentHashes(self: *Self, torrent_id: TorrentId, info_hash: [20]u8, info_hash_v2: ?[20]u8) !void {
            const hash_slot = try self.info_hash_to_torrent.getOrPut(info_hash);
            if (hash_slot.found_existing and hash_slot.value_ptr.* != torrent_id) return error.DuplicateInfoHash;
            hash_slot.value_ptr.* = torrent_id;
            try self.mse_req2_to_hash.put(mse.hashReq2ForInfoHash(info_hash), info_hash);

            if (info_hash_v2) |v2_hash| {
                if (!std.mem.eql(u8, &v2_hash, &info_hash)) {
                    const v2_slot = try self.info_hash_to_torrent.getOrPut(v2_hash);
                    if (v2_slot.found_existing and v2_slot.value_ptr.* != torrent_id) {
                        if (!hash_slot.found_existing) _ = self.info_hash_to_torrent.remove(info_hash);
                        _ = self.mse_req2_to_hash.remove(mse.hashReq2ForInfoHash(info_hash));
                        return error.DuplicateInfoHash;
                    }
                    v2_slot.value_ptr.* = torrent_id;
                    try self.mse_req2_to_hash.put(mse.hashReq2ForInfoHash(v2_hash), v2_hash);
                }
            }
        }

        fn unregisterTorrentHashes(self: *Self, info_hash: [20]u8, info_hash_v2: ?[20]u8) void {
            _ = self.info_hash_to_torrent.remove(info_hash);
            _ = self.mse_req2_to_hash.remove(mse.hashReq2ForInfoHash(info_hash));
            if (info_hash_v2) |v2_hash| {
                if (!std.mem.eql(u8, &v2_hash, &info_hash)) {
                    _ = self.info_hash_to_torrent.remove(v2_hash);
                    _ = self.mse_req2_to_hash.remove(mse.hashReq2ForInfoHash(v2_hash));
                }
            }
        }

        fn removeActiveTorrentId(self: *Self, torrent_id: TorrentId) void {
            for (self.active_torrent_ids.items, 0..) |active_id, idx| {
                if (active_id == torrent_id) {
                    _ = self.active_torrent_ids.swapRemove(idx);
                    return;
                }
            }
        }

        /// Issue shutdown(SHUT_RDWR) on a TCP peer fd for clean disconnect.
        /// Uses conventional syscall since this is a cleanup path (not hot path).
        /// Best-effort: errors do not prevent close().
        fn shutdownPeerFd(_: *Self, fd: posix.fd_t) void {
            posix.shutdownBoth(fd);
        }
    };
}

/// Daemon's concrete instantiation. Daemon callers continue to write
/// `EventLoop` and `EventLoop.method(...)`; tests that instantiate
/// against SimIO write `EventLoopOf(SimIO)` directly.
pub const EventLoop = EventLoopOf(RealIO);

// ── Tests ─────────────────────────────────────────────────

test "stopTcpListener closes SimIO listen fd through IO contract" {
    const SimIO = @import("sim_io.zig").SimIO;
    const SimEventLoop = EventLoopOf(SimIO);
    const allocator = std.testing.allocator;
    const io = try SimIO.init(allocator, .{ .socket_capacity = 4 });
    var el = try SimEventLoop.initBareWithIO(allocator, io, 0);
    defer el.deinit();

    const fds = try el.io.createSocketpair();
    el.listen_fd = fds[0];

    el.stopTcpListener();
    try std.testing.expectError(error.SocketClosed, el.io.pushSocketRecvBytes(fds[0], "x"));
}

test "stopUtpListener closes SimIO UDP fd through IO contract" {
    const SimIO = @import("sim_io.zig").SimIO;
    const SimEventLoop = EventLoopOf(SimIO);
    const allocator = std.testing.allocator;
    const io = try SimIO.init(allocator, .{ .socket_capacity = 4 });
    var el = try SimEventLoop.initBareWithIO(allocator, io, 0);
    defer el.deinit();

    const fds = try el.io.createSocketpair();
    el.udp_fd = fds[0];

    el.stopUtpListener();
    try std.testing.expectError(error.SocketClosed, el.io.pushSocketRecvBytes(fds[0], "x"));
}

test "runtime metrics keep payload and packet pressure after removal and listener replacement" {
    const SimIO = @import("sim_io.zig").SimIO;
    const a = std.testing.allocator;
    var el = try EventLoopOf(SimIO).initBareWithIO(a, try SimIO.init(a, .{}), 0);
    defer el.deinit();
    const id = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = @splat(1), .peer_id = @splat(2) });
    el.getTorrentContext(id).?.downloaded_bytes = 999;
    el.accountTorrentBytes(id, 37, 0);
    el.accountTorrentBytes(id, 0, 19);
    el.removeTorrent(id);
    el.accountTorrentBytes(id, 1, 1);
    try std.testing.expectEqual(37, el.payload_received);
    try std.testing.expectEqual(19, el.payload_submitted);

    el.utp_settings.packet_pool_max_bytes = 64;
    const fds = try el.io.createSocketpair();
    for (fds, 1..) |fd, i| {
        el.udp_fd = fd;
        const mgr = try el.createUtpManager();
        el.utp_manager = mgr;
        const packet = try mgr.packet_pool.alloc(64);
        try std.testing.expectError(error.PacketPoolExhausted, mgr.packet_pool.alloc(64));
        mgr.packet_pool.free(packet);
        try std.testing.expectEqual(i, el.packetStats().allocation_failures);
        el.stopUtpListener();
        const stats = el.packetStats();
        try std.testing.expectEqual(0, stats.capacity_bytes);
        try std.testing.expectEqual(64, stats.peak_bytes);
        try std.testing.expectEqual(i, stats.growth_count);
        try std.testing.expectEqual(i, stats.growth_failures);
        try std.testing.expectEqual(i, stats.allocation_failures);
    }
}

test "event loop supports high torrent counts with hashed lookup and slot reuse" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    const empty_fds = [_]posix.fd_t{};
    const torrent_count: u32 = 20_000;

    var reused_hash: [20]u8 = undefined;

    for (0..torrent_count) |idx| {
        var info_hash = @as([20]u8, @splat(0));
        var peer_id = @as([20]u8, @splat(0));
        std.mem.writeInt(u32, info_hash[0..4], @intCast(idx), .little);
        std.mem.writeInt(u32, peer_id[0..4], @intCast(idx), .big);
        info_hash[4] = 0xA5;
        peer_id[4] = 0x5A;

        const torrent_id = try el.addTorrentContext(.{
            .shared_fds = empty_fds[0..],
            .info_hash = info_hash,
            .peer_id = peer_id,
        });
        try std.testing.expectEqual(@as(TorrentId, @intCast(idx)), torrent_id);
        try std.testing.expectEqual(torrent_id, el.findTorrentIdByInfoHash(&info_hash));

        if (idx == 4_096) reused_hash = info_hash;
    }

    try std.testing.expectEqual(torrent_count, el.torrent_count);
    try std.testing.expectEqual(@as(?TorrentId, 4_096), el.findTorrentIdByInfoHash(&reused_hash));

    el.removeTorrent(4_096);
    try std.testing.expect(el.findTorrentIdByInfoHash(&reused_hash) == null);

    var replacement_hash = @as([20]u8, @splat(0));
    replacement_hash[0] = 0xFE;
    replacement_hash[1] = 0xED;
    replacement_hash[2] = 0xFA;
    replacement_hash[3] = 0xCE;
    replacement_hash[4] = 0x01;

    const replacement_id = try el.addTorrentContext(.{
        .shared_fds = empty_fds[0..],
        .info_hash = replacement_hash,
        .peer_id = @as([20]u8, @splat(1)),
    });
    // It takes the free slot, but not the id of the torrent that was there.
    try std.testing.expectEqual(torrent_count, el.torrents.items.len);
    try std.testing.expect(replacement_id != 4_096);
    try std.testing.expect(el.getTorrentContext(4_096) == null);
    el.removeTorrent(4_096);
    try std.testing.expect(el.getTorrentContext(replacement_id) != null);
    try std.testing.expectEqual(@as(?TorrentId, replacement_id), el.findTorrentIdByInfoHash(&replacement_hash));
}

test "removing a torrent frees its web seed manager" {
    const web_seed = @import("../net/web_seed.zig");
    const SimIO = @import("sim_io.zig").SimIO;
    const allocator = std.testing.allocator;
    var el = try EventLoopOf(SimIO).initBareWithIO(allocator, try SimIO.init(allocator, .{}), 0);
    defer el.deinit();

    const torrent_id = try el.addTorrentContext(.{
        .shared_fds = &.{},
        .info_hash = @splat(1),
        .peer_id = @splat(2),
    });
    const wsm = try allocator.create(web_seed.WebSeedManager);
    wsm.* = web_seed.WebSeedManager.init(allocator, &.{"http://127.0.0.1/a"}, "a", false, &.{}, 1, 1) catch |err| {
        allocator.destroy(wsm);
        return err;
    };
    try el.setWebSeeds(torrent_id, wsm);

    el.removeTorrent(torrent_id);
}

test "announce results are queued per torrent" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    const peers_a = try std.testing.allocator.alloc(net.Address, 1);
    peers_a[0] = try net.Address.parseIp4("127.0.0.1", 6881);
    const peers_b = try std.testing.allocator.alloc(net.Address, 2);
    peers_b[0] = try net.Address.parseIp4("127.0.0.2", 6882);
    peers_b[1] = try net.Address.parseIp4("127.0.0.3", 6883);

    try el.enqueueAnnounceResult(3, @splat(0), peers_a);
    try el.enqueueAnnounceResult(7, @splat(0), peers_b);

    el.announce_mutex.lock();
    defer el.announce_mutex.unlock();
    try std.testing.expectEqual(@as(usize, 2), el.announce_results.items.len);
    try std.testing.expectEqual(@as(TorrentId, 3), el.announce_results.items[0].torrent_id);
    try std.testing.expectEqual(@as(TorrentId, 7), el.announce_results.items[1].torrent_id);
    try std.testing.expectEqual(@as(usize, 1), el.announce_results.items[0].peers.len);
    try std.testing.expectEqual(@as(usize, 2), el.announce_results.items[1].peers.len);
}

test "peer candidates persist when connection capacity is exhausted" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    const empty_fds = [_]posix.fd_t{};
    const tid = try el.addTorrentContext(.{
        .shared_fds = empty_fds[0..],
        .info_hash = @as([20]u8, @splat(0xA1)),
        .peer_id = @as([20]u8, @splat(0xB2)),
    });

    const peer_a = try net.Address.parseIp4("127.0.0.10", 6882);
    const peer_b = try net.Address.parseIp4("127.0.0.11", 6883);

    try std.testing.expect(try el.enqueuePeerCandidate(peer_a, tid, .tracker));
    try std.testing.expect(try el.enqueuePeerCandidate(peer_b, tid, .tracker));
    try std.testing.expect(!try el.enqueuePeerCandidate(peer_a, tid, .tracker));

    el.max_half_open = 0;
    el.processPeerCandidates();

    try std.testing.expectEqual(@as(usize, 2), el.peerCandidateCount(tid));
    try std.testing.expectEqual(@as(u32, 0), el.peer_count);
    try std.testing.expectEqual(@as(u32, 0), el.half_open_count);
    // It goes on in the pass in which a connection becomes free.
    try std.testing.expectEqual(1, el.dialing_torrents.count());
}

test "a peer that closes the connection is dialed again after 30 seconds" {
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = EventLoopOf(SimIO);
    var el = try EL.initBareWithIO(std.testing.allocator, try SimIO.init(std.testing.allocator, .{ .socket_capacity = 4 }), 0);
    defer el.deinit();
    el.clock = Clock.simAtSecs(1000);
    el.encryption_mode = .disabled;
    el.transport_disposition = .tcp_only;
    const tid = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = @splat(0xA1), .peer_id = @splat(0xB2) });
    try std.testing.expect(try el.enqueuePeerCandidate(net.Address.initIp4(.{ 127, 0, 0, 10 }, 6882), tid, .tracker));

    el.processPeerCandidates();
    try std.testing.expectEqual(@as(u32, 1), el.peer_count);
    // A pass must not look at each torrent that has nobody to connect to.
    try std.testing.expectEqual(0, el.dialing_torrents.count());
    // libtorrent does this while it still has the connection of the time before
    // a restart, so the first attempt of a restarted seed can fail.
    el.removePeer(el.getTorrentContext(tid).?.peer_slots.items[0]);
    for (0..4) |_| try el.tick();
    try std.testing.expectEqual(@as(u32, 0), el.peer_count);

    el.clock.advanceSecs(29);
    el.processPeerCandidates();
    try std.testing.expectEqual(@as(u32, 0), el.peer_count);
    el.clock.advanceSecs(1);
    el.processPeerCandidates();
    try std.testing.expectEqual(@as(u32, 1), el.peer_count);
}

test "established peer count excludes half-open candidates" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    const empty_fds = [_]posix.fd_t{};
    const tid = try el.addTorrentContext(.{
        .shared_fds = empty_fds[0..],
        .info_hash = @as([20]u8, @splat(0xA3)),
        .peer_id = @as([20]u8, @splat(0xB4)),
    });

    el.peers[0].state = .connecting;
    el.peers[0].torrent_id = tid;
    el.attachPeerToTorrent(tid, 0);

    el.peers[1].state = .active_recv_header;
    el.peers[1].torrent_id = tid;
    el.attachPeerToTorrent(tid, 1);

    el.peers[2].state = .handshake_recv;
    el.peers[2].torrent_id = tid;
    el.attachPeerToTorrent(tid, 2);

    try std.testing.expectEqual(@as(u16, 3), el.peerCountForTorrent(tid));
    try std.testing.expectEqual(@as(u16, 2), el.establishedPeerCountForTorrent(tid));
}

test "private torrents reject peers found outside their tracker" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    const empty_fds = [_]posix.fd_t{};
    const tid = try el.addTorrentContext(.{
        .shared_fds = empty_fds[0..],
        .info_hash = @as([20]u8, @splat(0xC1)),
        .peer_id = @as([20]u8, @splat(0xD2)),
        .is_private = true,
    });

    const dht_peer = try net.Address.parseIp4("127.0.0.12", 6881);
    const pex_peer = try net.Address.parseIp4("127.0.0.13", 6881);
    const tracker_peer = try net.Address.parseIp4("127.0.0.14", 6882);

    try std.testing.expectError(error.PrivateTorrentPeerDiscoveryDisabled, el.enqueuePeerCandidate(dht_peer, tid, .dht));
    try std.testing.expectError(error.PrivateTorrentPeerDiscoveryDisabled, el.enqueuePeerCandidate(pex_peer, tid, .pex));
    try std.testing.expectError(error.PrivateTorrentPeerDiscoveryDisabled, el.enqueuePeerCandidate(dht_peer, tid, .manual));
    try std.testing.expect(try el.enqueuePeerCandidate(tracker_peer, tid, .tracker));
    try std.testing.expectEqual(@as(usize, 1), el.peerCandidateCount(tid));
}

test "peer and torrent membership indices stay consistent across swap-remove" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    const empty_fds = [_]posix.fd_t{};
    const tid0 = try el.addTorrentContext(.{
        .shared_fds = empty_fds[0..],
        .info_hash = @as([20]u8, @splat(0x11)),
        .peer_id = @as([20]u8, @splat(0x22)),
    });
    const tid1 = try el.addTorrentContext(.{
        .shared_fds = empty_fds[0..],
        .info_hash = @as([20]u8, @splat(0x33)),
        .peer_id = @as([20]u8, @splat(0x44)),
    });

    const torrent0_slots = [_]u16{ 0, 1, 2 };
    for (torrent0_slots) |slot| {
        el.peers[slot].state = .active_recv_header;
        el.peers[slot].torrent_id = tid0;
        el.peers[slot].availability_known = true;
        el.peers[slot].peer_choking = false;
        el.attachPeerToTorrent(tid0, slot);
        el.markActivePeer(slot);
        el.markIdle(slot);
    }

    el.peers[3].state = .active_recv_header;
    el.peers[3].torrent_id = tid1;
    el.peers[3].availability_known = true;
    el.peers[3].peer_choking = false;
    el.attachPeerToTorrent(tid1, 3);
    el.markActivePeer(3);
    el.markIdle(3);

    try std.testing.expectEqual(@as(usize, 4), el.active_peer_slots.items.len);
    try std.testing.expectEqual(@as(usize, 4), el.idle_peers.items.len);
    try std.testing.expectEqual(@as(usize, 2), el.torrents_with_peers.items.len);

    el.unmarkIdle(1);
    try std.testing.expectEqual(@as(?u16, null), el.peers[1].idle_peer_index);
    try std.testing.expectEqual(@as(?u16, 1), el.peers[3].idle_peer_index);
    try std.testing.expectEqual(@as(u16, 3), el.idle_peers.items[1]);

    el.unmarkActivePeer(1);
    try std.testing.expectEqual(@as(?u16, null), el.peers[1].active_peer_index);
    try std.testing.expectEqual(@as(?u16, 1), el.peers[3].active_peer_index);
    try std.testing.expectEqual(@as(u16, 3), el.active_peer_slots.items[1]);

    el.detachPeerFromTorrent(tid0, 1);
    try std.testing.expectEqual(@as(?u16, null), el.peers[1].torrent_peer_index);
    try std.testing.expectEqual(@as(?u16, 1), el.peers[2].torrent_peer_index);
    try std.testing.expectEqual(@as(u16, 2), el.getTorrentContext(tid0).?.peer_slots.items[1]);

    el.detachPeerFromTorrent(tid0, 0);
    try std.testing.expectEqual(@as(?u16, 0), el.peers[2].torrent_peer_index);
    try std.testing.expectEqual(@as(u16, 2), el.getTorrentContext(tid0).?.peer_slots.items[0]);

    el.detachPeerFromTorrent(tid0, 2);
    const tc0 = el.getTorrentContext(tid0).?;
    const tc1 = el.getTorrentContext(tid1).?;
    try std.testing.expectEqual(@as(usize, 0), tc0.peer_slots.items.len);
    try std.testing.expectEqual(@as(?u32, null), tc0.torrent_peer_list_index);
    try std.testing.expectEqual(@as(?u32, 0), tc1.torrent_peer_list_index);
    try std.testing.expectEqual(@as(usize, 1), el.torrents_with_peers.items.len);
    try std.testing.expectEqual(tid1, el.torrents_with_peers.items[0]);
}

test "removing a torrent closes peers omitted from its membership index" {
    const SimIO = @import("sim_io.zig").SimIO;
    const allocator = std.testing.allocator;
    var el = try EventLoopOf(SimIO).initBareWithIO(allocator, try SimIO.init(allocator, .{}), 0);
    defer el.deinit();
    const tid = try el.addTorrentContext(.{
        .shared_fds = &.{},
        .info_hash = @splat(91),
        .peer_id = @splat(72),
    });
    const dp = try dp_mod.createDownloadingPiece(allocator, 0, tid, 16384, 1);
    try el.downloading_pieces.put(allocator, .{ .torrent_id = tid, .piece_index = 0 }, dp);
    dp.peer_count = 1;
    const peer = &el.peers[0];
    peer.state = .active_recv_header;
    peer.torrent_id = tid;
    peer.current_piece = 0;
    peer.downloading_piece = dp;
    peer.piece_buf = dp.buf;
    el.peer_count = 1;
    // attachPeerToTorrent can fail to append under allocation pressure.
    try std.testing.expectEqual(@as(usize, 0), el.getTorrentContext(tid).?.peer_slots.items.len);
    el.removeTorrent(tid);
    try std.testing.expectEqual(PeerState.free, peer.state);
    try std.testing.expectEqual(@as(usize, 0), el.downloading_pieces.count());
}

test "a startup cancellation keeps its completion through a tick error" {
    const SimIO = @import("sim_io.zig").SimIO;
    const allocator = std.testing.allocator;
    var el = try EventLoopOf(SimIO).initBareWithIO(allocator, try SimIO.init(allocator, .{ .hostility = .none }), 0);
    defer el.deinit();
    el.io.fail_next_tick = true;
    try std.testing.expectError(error.InjectedTickFailure, el.cancelListenerOperation(&el.accept_completion));
    try std.testing.expectEqual(@as(usize, 1), el.io.loans.items.len);
    try el.io.tick(0);
    try std.testing.expectEqual(@as(usize, 0), el.io.loans.items.len);
}

test "shutdown refuses to release buffers while an I/O backend cannot drain" {
    const SimIO = @import("sim_io.zig").SimIO;
    const allocator = std.testing.allocator;
    var el = try EventLoopOf(SimIO).initBareWithIO(allocator, try SimIO.init(allocator, .{ .hostility = .none }), 0);
    defer {
        el.io.fail_all_ticks = false;
        el.deinit();
    }
    el.udp_fd = 1;
    try utp_handler.submitUtpSend(&el, "pending", .initIp4(.{ 127, 0, 0, 1 }, 0));
    el.io.fail_all_ticks = true;
    try std.testing.expect(!el.drainRemainingCqes());
    try std.testing.expect(el.utp_send_inflight != 0);
}

test "shutdown deadline covers final I/O drain and cannot be extended" {
    const SimIO = @import("sim_io.zig").SimIO;
    const signal = @import("signal.zig");
    const allocator = std.testing.allocator;
    var el = try EventLoopOf(SimIO).initBareWithIO(allocator, try SimIO.init(allocator, .{ .hostility = .none }), 0);
    defer signal.uninstallForTest();
    defer el.deinit();

    el.startDraining(30);
    try std.testing.expectEqual(el.clock.now() + 20, el.drain_deadline);
    try std.testing.expect(el.shutdown_deadline_pending);
    try std.testing.expect(el.drainRemainingCqes());
    try std.testing.expect(el.shutdown_deadline_pending);

    try el.io.advance(29 * std.time.ns_per_s);
    try std.testing.expect(!el.shutdown_deadline_expired);
    el.startDraining(60);
    try std.testing.expectEqual(el.clock.now() + 20, el.drain_deadline);
    try el.io.advance(std.time.ns_per_s);
    try std.testing.expect(el.shutdown_deadline_expired);
    try std.testing.expect(!el.running);
    try std.testing.expect(signal.isShutdownRequested());
}

test "normal shutdown retires its deadline before releasing the backend" {
    const SimIO = @import("sim_io.zig").SimIO;
    const allocator = std.testing.allocator;
    var el = try EventLoopOf(SimIO).initBareWithIO(allocator, try SimIO.init(allocator, .{ .hostility = .none }), 0);
    el.startDraining(30);
    el.deinit();
}

test "zero shutdown budget skips draining and caps cleanup at one second" {
    const SimIO = @import("sim_io.zig").SimIO;
    const signal = @import("signal.zig");
    const allocator = std.testing.allocator;
    var el = try EventLoopOf(SimIO).initBareWithIO(allocator, try SimIO.init(allocator, .{ .hostility = .none }), 0);
    defer signal.uninstallForTest();
    defer el.deinit();
    el.startDraining(0);
    try std.testing.expect(!el.running);
    try std.testing.expect(signal.isShutdownRequested());
    try std.testing.expect(el.shutdown_deadline_pending);
    try el.io.advance(std.time.ns_per_s);
    try std.testing.expect(el.shutdown_deadline_expired);
}

test "zero shutdown budget overrides an active drain" {
    const SimIO = @import("sim_io.zig").SimIO;
    const signal = @import("signal.zig");
    const allocator = std.testing.allocator;
    var el = try EventLoopOf(SimIO).initBareWithIO(allocator, try SimIO.init(allocator, .{ .hostility = .none }), 0);
    defer signal.uninstallForTest();
    defer el.deinit();
    el.startDraining(30);
    el.startDraining(0);
    try std.testing.expect(!el.running);
    try std.testing.expect(signal.isShutdownRequested());
    try std.testing.expect(el.shutdown_deadline_expired);
}

test "selectTransport always returns tcp when outgoing utp disabled" {
    const allocator = std.testing.allocator;
    var el = try EventLoop.initBare(allocator, 0);
    defer el.deinit();

    el.transport_disposition = TransportDisposition.tcp_only;

    // All calls should return TCP
    for (0..10) |_| {
        try std.testing.expectEqual(Transport.tcp, el.selectTransport());
    }
}

test "selectTransport prefers tcp when both outgoing enabled" {
    const allocator = std.testing.allocator;
    var el = try EventLoop.initBare(allocator, 0);
    defer el.deinit();

    el.transport_disposition = TransportDisposition.tcp_and_utp;

    try std.testing.expectEqual(Transport.tcp, el.selectTransport());
    try std.testing.expectEqual(Transport.tcp, el.selectTransport());
}

test "selectTransport consistently chooses tcp in mixed mode" {
    const allocator = std.testing.allocator;
    var el = try EventLoop.initBare(allocator, 0);
    defer el.deinit();

    el.transport_disposition = TransportDisposition.tcp_and_utp;

    var tcp_count: u32 = 0;
    var utp_count: u32 = 0;
    for (0..100) |_| {
        const t = el.selectTransport();
        if (t == .tcp) tcp_count += 1 else utp_count += 1;
    }
    try std.testing.expectEqual(@as(u32, 100), tcp_count);
    try std.testing.expectEqual(@as(u32, 0), utp_count);
}

test "selectTransport returns utp only when outgoing_tcp disabled" {
    const allocator = std.testing.allocator;
    var el = try EventLoop.initBare(allocator, 0);
    defer el.deinit();

    el.transport_disposition = TransportDisposition.utp_only;

    for (0..10) |_| {
        try std.testing.expectEqual(Transport.utp, el.selectTransport());
    }
}

test "selectTransport falls back to tcp when no outgoing enabled" {
    const allocator = std.testing.allocator;
    var el = try EventLoop.initBare(allocator, 0);
    defer el.deinit();

    el.transport_disposition = .{
        .outgoing_tcp = false,
        .outgoing_utp = false,
        .incoming_tcp = true,
        .incoming_utp = true,
    };

    // Falls back to TCP as a safe default
    for (0..10) |_| {
        try std.testing.expectEqual(Transport.tcp, el.selectTransport());
    }
}

test "dialing over uTP leaves the UDP socket to the next pass" {
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = EventLoopOf(SimIO);
    const Api = struct {
        el: *EL,
        torrents: [2]TorrentId,
        ticks: u32 = 0,

        /// As a request of the WebAPI that arrives in a nested tick.
        fn removeTorrents(_: *SimIO, context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.ticks += 1;
            for (self.torrents) |id| self.el.removeTorrent(id);
        }
    };
    var el = try EL.initBareWithIO(std.testing.allocator, try SimIO.init(std.testing.allocator, .{ .hostility = .none }), 0);
    defer el.deinit();
    el.clock = Clock.simAtSecs(1000);
    el.transport_disposition = .utp_only;
    var api: Api = .{ .el = &el, .torrents = undefined };
    for (&api.torrents, 1..) |*id, i| {
        id.* = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = @splat(@intCast(i)), .peer_id = @splat(9) });
        try std.testing.expect(try el.enqueuePeerCandidate(.initIp4(.{ 10, 0, 0, @intCast(i) }, 6881), id.*, .tracker));
    }

    el.io.pre_tick_ctx = &api;
    el.io.pre_tick_hook = Api.removeTorrents;
    el.processPeerCandidates();
    try std.testing.expectEqual(0, api.ticks);
    try std.testing.expectEqual(2, el.dialing_torrents.count());
    try std.testing.expectEqual(0, el.peer_count);

    el.io.pre_tick_hook = null;
    try el.tick();
    try std.testing.expect(el.udp_fd >= 0);
    try std.testing.expectEqual(2, el.peer_count);
    for (api.torrents) |id| try std.testing.expectEqual(1, el.peerCountForTorrent(id));
}

/// Overwrites what functions that have returned left on the stack.
noinline fn overwriteStack() void {
    var junk: [64 * 1024]u8 = undefined;
    @memset(&junk, 0x77);
    std.mem.doNotOptimizeAway(&junk);
}

test "the option of the UDP socket outlives a tick error" {
    const SimIO = @import("sim_io.zig").SimIO;
    const Fault = struct {
        /// The bind is the last step of the opening. The tick after it is for
        /// the size of the receive buffer.
        fn afterBind(io: *SimIO, _: ?*anyopaque) void {
            for (io.loans.items) |*loan| if (loan.op == .bind) {
                io.fail_next_tick = true;
            };
        }
    };
    var el = try EventLoopOf(SimIO).initBareWithIO(std.testing.allocator, try SimIO.init(std.testing.allocator, .{ .hostility = .none, .max_ops_per_tick = 1 }), 0);
    defer el.deinit();
    el.io.pre_tick_hook = Fault.afterBind;
    try el.startUtpListener();
    el.io.pre_tick_hook = null;
    overwriteStack();

    const option = for (el.io.loans.items) |*loan| {
        if (loan.op == .setsockopt) break loan.op.setsockopt;
    } else return error.NoOptionInFlight;
    try std.testing.expectEqual(posix.SO.RCVBUF, option.optname);
    try std.testing.expectEqualSlices(u8, &std.mem.toBytes(@as(c_int, 8 * 1024 * 1024)), option.optval);
    // This checks the lent bytes once more.
    try el.io.tick(0);
}

test "a socket that opens during shutdown does not connect" {
    const SimIO = @import("sim_io.zig").SimIO;
    const Seen = struct {
        steps: u32 = 0,

        fn look(io: *SimIO, context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            for (io.loans.items) |*loan| if (loan.op == .setsockopt or loan.op == .connect) {
                self.steps += 1;
            };
        }
    };
    var seen: Seen = .{};
    var el = try EventLoopOf(SimIO).initBareWithIO(std.testing.allocator, try SimIO.init(std.testing.allocator, .{ .hostility = .none, .max_ops_per_tick = 1 }), 0);
    const tid = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = @splat(1), .peer_id = @splat(2) });
    const slot = try el.addPeerForTorrent(.initIp4(.{ 10, 0, 0, 1 }, 6881), tid);
    try std.testing.expect(el.peers[slot].fd == -1 and el.peers[slot].connect_pending);
    el.io.pre_tick_ctx = &seen;
    el.io.pre_tick_hook = Seen.look;
    el.deinit();
    try std.testing.expectEqual(0, seen.steps);
}

test "an event loop that cannot be made leaves nothing behind" {
    const SimIO = @import("sim_io.zig").SimIO;
    const Maker = struct {
        fn make(allocator: std.mem.Allocator, hasher_threads: u32) !void {
            // The simulator is not what this is about.
            var el = try EventLoopOf(SimIO).initBareWithIO(allocator, try SimIO.init(std.testing.allocator, .{}), hasher_threads);
            el.deinit();
        }
    };
    for ([_]u32{ 0, 1 }) |threads| try std.testing.checkAllAllocationFailures(std.testing.allocator, Maker.make, .{threads});
}

test "an event loop whose first torrent fails leaves nothing behind" {
    const allocator = std.testing.allocator;
    const session = try session_mod.Session.load(allocator, "d4:infod6:lengthi5e4:name1:a12:piece lengthi16384e6:pieces20:" ++ @as([20]u8, @splat('h')) ++ "ee", "/tmp");
    defer session.deinit(allocator);
    const Maker = struct {
        fn make(failing: std.mem.Allocator, s: *const session_mod.Session, hasher_threads: u32) !void {
            var tracker: PieceTracker = undefined;
            var el = try EventLoop.init(failing, s, &tracker, &.{}, @splat(1), hasher_threads);
            el.deinit();
        }
    };
    for ([_]u32{ 0, 1 }) |threads| try std.testing.checkAllAllocationFailures(allocator, Maker.make, .{ &session, threads });
}

test "connected seeds and leechers split the peers of one torrent" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    const empty_fds = [_]posix.fd_t{};
    const tid = try el.addTorrentContext(.{
        .shared_fds = empty_fds[0..],
        .info_hash = @as([20]u8, @splat(0x55)),
        .peer_id = @as([20]u8, @splat(0x66)),
    });

    const slots = [_]u16{ 0, 1, 2 };
    for (slots) |slot| {
        el.peers[slot].state = .active_recv_header;
        el.peers[slot].torrent_id = tid;
        el.attachPeerToTorrent(tid, slot);
    }
    // Slot 0 has every piece, so it is a seed. Slot 1 has some. Slot 2 has no
    // availability yet and counts as a leecher.
    el.peers[0].availability = try Bitfield.init(std.testing.allocator, 4);
    el.peers[0].availability.?.count = 4;
    el.peers[1].availability = try Bitfield.init(std.testing.allocator, 4);
    el.peers[1].availability.?.count = 2;

    try std.testing.expectEqual(types.SeedCounts{ .seeds = 1, .leechers = 2 }, el.connectedSeedCounts(tid));
    try std.testing.expectEqual(types.SeedCounts{}, el.connectedSeedCounts(tid + 1));
}

// ── Tracked send FIFO tests ──────────────────────────────────

/// Install a bare TCP peer whose send completions take the no-op branch of
/// `peer_steps.sent`, so tests observe only the tracked-send FIFO.
fn testAddRawPeer(el: anytype, slot: u16, fd: posix.fd_t, torrent_id: TorrentId) void {
    const peer = &el.peers[slot];
    peer.* = .{
        .fd = fd,
        .state = .connecting,
        .mode = .outbound,
        .torrent_id = torrent_id,
        .address = net.Address.initIp4(.{ 127, 0, 0, 1 }, 6881),
    };
    el.peer_count += 1;
    el.markActivePeer(slot);
    el.attachPeerToTorrent(torrent_id, slot);
}

fn testQueueSend(el: anytype, slot: u16, data: []const u8) !*@import("buffer_pools.zig").PendingSend {
    const send_id = el.nextSendId();
    const ps = try el.trackPendingSendCopy(slot, send_id, data);
    el.submitPendingSend(ps);
    return ps;
}

fn testQueueVectoredSend(
    el: anytype,
    slot: u16,
    pieces: []const *@import("buffer_pools.zig").PieceBuffer,
) !*@import("buffer_pools.zig").PendingSend {
    const state = try el.acquireVectoredSendState(pieces.len);
    for (pieces, 0..) |piece, i| {
        const header = &state.headers[i];
        @memset(header, 0);
        state.iovecs[i * 2] = .{ .base = @ptrCast(header), .len = header.len };
        state.iovecs[i * 2 + 1] = .{ .base = @ptrCast(piece.buf.ptr), .len = piece.buf.len };
        state.piece_buffers[i] = piece;
    }
    const send_id = el.nextSendId();
    const ps = try el.trackPendingSendVectored(slot, send_id, state);
    el.submitPendingSend(ps);
    return ps;
}

fn testCheckActiveIndices(el: anytype) !void {
    for (el.pending_sends.items, 0..) |ps, i| {
        try std.testing.expectEqual(@as(u32, @intCast(i)), ps.active_index);
    }
}

const TestRecv = struct {
    completion: io_interface.Completion = .{},
    got: usize = 0,

    fn onRecv(ud: ?*anyopaque, _: *io_interface.Completion, result: io_interface.Result) io_interface.CallbackAction {
        const self: *TestRecv = @ptrCast(@alignCast(ud.?));
        self.got = result.recv catch 0;
        return .disarm;
    }
};

fn testRecvExact(el: anytype, fd: posix.fd_t, out: []u8) !void {
    var total: usize = 0;
    while (total < out.len) {
        var recv: TestRecv = .{};
        try el.io.recv(.{ .fd = fd, .buf = out[total..] }, &recv.completion, &recv, TestRecv.onRecv);
        try el.io.tick(1);
        if (recv.got == 0) break;
        total += recv.got;
    }
    try std.testing.expectEqual(out.len, total);
}

test "tracked sends preserve FIFO order through short writes" {
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = EventLoopOf(SimIO);
    const allocator = std.testing.allocator;
    var el = try EL.initBareWithIOCapacity(allocator, try SimIO.init(allocator, .{
        .socket_capacity = 4,
        .recv_queue_capacity_bytes = 1024,
        .max_ops_per_tick = 1,
        .hostility = .{ .short_stream = 1 },
    }), 0, 4);
    defer el.deinit();
    const tid = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = @splat(0x11), .peer_id = @splat(0x22) });
    const fds = try el.io.createSocketpair();
    defer el.io.closeSocket(fds[1]);
    const slot: u16 = 0;
    testAddRawPeer(&el, slot, fds[0], tid);

    const data_a = "abcde";
    const data_b = "0123456789";
    const data_c = "xyz";
    const expected = data_a ++ data_b ++ data_c;
    const ps_a = try testQueueSend(&el, slot, data_a);
    const ps_b = try testQueueSend(&el, slot, data_b);
    const ps_c = try testQueueSend(&el, slot, data_c);

    {
        const peer = &el.peers[slot];
        try std.testing.expect(peer.send_head == ps_a);
        try std.testing.expect(peer.send_tail == ps_c);
        try std.testing.expect(peer.send_inflight == ps_a);
        try std.testing.expectEqual(@as(u32, 3), peer.unsent_messages);
        try std.testing.expectEqual(expected.len, peer.unsent_owned_bytes);
        try std.testing.expect(peer.send_pending);
        try testCheckActiveIndices(&el);
    }

    var saw_b_after_a = false;
    var ticks: usize = 0;
    while (el.pending_sends.items.len != 0) : (ticks += 1) {
        try std.testing.expect(ticks < 10_000);
        try el.io.tick(1);
        try testCheckActiveIndices(&el);
        const peer = &el.peers[slot];
        if (peer.send_head) |head| {
            try std.testing.expectEqual(peer.send_head != null, peer.send_pending or peer.untracked_send_pending);
            if (head == ps_b and peer.send_inflight == ps_b) saw_b_after_a = true;
            if (head == ps_b) {
                try std.testing.expectEqual(@as(u32, 2), peer.unsent_messages);
                try std.testing.expectEqual(data_b.len + data_c.len, peer.unsent_owned_bytes);
            } else if (head == ps_c) {
                try std.testing.expectEqual(@as(u32, 1), peer.unsent_messages);
                try std.testing.expectEqual(data_c.len, peer.unsent_owned_bytes);
            } else {
                try std.testing.expect(head == ps_a);
                try std.testing.expectEqual(@as(u32, 3), peer.unsent_messages);
            }
        }
        if (peer.send_inflight) |inflight| {
            try std.testing.expect(inflight == peer.send_head);
        }
    }
    try std.testing.expect(saw_b_after_a);
    const peer = &el.peers[slot];
    try std.testing.expect(peer.send_head == null and peer.send_tail == null and peer.send_inflight == null);
    try std.testing.expectEqual(@as(u32, 0), peer.unsent_messages);
    try std.testing.expectEqual(@as(usize, 0), peer.unsent_owned_bytes);
    try std.testing.expect(!peer.send_pending);
    try std.testing.expectEqual(@as(u32, 0), el.pending_send_pool.in_use);

    el.io.config.hostility.short_stream = 0;
    var received: [expected.len]u8 = undefined;
    try testRecvExact(&el, fds[1], &received);
    try std.testing.expectEqualStrings(expected, &received);

    el.removePeer(slot);
}

test "an abandoned in-flight send does not disturb a peer that reuses its slot" {
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = EventLoopOf(SimIO);
    const allocator = std.testing.allocator;
    var el = try EL.initBareWithIOCapacity(allocator, try SimIO.init(allocator, .{
        .socket_capacity = 4,
        .recv_queue_capacity_bytes = 1024,
        .hostility = .none,
        .faults = .{ .send_latency_ns = 10_000 },
    }), 0, 4);
    defer el.deinit();
    const tid = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = @splat(0x33), .peer_id = @splat(0x44) });
    const slot: u16 = 0;

    const old_fds = try el.io.createSocketpair();
    testAddRawPeer(&el, slot, old_fds[0], tid);
    const old_a = try testQueueSend(&el, slot, "OLD-A");
    const old_b = try testQueueSend(&el, slot, "OLD-B");
    try std.testing.expect(el.peers[slot].send_head == old_a);
    try std.testing.expect(el.peers[slot].send_tail == old_b);
    try std.testing.expect(el.peers[slot].send_inflight == old_a);

    // Removing the peer abandons the in-flight send and frees the queued one.
    el.removePeer(slot);
    try std.testing.expect(old_a.abandoned and old_a.in_flight);
    try std.testing.expectEqual(@as(usize, 1), el.pending_sends.items.len);
    try std.testing.expect(el.pending_sends.items[0] == old_a);
    try std.testing.expectEqual(@as(u32, 1), el.pending_send_pool.in_use);
    try std.testing.expect(el.peers[slot].send_head == null and el.peers[slot].send_tail == null);
    try std.testing.expectEqual(@as(u32, 0), el.peers[slot].unsent_messages);
    el.io.closeSocket(old_fds[1]);

    // A brand-new peer takes the same slot and queues its own sends.
    const new_fds = try el.io.createSocketpair();
    defer el.io.closeSocket(new_fds[1]);
    testAddRawPeer(&el, slot, new_fds[0], tid);
    const new_c = try testQueueSend(&el, slot, "NEW-C");
    const new_d = try testQueueSend(&el, slot, "NEW-D");
    {
        const peer = &el.peers[slot];
        try std.testing.expect(peer.send_head == new_c);
        try std.testing.expect(peer.send_tail == new_d);
        try std.testing.expect(peer.send_inflight == new_c);
        try std.testing.expectEqual(@as(u32, 2), peer.unsent_messages);
        try std.testing.expectEqual(@as(usize, 10), peer.unsent_owned_bytes);
        try std.testing.expectEqual(@as(usize, 3), el.pending_sends.items.len);
        try testCheckActiveIndices(&el);
    }

    // Deliver only the abandoned send's CQE, which must not touch the new peer.
    try el.io.tick(1);
    {
        const peer = &el.peers[slot];
        try std.testing.expect(peer.send_head == new_c);
        try std.testing.expect(peer.send_tail == new_d);
        try std.testing.expect(peer.send_inflight == new_c);
        try std.testing.expectEqual(@as(u32, 2), peer.unsent_messages);
        try std.testing.expectEqual(@as(usize, 10), peer.unsent_owned_bytes);
        try std.testing.expect(peer.send_pending);
        try std.testing.expectEqual(@as(usize, 2), el.pending_sends.items.len);
        try std.testing.expectEqual(@as(u32, 2), el.pending_send_pool.in_use);
        for (el.pending_sends.items) |ps| try std.testing.expect(ps != old_a);
        try testCheckActiveIndices(&el);
    }

    var rounds: usize = 0;
    while (el.pending_sends.items.len != 0) : (rounds += 1) {
        try std.testing.expect(rounds < 10);
        try el.io.advance(10_000);
    }
    const peer = &el.peers[slot];
    try std.testing.expect(peer.send_head == null and peer.send_tail == null and peer.send_inflight == null);
    try std.testing.expectEqual(@as(u32, 0), peer.unsent_messages);
    try std.testing.expectEqual(@as(usize, 0), peer.unsent_owned_bytes);
    try std.testing.expect(!peer.send_pending);
    try std.testing.expectEqual(@as(u32, 0), el.pending_send_pool.in_use);

    var received: [10]u8 = undefined;
    try testRecvExact(&el, new_fds[1], &received);
    try std.testing.expectEqualStrings("NEW-CNEW-D", &received);

    el.removePeer(slot);
}

test "hasTooMuchUnsent tracks exact message and owned-byte thresholds" {
    const protocol = @import("protocol.zig");
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = EventLoopOf(SimIO);
    const allocator = std.testing.allocator;
    var el = try EL.initBareWithIOCapacity(allocator, try SimIO.init(allocator, .{
        .socket_capacity = 4,
        .recv_queue_capacity_bytes = 1024,
        .hostility = .none,
    }), 0, 260);
    defer el.deinit();
    const tid = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = @splat(0x55), .peer_id = @splat(0x66) });
    const slot: u16 = 0;

    const fds = try el.io.createSocketpair();
    defer el.io.closeSocket(fds[1]);
    testAddRawPeer(&el, slot, fds[0], tid);
    el.peers[slot].send_stalled = true;

    // Exactly the owned-byte limit is not too much; one more byte is.
    const limit: usize = 16 * 1024 * 1024;
    const big = try allocator.alloc(u8, limit);
    const big_ps = try el.trackPendingSendOwned(slot, el.nextSendId(), big);
    el.submitPendingSend(big_ps);
    try std.testing.expectEqual(@as(u32, 1), el.peers[slot].unsent_messages);
    try std.testing.expectEqual(limit, el.peers[slot].unsent_owned_bytes);
    try std.testing.expect(!protocol.hasTooMuchUnsent(&el, slot));

    // A vectored send adds a message but no owned bytes.
    const piece = try el.createPieceBuffer(16);
    const state = try el.acquireVectoredSendState(1);
    state.iovecs[0] = .{ .base = @ptrCast(big.ptr), .len = limit };
    state.iovecs[1] = .{ .base = @ptrCast(big.ptr), .len = 0 };
    state.piece_buffers[0] = piece;
    const vec_ps = try el.trackPendingSendVectored(slot, el.nextSendId(), state);
    el.submitPendingSend(vec_ps);
    try std.testing.expectEqual(@as(u32, 2), el.peers[slot].unsent_messages);
    try std.testing.expectEqual(limit, el.peers[slot].unsent_owned_bytes);
    try std.testing.expect(!protocol.hasTooMuchUnsent(&el, slot));

    _ = try testQueueSend(&el, slot, "x");
    try std.testing.expectEqual(@as(u32, 3), el.peers[slot].unsent_messages);
    try std.testing.expectEqual(limit + 1, el.peers[slot].unsent_owned_bytes);
    try std.testing.expect(protocol.hasTooMuchUnsent(&el, slot));

    el.removePeer(slot);
    try std.testing.expectEqual(@as(usize, 0), el.pending_sends.items.len);
    try std.testing.expectEqual(@as(u32, 0), el.pending_send_pool.in_use);
    try std.testing.expectEqual(@as(u32, 0), el.peers[slot].unsent_messages);
    try std.testing.expectEqual(@as(usize, 0), el.peers[slot].unsent_owned_bytes);

    // The message count has the same inclusive boundary.
    const fds2 = try el.io.createSocketpair();
    defer el.io.closeSocket(fds2[1]);
    testAddRawPeer(&el, slot, fds2[0], tid);
    el.peers[slot].send_stalled = true;
    for (0..protocol.max_unsent_messages) |_| _ = try testQueueSend(&el, slot, "y");
    try std.testing.expectEqual(protocol.max_unsent_messages, el.peers[slot].unsent_messages);
    try std.testing.expect(!protocol.hasTooMuchUnsent(&el, slot));
    _ = try testQueueSend(&el, slot, "y");
    try std.testing.expectEqual(protocol.max_unsent_messages + 1, el.peers[slot].unsent_messages);
    try std.testing.expect(protocol.hasTooMuchUnsent(&el, slot));

    el.removePeer(slot);
    try std.testing.expectEqual(@as(usize, 0), el.pending_sends.items.len);
    try std.testing.expectEqual(@as(u32, 0), el.pending_send_pool.in_use);
}

test "retryStalledSends recovers the FIFO after a failed submission" {
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = EventLoopOf(SimIO);
    const allocator = std.testing.allocator;
    var el = try EL.initBareWithIOCapacity(allocator, try SimIO.init(allocator, .{
        .socket_capacity = 4,
        .recv_queue_capacity_bytes = 1024,
        .hostility = .{ .submit_failure = 1 },
    }), 0, 4);
    defer el.deinit();
    const tid = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = @splat(0x77), .peer_id = @splat(0x88) });
    const fds = try el.io.createSocketpair();
    defer el.io.closeSocket(fds[1]);
    const slot: u16 = 0;
    testAddRawPeer(&el, slot, fds[0], tid);

    const ps_a = try testQueueSend(&el, slot, "AB");
    const peer = &el.peers[slot];
    // The failed submission rolls back its in-flight markers but keeps the FIFO.
    try std.testing.expect(peer.send_head == ps_a and peer.send_tail == ps_a);
    try std.testing.expect(peer.send_inflight == null);
    try std.testing.expect(!ps_a.in_flight);
    try std.testing.expect(peer.send_stalled and el.has_stalled_sends);
    try std.testing.expectEqual(@as(u32, 1), peer.unsent_messages);
    try std.testing.expectEqual(@as(usize, 2), peer.unsent_owned_bytes);

    const ps_b = try testQueueSend(&el, slot, "CDE");
    try std.testing.expect(peer.send_head == ps_a and peer.send_tail == ps_b);
    try std.testing.expect(ps_a.next_for_peer == ps_b and ps_b.prev_for_peer == ps_a);
    try std.testing.expect(peer.send_inflight == null);
    try std.testing.expectEqual(@as(u32, 2), peer.unsent_messages);
    try std.testing.expectEqual(@as(usize, 5), peer.unsent_owned_bytes);
    try testCheckActiveIndices(&el);

    el.io.config.hostility.submit_failure = 0;
    el.retryStalledSends();
    try std.testing.expect(!peer.send_stalled and !el.has_stalled_sends);
    try std.testing.expect(peer.send_inflight == ps_a);
    try std.testing.expect(ps_a.in_flight);
    try std.testing.expect(peer.send_head == ps_a and peer.send_tail == ps_b);

    var ticks: usize = 0;
    while (el.pending_sends.items.len != 0) : (ticks += 1) {
        try std.testing.expect(ticks < 100);
        try el.io.tick(1);
        try testCheckActiveIndices(&el);
    }
    try std.testing.expect(peer.send_head == null and peer.send_tail == null and peer.send_inflight == null);
    try std.testing.expectEqual(@as(u32, 0), peer.unsent_messages);
    try std.testing.expectEqual(@as(usize, 0), peer.unsent_owned_bytes);
    try std.testing.expect(!peer.send_pending);
    try std.testing.expectEqual(@as(u32, 0), el.pending_send_pool.in_use);

    var received: [5]u8 = undefined;
    try testRecvExact(&el, fds[1], &received);
    try std.testing.expectEqualStrings("ABCDE", &received);

    el.removePeer(slot);
}

test "tracked sends wait for an untracked partial send" {
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = EventLoopOf(SimIO);
    const allocator = std.testing.allocator;
    var el = try EL.initBareWithIOCapacity(allocator, try SimIO.init(allocator, .{
        .socket_capacity = 4,
        .recv_queue_capacity_bytes = 1024,
        .max_ops_per_tick = 1,
        .hostility = .{ .short_stream = 1 },
    }), 0, 4);
    defer el.deinit();
    const tid = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = @splat(0x99), .peer_id = @splat(0xAA) });
    const fds = try el.io.createSocketpair();
    defer el.io.closeSocket(fds[1]);
    const slot: u16 = 0;
    testAddRawPeer(&el, slot, fds[0], tid);

    const handshake = "UNTRACKED-HANDSHAKE";
    const tracked_a = "TRACKED-A";
    const tracked_b = "TRACKED-B";
    const expected = handshake ++ tracked_a ++ tracked_b;
    try peer_handler.submitUntrackedSend(&el, slot, handshake);
    const peer = &el.peers[slot];
    try std.testing.expect(peer.untracked_send_pending);
    try std.testing.expect(peer.send_inflight == null);
    const ps_a = try testQueueSend(&el, slot, tracked_a);
    const ps_b = try testQueueSend(&el, slot, tracked_b);
    try std.testing.expect(peer.send_inflight == null);
    try std.testing.expect(peer.send_head == ps_a and peer.send_tail == ps_b);
    try std.testing.expectEqual(@as(u32, 2), peer.unsent_messages);

    var ticks: usize = 0;
    while (peer.untracked_send_pending or el.pending_sends.items.len != 0) : (ticks += 1) {
        try std.testing.expect(ticks < 1000);
        try el.io.tick(1);
        try testCheckActiveIndices(&el);
        if (peer.untracked_send_pending) {
            try std.testing.expect(peer.send_inflight == null);
        }
    }
    try std.testing.expect(ticks > 1);
    try std.testing.expect(peer.send_head == null and peer.send_tail == null and peer.send_inflight == null);
    try std.testing.expectEqual(@as(u32, 0), peer.unsent_messages);
    try std.testing.expectEqual(@as(usize, 0), peer.unsent_owned_bytes);
    try std.testing.expect(!peer.send_pending);
    try std.testing.expectEqual(@as(u32, 0), el.pending_send_pool.in_use);

    el.io.config.hostility.short_stream = 0;
    var received: [expected.len]u8 = undefined;
    try testRecvExact(&el, fds[1], &received);
    try std.testing.expectEqualStrings(expected, &received);

    el.removePeer(slot);
}

test "a failed partial-send continuation removes the peer and releases its FIFO" {
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = EventLoopOf(SimIO);
    const allocator = std.testing.allocator;
    var el = try EL.initBareWithIOCapacity(allocator, try SimIO.init(allocator, .{
        .socket_capacity = 4,
        .recv_queue_capacity_bytes = 1024,
        .max_ops_per_tick = 1,
        .hostility = .{ .short_stream = 1 },
    }), 0, 4);
    defer el.deinit();
    const tid = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = @splat(0xBB), .peer_id = @splat(0xCC) });
    const fds = try el.io.createSocketpair();
    defer el.io.closeSocket(fds[1]);
    const slot: u16 = 0;
    testAddRawPeer(&el, slot, fds[0], tid);

    const ps_a = try testQueueSend(&el, slot, "ABCDEF");
    const ps_b = try testQueueSend(&el, slot, "GHIJKL");
    try std.testing.expect(ps_a != ps_b);
    try std.testing.expect(el.peers[slot].send_inflight == ps_a);
    try std.testing.expectEqual(@as(u32, 2), el.peers[slot].unsent_messages);

    const FailContinue = struct {
        fn arm(io: *SimIO, _: ?*anyopaque) void {
            io.config.hostility.submit_failure = 1;
        }
    };
    el.io.pre_tick_hook = FailContinue.arm;
    try el.io.tick(1);
    el.io.pre_tick_hook = null;
    el.io.config.hostility.submit_failure = 0;

    try std.testing.expectEqual(.free, el.peers[slot].state);
    try std.testing.expectEqual(@as(usize, 0), el.pending_sends.items.len);
    try std.testing.expectEqual(@as(u32, 0), el.pending_send_pool.in_use);
    try std.testing.expectEqual(@as(u32, 0), el.small_send_pool.in_use);
    try std.testing.expect(el.peers[slot].send_head == null and el.peers[slot].send_tail == null and el.peers[slot].send_inflight == null);
    try std.testing.expectEqual(@as(u32, 0), el.peers[slot].unsent_messages);
    try std.testing.expectEqual(@as(usize, 0), el.peers[slot].unsent_owned_bytes);
}

test "a second failed submission during retryStalledSends removes the peer" {
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = EventLoopOf(SimIO);
    const allocator = std.testing.allocator;
    var el = try EL.initBareWithIOCapacity(allocator, try SimIO.init(allocator, .{
        .socket_capacity = 4,
        .recv_queue_capacity_bytes = 1024,
        .hostility = .{ .submit_failure = 1 },
    }), 0, 4);
    defer el.deinit();
    const tid = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = @splat(0xDD), .peer_id = @splat(0xEE) });
    const fds = try el.io.createSocketpair();
    defer el.io.closeSocket(fds[1]);
    const slot: u16 = 0;
    testAddRawPeer(&el, slot, fds[0], tid);

    const ps_a = try testQueueSend(&el, slot, "AB");
    _ = try testQueueSend(&el, slot, "CDE");
    const peer = &el.peers[slot];
    try std.testing.expect(peer.send_stalled and el.has_stalled_sends);
    try std.testing.expect(peer.send_inflight == null);
    try std.testing.expectEqual(@as(u32, 2), peer.unsent_messages);

    el.retryStalledSends();
    try std.testing.expect(!el.has_stalled_sends);
    try std.testing.expectEqual(.free, peer.state);
    try std.testing.expectEqual(@as(usize, 0), el.pending_sends.items.len);
    try std.testing.expectEqual(@as(u32, 0), el.pending_send_pool.in_use);
    try std.testing.expectEqual(@as(u32, 0), el.small_send_pool.in_use);
    try std.testing.expect(peer.send_head == null and peer.send_tail == null and peer.send_inflight == null);
    try std.testing.expectEqual(@as(u32, 0), peer.unsent_messages);
    try std.testing.expectEqual(@as(usize, 0), peer.unsent_owned_bytes);
    _ = ps_a;
}

test "interleaved peer removals keep active indices and release vectored piece buffers" {
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = EventLoopOf(SimIO);
    const allocator = std.testing.allocator;
    var el = try EL.initBareWithIOCapacity(allocator, try SimIO.init(allocator, .{
        .socket_capacity = 8,
        .recv_queue_capacity_bytes = 1024,
        .max_ops_per_tick = 1,
        .hostility = .none,
        .faults = .{ .send_latency_ns = 10_000 },
    }), 0, 8);
    defer el.deinit();
    const tid = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = @splat(0xF1), .peer_id = @splat(0xF2) });
    const fds0 = try el.io.createSocketpair();
    defer el.io.closeSocket(fds0[1]);
    const fds1 = try el.io.createSocketpair();
    defer el.io.closeSocket(fds1[1]);
    const fds2 = try el.io.createSocketpair();
    defer el.io.closeSocket(fds2[1]);
    testAddRawPeer(&el, 0, fds0[0], tid);
    testAddRawPeer(&el, 1, fds1[0], tid);
    testAddRawPeer(&el, 2, fds2[0], tid);

    const p0a = try el.createPieceBuffer(16);
    const p0b = try el.createPieceBuffer(16);
    const p1a = try el.createPieceBuffer(16);
    const p2a = try el.createPieceBuffer(16);

    const v0 = try testQueueVectoredSend(&el, 0, &.{ p0a, p0b });
    const a0 = try testQueueSend(&el, 0, "A0");
    const v1 = try testQueueVectoredSend(&el, 1, &.{p1a});
    const b1 = try testQueueSend(&el, 1, "B1");
    const c2 = try testQueueSend(&el, 2, "C2");
    const v2 = try testQueueVectoredSend(&el, 2, &.{p2a});
    const d2 = try testQueueSend(&el, 2, "D2");
    try std.testing.expect(el.peers[0].send_head == v0 and el.peers[0].send_tail == a0);
    try std.testing.expect(el.peers[0].send_inflight == v0);
    try std.testing.expect(el.peers[1].send_head == v1 and el.peers[1].send_tail == b1);
    try std.testing.expect(el.peers[1].send_inflight == v1);
    try std.testing.expect(el.peers[2].send_head == c2 and el.peers[2].send_tail == d2);
    try std.testing.expect(el.peers[2].send_inflight == c2);
    try std.testing.expect(v2.prev_for_peer == c2 and v2.next_for_peer == d2);
    try std.testing.expectEqual(@as(usize, 7), el.pending_sends.items.len);
    try testCheckActiveIndices(&el);

    el.removePeer(0);
    try std.testing.expect(v0.abandoned and v0.in_flight);
    try std.testing.expectEqual(@as(usize, 6), el.pending_sends.items.len);
    try std.testing.expectEqual(@as(u32, 1), p0a.ref_count);
    try std.testing.expectEqual(@as(u32, 1), p0b.ref_count);
    try testCheckActiveIndices(&el);

    try el.io.tick(1);
    try std.testing.expectEqual(@as(u32, 0), p0a.ref_count);
    try std.testing.expectEqual(@as(u32, 0), p0b.ref_count);
    try std.testing.expectEqual(@as(usize, 5), el.pending_sends.items.len);
    try testCheckActiveIndices(&el);

    el.removePeer(2);
    try std.testing.expect(c2.abandoned and c2.in_flight);
    try std.testing.expectEqual(@as(u32, 0), p2a.ref_count);
    try std.testing.expectEqual(@as(usize, 3), el.pending_sends.items.len);
    try testCheckActiveIndices(&el);

    el.removePeer(1);
    try std.testing.expect(v1.abandoned and v1.in_flight);
    try std.testing.expectEqual(@as(u32, 1), p1a.ref_count);
    try std.testing.expectEqual(@as(usize, 2), el.pending_sends.items.len);
    try testCheckActiveIndices(&el);

    var ticks: usize = 0;
    while (el.pending_sends.items.len != 0) : (ticks += 1) {
        try std.testing.expect(ticks < 10);
        try el.io.tick(1);
        try testCheckActiveIndices(&el);
    }
    try std.testing.expectEqual(@as(u32, 0), p1a.ref_count);
    try std.testing.expectEqual(@as(u32, 0), el.pending_send_pool.in_use);
    try std.testing.expectEqual(@as(u32, 0), el.small_send_pool.in_use);
    try std.testing.expectEqual(@as(usize, 0), el.piece_buffer_pool.live_bytes);
}

test "removing a peer frees its crypto state and slot reuse starts clean" {
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = EventLoopOf(SimIO);
    const Rc4 = @import("../crypto/rc4.zig").Rc4;
    const allocator = std.testing.allocator;
    const key: [20]u8 = @splat(0x42);
    const crypto_state: mse.PeerCrypto = .{
        .encrypt = Rc4.initDiscardBep6(&key),
        .decrypt = Rc4.initDiscardBep6(&key),
        .crypto_method = mse.crypto_rc4,
    };

    var el = try EL.initBareWithIO(allocator, try SimIO.init(allocator, .{ .socket_capacity = 4 }), 0);
    defer el.deinit();
    const info_hash: [20]u8 = @splat(0xAB);
    const tid = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = info_hash, .peer_id = @splat(0xCC) });

    for (0..2) |_| {
        const fds = try el.io.createSocketpair();
        const peer = &el.peers[0];
        peer.* = .{
            .fd = fds[0],
            .state = .active_recv_header,
            .mode = .inbound,
            .torrent_id = tid,
            .address = net.Address.initIp4(.{ 10, 0, 0, 1 }, 6881),
        };
        el.peer_count = 1;
        el.markActivePeer(0);
        el.attachPeerToTorrent(tid, 0);
        try peer.installCrypto(allocator, crypto_state);
        try std.testing.expect(peer.crypto != null);
        try std.testing.expect(peer.isEncrypted());

        el.removePeer(0);
        try std.testing.expectEqual(PeerState.free, el.peers[0].state);
        try std.testing.expect(el.peers[0].crypto == null);
        try std.testing.expect(!el.peers[0].isEncrypted());
        try std.testing.expectEqual(@as(u16, 0), el.peer_count);
    }
}

test "quarantined peer frees crypto when its last completion drains" {
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = EventLoopOf(SimIO);
    const Rc4 = @import("../crypto/rc4.zig").Rc4;
    const allocator = std.testing.allocator;
    const key: [20]u8 = @splat(0x24);
    const crypto_state: mse.PeerCrypto = .{
        .encrypt = Rc4.initDiscardBep6(&key),
        .decrypt = Rc4.initDiscardBep6(&key),
        .crypto_method = mse.crypto_rc4,
    };

    var el = try EL.initBareWithIO(allocator, try SimIO.init(allocator, .{ .socket_capacity = 4 }), 0);
    defer el.deinit();
    const info_hash: [20]u8 = @splat(0xAC);
    const tid = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = info_hash, .peer_id = @splat(0xCD) });
    const fds = try el.io.createSocketpair();
    const slot = try el.addInboundPeer(tid, fds[0], net.Address.initIp4(.{ 10, 0, 0, 2 }, 6881));
    try el.peers[slot].installCrypto(allocator, crypto_state);
    try std.testing.expect(el.peers[slot].crypto != null);

    el.removePeer(slot);
    try std.testing.expectEqual(PeerState.disconnecting, el.peers[slot].state);
    var ticks: usize = 0;
    while (el.peers[slot].state != .free) : (ticks += 1) {
        try std.testing.expect(ticks < 16);
        try el.tick();
    }
    try std.testing.expect(el.peers[slot].crypto == null);
    try std.testing.expectEqual(@as(u16, 0), el.peer_count);
}

test "event loop teardown frees live peer crypto state" {
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = EventLoopOf(SimIO);
    const Rc4 = @import("../crypto/rc4.zig").Rc4;
    const allocator = std.testing.allocator;
    const key: [20]u8 = @splat(0x77);
    const crypto_state: mse.PeerCrypto = .{
        .encrypt = Rc4.initDiscardBep6(&key),
        .decrypt = Rc4.initDiscardBep6(&key),
        .crypto_method = mse.crypto_rc4,
    };

    var el = try EL.initBareWithIO(allocator, try SimIO.init(allocator, .{ .socket_capacity = 4 }), 0);
    const tid = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = @splat(0xAD), .peer_id = @splat(0xCE) });
    const fds = try el.io.createSocketpair();
    const slot = try el.addInboundPeer(tid, fds[0], net.Address.initIp4(.{ 10, 0, 0, 3 }, 6881));
    try el.peers[slot].installCrypto(allocator, crypto_state);
    try std.testing.expect(el.peers[slot].crypto != null);
    el.deinit();
}

test "lazy daemon event loop initializes peer slots only when used" {
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = EventLoopOf(SimIO);
    const allocator = std.testing.allocator;
    var el = try EL.initBareWithIOLazy(allocator, try SimIO.init(allocator, .{}), 0);
    defer el.deinit();

    try std.testing.expectEqual(@as(usize, 0), el.peer_initialized);
    try std.testing.expectEqual(@as(usize, 0), el.peerSlots().len);
    try std.testing.expectEqual(@as(usize, 0), el.pending_send_pool.fresh);

    // Storage exists, but slot 0 is not a peer until allocSlot initializes it.
    el.peers[0].state = .active_recv_header;
    el.peers[0].address = net.Address.initIp4(.{ 127, 0, 0, 1 }, 6881);
    try std.testing.expect(el.getPeerView(0) == null);

    const first = el.allocSlot() orelse return error.OutOfMemory;
    try std.testing.expectEqual(@as(u16, 0), first);
    try std.testing.expectEqual(@as(usize, 1), el.peer_initialized);
    try std.testing.expectEqual(@as(usize, 1), el.peerSlots().len);
    try std.testing.expect(el.getPeerView(0) == null);
    el.peers[first].state = .active_recv_header;
    el.peers[first].address = net.Address.initIp4(.{ 127, 0, 0, 1 }, 6882);
    const view = el.getPeerView(first) orelse return error.MissingPeerView;
    try std.testing.expectEqual(@as(u16, 6882), view.address.getPort());

    const second = el.allocSlot() orelse return error.OutOfMemory;
    try std.testing.expectEqual(@as(u16, 1), second);
    try std.testing.expectEqual(@as(usize, 2), el.peer_initialized);
    el.peers[second].state = .free;
    el.peers[first].state = .free;
    try std.testing.expectEqual(@as(?u16, 0), el.allocSlot());
    try std.testing.expectEqual(@as(usize, 2), el.peer_initialized);
}
