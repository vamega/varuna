const std = @import("std");
const posix = @import("posix_compat");
const bound_socket = @import("bound_socket.zig");
const io_interface = @import("io_interface.zig");
const net = @import("net_compat");
const UncheckedPieces = @import("unchecked_pieces.zig").UncheckedPieces;
const Bitfield = @import("../bitfield.zig").Bitfield;
const PieceTracker = @import("../torrent/piece_tracker.zig").PieceTracker;
const session_mod = @import("../torrent/session.zig");
const ext = @import("../net/extensions.zig");
const pex_mod = @import("../net/pex.zig");
const mse = @import("../crypto/mse.zig");
const RateLimiter = @import("rate_limiter.zig").RateLimiter;
const SuperSeedState = @import("super_seed.zig").SuperSeedState;
const MerkleCache = @import("../torrent/merkle_cache.zig").MerkleCache;
const MissingHashes = @import("../torrent/missing_hashes.zig").MissingHashes;
const WebSeedManager = @import("../net/web_seed.zig").WebSeedManager;
const peer_candidates = @import("peer_candidates.zig");
const disk_failure = @import("disk_failure.zig");

// ── Constants ────────────────────────────────────────────

pub const max_peers: u16 = 4096;
/// Names a torrent in the event loop. An id is never given out twice, so work
/// that outlives its torrent finds nothing, and never another torrent. The low
/// bits are the index of a slot in `EventLoop.torrents`, and the high bits count
/// how often the slot was used before.
pub const TorrentId = u32;
pub const TorrentIndex = u20;
/// Added to an id to get the next one for the same slot.
pub const torrent_generation_step: TorrentId = 1 << @bitSizeOf(TorrentIndex);

// ── Peer ──────────────────────────────────────────────────

pub const PeerMode = enum {
    outbound, // we connected out -- we request pieces
    inbound, // peer connected to us -- we serve pieces
};

pub const Transport = enum {
    tcp,
    utp,
};

pub const SocketSetupStage = enum(u8) {
    none,
    tcp_nodelay,
    rcvbuf,
    sndbuf,
};

pub const SocketSetupAfter = enum(u8) {
    none,
    inbound_handshake_recv,
    outbound_connect,
};

pub const extra_prefetch_piece_count: usize = 2;

pub const PrefetchPiece = struct {
    piece: ?u32 = null,
    buf: ?[]u8 = null,
    downloading_piece: ?*@import("downloading_piece.zig").DownloadingPiece = null,
    blocks_expected: u32 = 0,
    blocks_received: u32 = 0,
    pipeline_sent: u32 = 0,
};

pub const PeerState = enum {
    free,
    connecting,
    mse_handshake_send, // MSE/PE: sending during async MSE handshake (outbound)
    mse_handshake_recv, // MSE/PE: receiving during async MSE handshake (outbound)
    mse_resp_send, // MSE/PE: sending during async MSE handshake (inbound responder)
    mse_resp_recv, // MSE/PE: receiving during async MSE handshake (inbound responder)
    handshake_send,
    handshake_recv,
    extension_handshake_send, // BEP 10: sending extension handshake after peer handshake
    outbound_bitfield_send, // sending bitfield after outbound extension handshake (so peer learns what we have)
    inbound_handshake_recv,
    inbound_handshake_send, // sending our handshake back
    inbound_extension_handshake_send, // BEP 10: sending extension handshake (inbound)
    inbound_bitfield_send, // sending bitfield
    inbound_unchoke_send, // sending unchoke
    active_recv_header,
    active_recv_body,
    disconnecting,
};

pub const BlockRequest = struct { piece_index: u32, block_offset: u32, block_length: u32 };

/// Where a message is received, there is room for the length of the next one too,
/// so that a stream of messages needs one receive for each and not two.
pub const next_header_len = 4;
/// Longer messages take a buffer of `message_buffers`.
pub const small_body_len = 16;

/// The timer passes look at this dense array before touching a peer.
/// Indexed by the same stable slot and reset whenever that slot is reused.
pub const PeerTimes = struct {
    last_activity: i64 = 0,
    /// Monotonic seconds when this peer last entered a non-empty request
    /// queue, or when the last PIECE response refreshed that queue.
    request_started_at: i64 = 0,
};

pub const Peer = struct {
    fd: posix.fd_t = -1,
    state: PeerState = .free,
    mode: PeerMode = .outbound,
    transport: Transport = .tcp,
    torrent_id: TorrentId = 0,
    address: net.Address = undefined,
    utp_slot: ?u16 = null, // UtpManager slot index (only for uTP peers)

    // Recv state: small header buffer, then body on demand
    header_buf: [4]u8 = undefined,
    header_offset: usize = 0,
    handshake_buf: [68]u8 = undefined,
    handshake_offset: usize = 0,
    small_body_buf: [small_body_len + next_header_len]u8 = undefined,
    /// The message alone. `next_header_len` more bytes follow it in memory.
    body_buf: ?[]u8 = null,
    /// Null for `small_body_buf`.
    body_class: ?@import("buffer_pools.zig").MessageBufferPool.Class = null,
    /// Goes past `body_expected` if the next header has started.
    body_offset: usize = 0,
    body_expected: usize = 0,

    // Peer wire state
    send_pending: bool = false,
    /// Intrusive FIFO of non-abandoned tracked sends for this peer. The
    /// PendingSend pointers live in a fixed pool backing array and never move.
    send_head: ?*@import("buffer_pools.zig").PendingSend = null,
    send_tail: ?*@import("buffer_pools.zig").PendingSend = null,
    /// The currently in-flight tracked send on this peer, if any. Cleared
    /// before `send_head` is advanced and on abandonment.
    send_inflight: ?*@import("buffer_pools.zig").PendingSend = null,
    /// Exact count of non-abandoned tracked sends owned by this peer.
    unsent_messages: u32 = 0,
    /// Exact sum of `owned.buf.len` for non-abandoned owned sends.
    unsent_owned_bytes: usize = 0,
    /// The backend refused the next send. `retryStalledSends` tries once more.
    send_stalled: bool = false,
    recv_pending: bool = false,
    connect_pending: bool = false,
    /// `half_open_count` counts this peer.
    half_open: bool = false,
    socket_setup_stage: SocketSetupStage = .none,
    socket_setup_after: SocketSetupAfter = .none,
    socket_setup_optval: [16]u8 = undefined,
    untracked_send_pending: bool = false,
    // Peer removal quarantine: embedded connect/recv/untracked-send
    // completions still owned by the backend after close. The slot stays
    // `.disconnecting` until this reaches zero.
    disconnecting_completions: u8 = 0,
    peer_choking: bool = true,
    am_choking: bool = true,
    am_interested: bool = false,
    peer_interested: bool = false,
    availability_known: bool = false,
    /// It did not give the hashes that it was asked for, see `hash_messages.zig`.
    ask_hashes_after: i64 = 0,
    availability: ?Bitfield = null,

    // Remote peer identification (from handshake)
    remote_peer_id: [20]u8 = @as([20]u8, @splat(0)),
    has_peer_id: bool = false,

    // Timing and stats
    bytes_downloaded_from: u64 = 0, // bytes we received from this peer
    bytes_uploaded_to: u64 = 0, // bytes we sent to this peer

    // Per-peer speed tracking (rolling window, updated every ~2s in tick)
    last_speed_check: i64 = 0,
    last_dl_bytes: u64 = 0,
    last_ul_bytes: u64 = 0,
    current_dl_speed: u64 = 0,
    current_ul_speed: u64 = 0,

    // Piece download state
    current_piece: ?u32 = null,
    piece_buf: ?[]u8 = null,
    torrent_peer_index: ?u16 = null,
    /// How many of the torrent's `new_pieces` this peer has been told.
    new_pieces_told: u32 = 0,
    idle_peer_index: ?u16 = null,
    active_peer_index: ?u16 = null,
    blocks_received: u32 = 0,
    blocks_expected: u32 = 0,
    pipeline_sent: u32 = 0,
    inflight_requests: u32 = 0,
    /// What the peer asked for and the upload limit holds back.
    waiting_requests: std.ArrayList(BlockRequest) = .empty,
    /// Last request queue target used by the peer policy. Exposed in diagnostics
    /// so real-swarm runs can tell whether uTP is request-starved.
    request_target_depth: u32 = 0,
    /// Monotonic seconds when this peer last sent us a PIECE block.
    last_piece_received_at: i64 = 0,

    // Multi-source piece assembly: shared DownloadingPiece for current and next piece.
    downloading_piece: ?*@import("downloading_piece.zig").DownloadingPiece = null,
    next_downloading_piece: ?*@import("downloading_piece.zig").DownloadingPiece = null,

    // Pre-claimed next piece (pipeline overlap: requests sent before current piece completes)
    next_piece: ?u32 = null,
    next_piece_buf: ?[]u8 = null,
    next_blocks_expected: u32 = 0,
    next_blocks_received: u32 = 0,
    next_pipeline_sent: u32 = 0,
    extra_prefetch_pieces: [extra_prefetch_piece_count]PrefetchPiece =
        @as([extra_prefetch_piece_count]PrefetchPiece, @splat(.{})),

    // BEP 10 extension protocol state
    extensions_supported: bool = false, // peer advertised BEP 10 support
    extension_ids: ?ext.ExtensionIds = null, // peer's extension ID mapping

    // BEP 21: partial seed (upload_only) — peer has some pieces and is
    // willing to upload but not interested in downloading from us.
    upload_only: bool = false,

    // BEP 11 PEX state (per-peer, tracks what we have sent to this peer)
    pex_state: ?*pex_mod.PexState = null,

    // Trust tracking (Smart Ban Phase 0)
    hashfails: u8 = 0, // pieces that failed hash verification from this peer
    trust_points: i8 = 0, // reputation: decremented on failure, incremented on success

    // MSE/PE (BEP 6) encryption state. Allocated only for encrypted peers, so
    // plaintext and unused slots carry a single null pointer instead of two
    // RC4 cipher states.
    crypto: ?*mse.PeerCrypto = null,
    // Async MSE handshake state (heap-allocated, freed on completion/disconnect)
    proxy_tls: ?*@import("proxy_tls.zig").Tunnel = null,
    proxy_handshake: ?*@import("proxy.zig").Handshake = null,
    mse_initiator: ?*mse.MseInitiatorHandshake = null,
    mse_responder: ?*mse.MseResponderHandshake = null,
    mse_known_hashes: ?[]const [20]u8 = null,
    /// The torrent of the key in the MSE handshake of an inbound peer. Its BitTorrent
    /// handshake must name the same one. Zero is a torrent, too.
    mse_torrent_id: ?TorrentId = null,
    // Track whether this peer previously rejected MSE (don't retry on reconnect)
    mse_rejected: bool = false,
    // Track whether we're in MSE fallback (reconnecting without MSE)
    mse_fallback: bool = false,
    // Whether this is the second connection, because of `needsNewKey`.
    mse_has_new_key: bool = false,
    // What is still to be sent of the message on `send_completion`. The state
    // machine only advances once all of it was sent.
    untracked_unsent: []const u8 = &.{},
    // Remaining buffer to fill for the current MSE recv operation on ordered
    // stream transports that do not submit a backend recv for each MSE chunk.
    mse_recv_remaining: []u8 = &.{},

    // Caller-owned completion for the peer's in-flight recv on the
    // io_interface backend. Recvs are naturally serial per peer (handshake,
    // header, body, MSE chunks); only one is in flight at a time. The
    // callback (`peer_handler.peerRecvComplete`) re-derives the slot via
    // pointer arithmetic on `EventLoop.peers` and dispatches.
    recv_completion: io_interface.Completion = .{},

    /// Completion for outbound socket / connect ops on the
    /// io_interface backend. Socket creation (`io.socket`) and connect
    /// (`io.connect`) are a sequential pair during outbound peer
    /// initialisation; they reuse the same completion since only one
    /// is in flight at any moment.
    connect_completion: io_interface.Completion = .{},
    opening: bound_socket.Opening = .{},

    /// Completion for **untracked** peer wire sends (handshake, MSE,
    /// extension handshake, choke/unchoke acks — anything that doesn't
    /// own a heap buffer that needs to outlive the SQE). Untracked
    /// sends are gated by `send_pending` and serialized per peer.
    /// Tracked sends (PendingSend) embed their own completion.
    send_completion: io_interface.Completion = .{},

    /// True when the peer has an established RC4 cipher.
    pub fn isEncrypted(self: *const Peer) bool {
        return if (self.crypto) |c| c.isEncrypted() else false;
    }

    /// Encrypt a buffer in-place before sending. No-op for plaintext peers.
    pub fn encryptBuf(self: *Peer, buf: []u8) void {
        if (self.crypto) |c| c.encryptBuf(buf);
    }

    /// Decrypt a buffer in-place after receiving. No-op for plaintext peers.
    pub fn decryptBuf(self: *Peer, buf: []u8) void {
        if (self.crypto) |c| c.decryptBuf(buf);
    }

    /// Attach established MSE state. Plaintext values allocate nothing and
    /// clear any old state; installing over an existing encrypted peer reuses
    /// its allocation. Allocation failure leaves `crypto` untouched.
    pub fn installCrypto(self: *Peer, allocator: std.mem.Allocator, value: mse.PeerCrypto) !void {
        if (!value.isEncrypted()) {
            self.clearCrypto(allocator);
            return;
        }
        if (self.crypto) |ptr| {
            ptr.* = value;
            return;
        }
        const ptr = try allocator.create(mse.PeerCrypto);
        ptr.* = value;
        self.crypto = ptr;
    }

    /// Free any installed MSE state. Safe to call more than once.
    pub fn clearCrypto(self: *Peer, allocator: std.mem.Allocator) void {
        if (self.crypto) |ptr| {
            allocator.destroy(ptr);
            self.crypto = null;
        }
    }
};

// ── Torrent context (per-torrent state within shared event loop) ──

pub const SpeedStats = struct {
    dl_speed: u64 = 0,
    ul_speed: u64 = 0,
    dl_total: u64 = 0,
    ul_total: u64 = 0,
    wasted_total: u64 = 0,
};

/// Connected peers of a torrent, split the way qBittorrent reports them.
pub const SeedCounts = struct {
    seeds: u16 = 0,
    leechers: u16 = 0,
};

pub const TorrentContext = struct {
    /// Set by `EventLoop.addTorrentContext`.
    id: TorrentId = 0,
    /// Unique per `EventLoop.addTorrentContext` call. A slot can be reused
    /// with the same numeric id; this still tells the sessions apart.
    context_epoch: u64 = 0,
    session: ?*const session_mod.Session = null,
    piece_tracker: ?*PieceTracker = null,
    shared_fds: []const posix.fd_t,
    /// Storage topology per file, borrowed from the owning session. Null where
    /// unknown; zero is a valid device.
    shared_file_devices: []const ?disk_failure.StorageDevice = &.{},
    /// Empty if every file has its space.
    file_space: []@import("file_space.zig").FileSpace = &.{},
    info_hash: [20]u8,
    peer_id: [20]u8,
    tracker_key: ?[8]u8 = null,
    complete_pieces: ?*const Bitfield = null,
    /// Belongs to the torrent session.
    unchecked: ?*UncheckedPieces = null,
    active: bool = true,
    is_private: bool = false,

    // BEP 52: v2 info-hash (SHA-256, truncated to 20 bytes for handshake matching).
    // null for pure v1 torrents. For hybrid torrents, inbound peers may connect
    // using either the v1 or v2 info-hash.
    info_hash_v2: ?[20]u8 = null,

    // Speed tracking (updated every ~2 seconds in tick)
    last_speed_check: i64 = 0,
    last_dl_bytes: u64 = 0,
    last_ul_bytes: u64 = 0,
    current_dl_speed: u64 = 0,
    current_ul_speed: u64 = 0,
    downloaded_bytes: u64 = 0,
    uploaded_bytes: u64 = 0,
    wasted_bytes: u64 = 0,

    // Per-torrent rate limiters (0 = unlimited)
    rate_limiter: RateLimiter = RateLimiter.initComptime(0, 0),

    // BEP 11 PEX state (per-torrent, tracks currently connected peers)
    pex_state: ?*pex_mod.TorrentPexState = null,

    // BEP 16: super-seeding state (null if super-seeding is disabled)
    super_seed: ?*SuperSeedState = null,

    // BEP 21: we are a partial seed (upload_only). All wanted pieces are complete
    // but not all pieces in the torrent. We upload what we have but don't download.
    upload_only: bool = false,

    // BEP 52: per-file Merkle tree cache for hash serving
    merkle_cache: ?*MerkleCache = null,

    /// For a v2 torrent that came without the hashes of its pieces.
    missing_hashes: ?*MissingHashes = null,

    // BEP 19: web seed manager (GetRight-style HTTP seeding)
    web_seed_manager: ?*WebSeedManager = null,

    // Slots of peers currently attached to this torrent.
    peer_slots: std.ArrayList(u16) = std.ArrayList(u16).empty,
    torrent_peer_list_index: ?u32 = null,
    /// Pieces that not all peers know about yet, see `have.zig`.
    new_pieces: std.ArrayList(u32) = .empty,

    // In-memory peer candidates discovered by tracker, DHT, PEX, or API.
    // This is not persisted to disk; it only prevents discovery results
    // from being dropped while connection capacity is temporarily full.
    peer_candidates: peer_candidates.PeerCandidateList = .{},

    // ── Durability tracking ───────────────────────────────────
    // Number of piece writes that have completed but not yet been
    // fsync'd. Bumped by `disk_io.finishWriteSpan` when a
    // piece's spans land on disk; cleared by
    // `EventLoop.submitTorrentSync` once every fsync CQE returns.
    // Periodic sync timer skips torrents whose count is zero.
    //
    // Mutated only on the event-loop thread (write completions and
    // sync submission) so a plain u32 is sufficient — no atomics.
    dirty_writes_since_sync: u32 = 0,
    /// Piece completions whose writes have reached write CQEs but have
    /// not yet been covered by a successful per-torrent fsync sweep.
    pending_resume_durability: std.ArrayList(u32) = std.ArrayList(u32).empty,
    /// Bumped whenever `pending_resume_durability` changes, so the session
    /// can skip saving an unchanged doubt bitfield.
    pending_resume_gen: u64 = 0,
    /// Piece completions covered by a successful fsync sweep and ready
    /// for the session's background resume writer to queue to SQLite.
    durable_resume_pieces: std.ArrayList(u32) = std.ArrayList(u32).empty,
    /// Set while a `submitTorrentSync` is in flight against this
    /// torrent so the periodic timer / completion hook don't pile
    /// duplicate fsync sweeps on top of one another.
    sync_in_flight: bool = false,

    /// Set when this torrent's storage is failing; see `disk_io.zig`.
    disk: disk_failure.Health = .{},

    /// Bumped whenever cached seed pieces for this torrent may be stale (live
    /// recheck, disk failure, piece replacement, removal). In-flight piece
    /// reads carry the generation they started with and never populate the
    /// cache after it moved.
    seed_cache_generation: u32 = 0,
};

fn testEncryptedCrypto(enc_key: [20]u8, dec_key: [20]u8) mse.PeerCrypto {
    const Rc4 = @import("../crypto/rc4.zig").Rc4;
    return .{
        .encrypt = Rc4.initDiscardBep6(&enc_key),
        .decrypt = Rc4.initDiscardBep6(&dec_key),
        .crypto_method = mse.crypto_rc4,
    };
}

test "Peer installCrypto allocates nothing for plaintext and no-ops buffers" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const allocator = counter.allocator();
    var peer: Peer = .{};

    try peer.installCrypto(allocator, mse.PeerCrypto.plaintext);
    try std.testing.expect(peer.crypto == null);
    try std.testing.expect(!peer.isEncrypted());
    try std.testing.expectEqual(@as(usize, 0), counter.allocations);

    const original = "plaintext bytes";
    var buf: [original.len]u8 = undefined;
    @memcpy(&buf, original);
    peer.encryptBuf(&buf);
    peer.decryptBuf(&buf);
    try std.testing.expectEqualSlices(u8, original, &buf);
}

test "Peer installCrypto allocates once, reuses, and clears" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const allocator = counter.allocator();
    var peer: Peer = .{};

    try peer.installCrypto(allocator, testEncryptedCrypto(@splat(0x11), @splat(0x22)));
    try std.testing.expect(peer.crypto != null);
    try std.testing.expect(peer.isEncrypted());
    try std.testing.expectEqual(@as(usize, 1), counter.allocations);
    const first = peer.crypto.?;

    try peer.installCrypto(allocator, testEncryptedCrypto(@splat(0x33), @splat(0x44)));
    try std.testing.expectEqual(first, peer.crypto.?);
    try std.testing.expectEqual(@as(usize, 1), counter.allocations);

    try peer.installCrypto(allocator, mse.PeerCrypto.plaintext);
    try std.testing.expect(peer.crypto == null);
    try std.testing.expect(!peer.isEncrypted());
    try std.testing.expectEqual(@as(usize, 1), counter.deallocations);
    peer.clearCrypto(allocator);
    try std.testing.expectEqual(@as(usize, 1), counter.deallocations);

    try peer.installCrypto(allocator, testEncryptedCrypto(@splat(0x55), @splat(0x66)));
    try std.testing.expectEqual(@as(usize, 2), counter.allocations);
    peer.clearCrypto(allocator);
    try std.testing.expectEqual(@as(usize, 2), counter.deallocations);
}

test "Peer installCrypto fails without state on OOM" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const allocator = counter.allocator();
    var peer: Peer = .{};

    counter.fail_index = counter.alloc_index;
    try std.testing.expectError(error.OutOfMemory, peer.installCrypto(allocator, testEncryptedCrypto(@splat(0x11), @splat(0x22))));
    try std.testing.expect(peer.crypto == null);
    try std.testing.expect(!peer.isEncrypted());

    counter.fail_index = std.math.maxInt(usize);
    try peer.installCrypto(allocator, testEncryptedCrypto(@splat(0x11), @splat(0x22)));
    const before = peer.crypto.?;
    counter.fail_index = counter.alloc_index;
    try peer.installCrypto(allocator, testEncryptedCrypto(@splat(0x33), @splat(0x44)));
    try std.testing.expectEqual(before, peer.crypto.?);
    try std.testing.expectEqual(@as(usize, 1), counter.allocations);
    peer.clearCrypto(allocator);
}

test "Peer crypto keeps independent tx and rx RC4 state across fragments" {
    const allocator = std.testing.allocator;
    var alice: Peer = .{};
    var bob: Peer = .{};
    const key_a = @as([20]u8, @splat(0xA1));
    const key_b = @as([20]u8, @splat(0xB2));
    try alice.installCrypto(allocator, testEncryptedCrypto(key_a, key_b));
    defer alice.clearCrypto(allocator);
    try bob.installCrypto(allocator, testEncryptedCrypto(key_b, key_a));
    defer bob.clearCrypto(allocator);
    try std.testing.expect(alice.crypto != null and bob.crypto != null);
    try std.testing.expect(alice.crypto.? != bob.crypto.?);

    const outbound = "fragmented encrypted message from alice to bob, split across writes";
    const inbound = "and a different reply from bob to alice";
    var out_wire: [outbound.len]u8 = undefined;
    @memcpy(&out_wire, outbound);
    var in_wire: [inbound.len]u8 = undefined;
    @memcpy(&in_wire, inbound);

    const chunks = [_]usize{ 1, 2, 3, 5, 8, 13, 21 };
    var offset: usize = 0;
    for (chunks) |chunk| {
        if (offset == out_wire.len) break;
        const n = @min(chunk, out_wire.len - offset);
        alice.encryptBuf(out_wire[offset..][0..n]);
        offset += n;
    }
    if (offset < out_wire.len) alice.encryptBuf(out_wire[offset..]);
    offset = 0;
    for (chunks) |chunk| {
        if (offset == in_wire.len) break;
        const n = @min(chunk, in_wire.len - offset);
        bob.encryptBuf(in_wire[offset..][0..n]);
        offset += n;
    }
    if (offset < in_wire.len) bob.encryptBuf(in_wire[offset..]);

    try std.testing.expect(!std.mem.eql(u8, outbound, &out_wire));
    try std.testing.expect(!std.mem.eql(u8, inbound, &in_wire));

    offset = 0;
    for (chunks) |chunk| {
        if (offset == out_wire.len) break;
        const n = @min(chunk, out_wire.len - offset);
        bob.decryptBuf(out_wire[offset..][0..n]);
        offset += n;
    }
    if (offset < out_wire.len) bob.decryptBuf(out_wire[offset..]);
    offset = 0;
    for (chunks) |chunk| {
        if (offset == in_wire.len) break;
        const n = @min(chunk, in_wire.len - offset);
        alice.decryptBuf(in_wire[offset..][0..n]);
        offset += n;
    }
    if (offset < in_wire.len) alice.decryptBuf(in_wire[offset..]);

    try std.testing.expectEqualSlices(u8, outbound, &out_wire);
    try std.testing.expectEqualSlices(u8, inbound, &in_wire);
}

test "Peer stores MSE state behind an optional pointer" {
    // 2216 bytes with inline PeerCrypto; 1696 with a lazy pointer.
    try std.testing.expect(@sizeOf(Peer) <= 1704);
    try std.testing.expect(@sizeOf(mse.PeerCrypto) >= 512);
}
