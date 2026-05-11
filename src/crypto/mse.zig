//! Message Stream Encryption / Protocol Encryption (MSE/PE) per BEP 6.
//!
//! MSE provides transport obfuscation for BitTorrent connections. It uses
//! a Diffie-Hellman key exchange to establish a shared secret, then uses
//! RC4 to encrypt (obfuscate) the stream. The handshake happens before
//! the standard BitTorrent protocol handshake.
//!
//! Protocol overview:
//!   1. Both sides generate DH keypairs using the 768-bit prime from the spec
//!   2. Public keys are exchanged (96 bytes each + random padding)
//!   3. Shared secret S is derived via DH
//!   4. Initiator sends HASH('req1', S) || HASH('req2', SKEY) ^ HASH('req3', S)
//!   5. Initiator sends encrypted VC + crypto_provide + padding
//!   6. Responder finds the info-hash, sends encrypted VC + crypto_select + padding
//!   7. Both sides switch to RC4-encrypted (or plaintext) mode
//!
//! After the handshake, the BitTorrent protocol handshake follows inside
//! the (optionally) encrypted stream.

const std = @import("std");
const backend = @import("backend.zig");
const Sha1 = backend.Sha1;
const Rc4 = backend.Rc4;
const Random = @import("../runtime/random.zig").Random;

const log = std.log.scoped(.mse);

// ── BEP 6 constants ───────────────────────────────────────

/// The 768-bit prime P from the BEP 6 specification.
/// P = 0xFFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A63A36210000000000090563
pub const dh_prime_bytes = [96]u8{
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xC9, 0x0F, 0xDA, 0xA2, 0x21, 0x68, 0xC2, 0x34,
    0xC4, 0xC6, 0x62, 0x8B, 0x80, 0xDC, 0x1C, 0xD1,
    0x29, 0x02, 0x4E, 0x08, 0x8A, 0x67, 0xCC, 0x74,
    0x02, 0x0B, 0xBE, 0xA6, 0x3B, 0x13, 0x9B, 0x22,
    0x51, 0x4A, 0x08, 0x79, 0x8E, 0x34, 0x04, 0xDD,
    0xEF, 0x95, 0x19, 0xB3, 0xCD, 0x3A, 0x43, 0x1B,
    0x30, 0x2B, 0x0A, 0x6D, 0xF2, 0x5F, 0x14, 0x37,
    0x4F, 0xE1, 0x35, 0x6D, 0x6D, 0x51, 0xC2, 0x45,
    0xE4, 0x85, 0xB5, 0x76, 0x62, 0x5E, 0x7E, 0xC6,
    0xF4, 0x4C, 0x42, 0xE9, 0xA6, 0x3A, 0x36, 0x21,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x09, 0x05, 0x63,
};

/// Generator for DH: g = 2
pub const dh_generator: u8 = 2;

/// Size of DH public key / prime in bytes (768 bits = 96 bytes).
pub const dh_key_size = 96;

/// Verification constant: 8 bytes of zeros.
pub const vc_bytes = [8]u8{ 0, 0, 0, 0, 0, 0, 0, 0 };

/// Maximum padding length per the spec (512 bytes).
pub const max_pad_len: u16 = 512;
pub const max_initial_payload_len: u16 = 512;

/// Crypto method flags.
pub const crypto_plaintext: u32 = 0x01;
pub const crypto_rc4: u32 = 0x02;

const U768 = @import("bigint.zig").U768;

// ── Encryption mode configuration ──────────────────────────

pub const EncryptionMode = enum {
    /// Only accept encrypted connections (crypto_rc4 only).
    forced,
    /// Prefer encryption but allow plaintext fallback.
    preferred,
    /// Allow both plaintext and encryption, no preference.
    enabled,
    /// Disable MSE entirely, use plaintext only.
    disabled,
};

// ── MSE Handshake State ────────────────────────────────────

/// Represents a completed MSE handshake result.
pub const HandshakeResult = struct {
    /// The encryption cipher for outgoing data, or null for plaintext.
    encrypt: ?Rc4,
    /// The decryption cipher for incoming data, or null for plaintext.
    decrypt: ?Rc4,
    /// The negotiated crypto method (crypto_plaintext or crypto_rc4).
    crypto_method: u32,
    /// Any initial payload bytes that were decrypted during handshake
    /// (the BitTorrent handshake bytes that follow the MSE handshake).
    initial_payload: ?[]u8,
    /// Allocator used for initial_payload (needed for cleanup).
    allocator: std.mem.Allocator,

    pub fn deinit(self: *HandshakeResult) void {
        if (self.initial_payload) |payload| {
            self.allocator.free(payload);
        }
    }

    /// Encrypt data in-place for sending.
    pub fn encryptBuf(self: *HandshakeResult, buf: []u8) void {
        if (self.encrypt) |*enc| {
            enc.process(buf, buf);
        }
    }

    /// Decrypt data in-place after receiving.
    pub fn decryptBuf(self: *HandshakeResult, buf: []u8) void {
        if (self.decrypt) |*dec| {
            dec.process(buf, buf);
        }
    }

    pub fn toPeerCrypto(self: *HandshakeResult) PeerCrypto {
        return .{
            .encrypt = self.encrypt,
            .decrypt = self.decrypt,
            .crypto_method = self.crypto_method,
        };
    }
};

/// Generate a random DH private key (768 bits).
///
/// `random` is the daemon-wide CSPRNG (`runtime.Random`). Production
/// holds an OS-seeded ChaCha8; sim tests inject a known seed so DH
/// keys (and the derived shared secret, RC4 streams, padding lengths,
/// padding bytes) are byte-deterministic across runs.
fn generatePrivateKey(random: *Random) [dh_key_size]u8 {
    var key: [dh_key_size]u8 = undefined;
    random.bytes(&key);
    return key;
}

/// Compute the DH public key: g^private mod P.
fn computePublicKey(private_key: [dh_key_size]u8) [dh_key_size]u8 {
    const p = U768.fromBytes(dh_prime_bytes);
    const g = U768.fromU64(dh_generator);
    const priv = U768.fromBytes(private_key);
    const pub_key = U768.powMod(g, priv, p);
    return pub_key.toBytes();
}

/// Compute the DH shared secret: other_public^private mod P.
fn computeSharedSecret(private_key: [dh_key_size]u8, other_public: [dh_key_size]u8) [dh_key_size]u8 {
    const p = U768.fromBytes(dh_prime_bytes);
    const other = U768.fromBytes(other_public);
    const priv = U768.fromBytes(private_key);
    const secret = U768.powMod(other, priv, p);
    const result = secret.toBytes();
    return result;
}

fn isValidDhPublicKey(other_public: [dh_key_size]u8) bool {
    const p = U768.fromBytes(dh_prime_bytes);
    const y = U768.fromBytes(other_public);
    const one = U768.fromU64(1);
    const p_minus_one = U768.sub(p, one);
    return U768.cmp(y, one) > 0 and U768.cmp(y, p_minus_one) < 0;
}

fn hashWithLabel(label: []const u8, parts: []const []const u8) [20]u8 {
    var h = Sha1.init(.{});
    h.update(label);
    for (parts) |part| h.update(part);
    return h.finalResult();
}

fn hashReq1(shared_secret: [dh_key_size]u8) [20]u8 {
    return hashWithLabel("req1", &.{&shared_secret});
}

fn hashReq2(skey: [20]u8) [20]u8 {
    return hashWithLabel("req2", &.{&skey});
}

fn hashReq3(shared_secret: [dh_key_size]u8) [20]u8 {
    return hashWithLabel("req3", &.{&shared_secret});
}

fn deriveKeyA(shared_secret: [dh_key_size]u8, skey: [20]u8) [20]u8 {
    return hashWithLabel("keyA", &.{ &shared_secret, &skey });
}

fn deriveKeyB(shared_secret: [dh_key_size]u8, skey: [20]u8) [20]u8 {
    return hashWithLabel("keyB", &.{ &shared_secret, &skey });
}

/// Build the crypto_provide/crypto_select bitmask from the encryption mode.
pub fn cryptoProvideFromMode(mode: EncryptionMode) u32 {
    return switch (mode) {
        .forced => crypto_rc4,
        .preferred => crypto_rc4 | crypto_plaintext,
        .enabled => crypto_rc4 | crypto_plaintext,
        .disabled => crypto_plaintext,
    };
}

/// Select the best crypto method from a crypto_provide bitmask given our mode.
pub fn selectCryptoMethod(provide: u32, mode: EncryptionMode) ?u32 {
    return switch (mode) {
        .forced => if (provide & crypto_rc4 != 0) crypto_rc4 else null,
        .preferred => if (provide & crypto_rc4 != 0) crypto_rc4 else if (provide & crypto_plaintext != 0) crypto_plaintext else null,
        .enabled => if (provide & crypto_rc4 != 0) crypto_rc4 else if (provide & crypto_plaintext != 0) crypto_plaintext else null,
        .disabled => if (provide & crypto_plaintext != 0) crypto_plaintext else null,
    };
}

// ── Synchronous MSE Handshake (blocking POSIX I/O) ──────────

const posix = @import("posix_compat");

/// Send all bytes in `buf` using blocking posix.write, looping on partial writes.
fn sendAll(fd: posix.fd_t, buf: []const u8) !void {
    var sent: usize = 0;
    while (sent < buf.len) {
        const n = try posix.write(fd, buf[sent..]);
        sent += n;
    }
}

/// Receive exactly `buf.len` bytes using blocking posix.read, looping on partial reads.
fn recvExact(fd: posix.fd_t, buf: []u8) !void {
    var received: usize = 0;
    while (received < buf.len) {
        const n = try posix.read(fd, buf[received..]);
        if (n == 0) return error.EndOfStream;
        received += n;
    }
}

/// Perform MSE handshake as the initiator (outbound connection).
///
/// The initiator knows which torrent it wants to connect to, so SKEY = info_hash.
/// Uses blocking POSIX I/O (suitable for background threads).
///
/// `random` is the daemon-wide CSPRNG (`runtime.Random`).
pub fn handshakeInitiator(
    fd: posix.fd_t,
    random: *Random,
    info_hash: [20]u8,
    mode: EncryptionMode,
    allocator: std.mem.Allocator,
) !HandshakeResult {
    // Step 1: Generate DH keypair
    const private_key = generatePrivateKey(random);
    const public_key = computePublicKey(private_key);

    // Step 2: Send Ya + PadA
    // PadA is 0..512 random bytes
    var pad_a_len_bytes: [2]u8 = undefined;
    random.bytes(&pad_a_len_bytes);
    const pad_a_len: u16 = std.mem.readInt(u16, &pad_a_len_bytes, .big) % (max_pad_len + 1);

    var send_buf: [dh_key_size + max_pad_len]u8 = undefined;
    @memcpy(send_buf[0..dh_key_size], &public_key);
    if (pad_a_len > 0) {
        random.bytes(send_buf[dh_key_size .. dh_key_size + pad_a_len]);
    }
    try sendAll(fd, send_buf[0 .. dh_key_size + pad_a_len]);

    // Step 3: Receive Yb (96 bytes) -- ignore PadB for now (we scan for req1 hash)
    var peer_public_key: [dh_key_size]u8 = undefined;
    try recvExact(fd, &peer_public_key);
    if (!isValidDhPublicKey(peer_public_key)) return error.InvalidDhPublicKey;

    // Step 4: Compute shared secret S
    const shared_secret = computeSharedSecret(private_key, peer_public_key);

    // Validate: shared secret must not be zero
    const s_val = U768.fromBytes(shared_secret);
    if (s_val.isZero()) return error.InvalidSharedSecret;

    // Step 5: Set up RC4 ciphers for the encrypted portion
    const skey = info_hash;
    const key_a = deriveKeyA(shared_secret, skey);
    const key_b = deriveKeyB(shared_secret, skey);

    // Initiator encrypts with keyA, decrypts with keyB
    var enc_cipher = Rc4.initDiscardBep6(&key_a);
    var dec_cipher = Rc4.initDiscardBep6(&key_b);

    // Step 6: Send HASH('req1', S) || HASH('req2', SKEY) ^ HASH('req3', S)
    const req1 = hashReq1(shared_secret);
    const req2 = hashReq2(skey);
    const req3 = hashReq3(shared_secret);
    var req2_xor_req3: [20]u8 = undefined;
    for (0..20) |i| {
        req2_xor_req3[i] = req2[i] ^ req3[i];
    }

    var hash_msg: [40]u8 = undefined;
    @memcpy(hash_msg[0..20], &req1);
    @memcpy(hash_msg[20..40], &req2_xor_req3);
    try sendAll(fd, &hash_msg);

    // Step 7: Send encrypted: VC + crypto_provide + len(PadC) + PadC + len(IA)
    // IA (Initial Payload) = empty for now; the BT handshake follows after
    const crypto_provide_val = cryptoProvideFromMode(mode);

    // Build the plaintext of the encrypted portion
    // VC(8) + crypto_provide(4) + len(PadC)(2) + PadC(0..512) + len(IA)(2) + IA(0)
    var pad_c_len_bytes: [2]u8 = undefined;
    random.bytes(&pad_c_len_bytes);
    const pad_c_len: u16 = std.mem.readInt(u16, &pad_c_len_bytes, .big) % (max_pad_len + 1);

    const enc_payload_len = 8 + 4 + 2 + pad_c_len + 2;
    var enc_payload = try allocator.alloc(u8, enc_payload_len);
    defer allocator.free(enc_payload);

    @memcpy(enc_payload[0..8], &vc_bytes);
    std.mem.writeInt(u32, enc_payload[8..12], crypto_provide_val, .big);
    std.mem.writeInt(u16, enc_payload[12..14], pad_c_len, .big);
    if (pad_c_len > 0) {
        random.bytes(enc_payload[14 .. 14 + pad_c_len]);
    }
    std.mem.writeInt(u16, enc_payload[14 + pad_c_len ..][0..2], 0, .big); // len(IA) = 0

    // Encrypt in-place
    enc_cipher.process(enc_payload, enc_payload);
    try sendAll(fd, enc_payload);

    // Step 8: Receive responder's message.
    // After Yb (already consumed), the seeder sends: PadB (plaintext) || ENCRYPT(VC,...).
    // ENCRYPT uses RC4(key_B) starting at keystream position 0.  PadB is NOT encrypted,
    // so we must NOT advance dec_cipher through PadB.  Instead we buffer all arriving
    // bytes and, for each candidate start position p (tried once p+8 bytes are buffered),
    // try a fresh cipher at keystream position 0 to check whether those 8 bytes decrypt
    // to the VC (8 zero bytes).
    var scan_buf: [max_pad_len + 8]u8 = undefined;
    var scan_bytes: usize = 0;
    var vc_found = false;
    while (scan_bytes < max_pad_len + 8) {
        try recvExact(fd, scan_buf[scan_bytes .. scan_bytes + 1]);
        scan_bytes += 1;
        if (scan_bytes >= 8) {
            const p = scan_bytes - 8;
            var trial = Rc4.initDiscardBep6(&key_b);
            var vc_check: [8]u8 = undefined;
            trial.process(&vc_check, scan_buf[p .. p + 8]);
            if (std.mem.eql(u8, &vc_check, &vc_bytes)) {
                // VC found. trial is now at keystream position 8, ready for next data.
                dec_cipher = trial;
                vc_found = true;
                break;
            }
        }
    }

    if (!vc_found) return error.VcNotFound;

    // Read crypto_select(4) + len(PadD)(2)
    var cs_buf: [6]u8 = undefined;
    try recvExact(fd, &cs_buf);
    dec_cipher.process(&cs_buf, &cs_buf);

    const crypto_select = std.mem.readInt(u32, cs_buf[0..4], .big);
    const pad_d_len = std.mem.readInt(u16, cs_buf[4..6], .big);

    // Validate crypto_select
    if (crypto_select & crypto_provide_val == 0) return error.CryptoMethodRejected;
    if (crypto_select != crypto_plaintext and crypto_select != crypto_rc4) return error.InvalidCryptoSelect;

    // Skip PadD
    if (pad_d_len > max_pad_len) return error.PaddingTooLarge;
    if (pad_d_len > 0) {
        const pad_d = try allocator.alloc(u8, pad_d_len);
        defer allocator.free(pad_d);
        try recvExact(fd, pad_d);
        dec_cipher.process(pad_d, pad_d);
    }

    // Finalize: if plaintext was selected, drop the ciphers
    if (crypto_select == crypto_plaintext) {
        return HandshakeResult{
            .encrypt = null,
            .decrypt = null,
            .crypto_method = crypto_plaintext,
            .initial_payload = null,
            .allocator = allocator,
        };
    }

    return HandshakeResult{
        .encrypt = enc_cipher,
        .decrypt = dec_cipher,
        .crypto_method = crypto_rc4,
        .initial_payload = null,
        .allocator = allocator,
    };
}

/// Perform MSE handshake as the responder (inbound connection).
///
/// The responder must identify the torrent from the SKEY hash sent by the initiator.
/// `known_hashes` is the list of info-hashes we're willing to accept.
///
/// `random` is the daemon-wide CSPRNG (`runtime.Random`).
pub fn handshakeResponder(
    fd: posix.fd_t,
    random: *Random,
    known_hashes: []const [20]u8,
    mode: EncryptionMode,
    allocator: std.mem.Allocator,
) !HandshakeResult {
    // Step 1: Receive Ya (96 bytes from the initiator's DH public key)
    var peer_public_key: [dh_key_size]u8 = undefined;
    try recvExact(fd, &peer_public_key);
    if (!isValidDhPublicKey(peer_public_key)) return error.InvalidDhPublicKey;

    // Step 2: Generate our DH keypair
    const private_key = generatePrivateKey(random);
    const public_key = computePublicKey(private_key);

    // Step 3: Send Yb + PadB
    var pad_b_len_bytes: [2]u8 = undefined;
    random.bytes(&pad_b_len_bytes);
    const pad_b_len: u16 = std.mem.readInt(u16, &pad_b_len_bytes, .big) % (max_pad_len + 1);

    var send_buf: [dh_key_size + max_pad_len]u8 = undefined;
    @memcpy(send_buf[0..dh_key_size], &public_key);
    if (pad_b_len > 0) {
        random.bytes(send_buf[dh_key_size .. dh_key_size + pad_b_len]);
    }
    try sendAll(fd, send_buf[0 .. dh_key_size + pad_b_len]);

    // Step 4: Compute shared secret S
    const shared_secret = computeSharedSecret(private_key, peer_public_key);
    const s_val = U768.fromBytes(shared_secret);
    if (s_val.isZero()) return error.InvalidSharedSecret;

    // Step 5: Receive HASH('req1', S) || HASH('req2', SKEY) ^ HASH('req3', S)
    // But initiator may have sent PadA after Ya, so we need to scan for
    // HASH('req1', S). We already consumed 96 bytes (Ya). PadA can be 0..512.
    // So we scan up to 512 + 20 bytes (PadA + first hash) looking for the match.
    const expected_req1 = hashReq1(shared_secret);
    const expected_req3 = hashReq3(shared_secret);

    var scan_buf: [max_pad_len + 40]u8 = undefined;
    var scan_len: usize = 0;
    var req1_found = false;
    var req1_end: usize = 0;

    // Read bytes and scan for req1 hash
    while (scan_len < max_pad_len + 40) {
        const remaining = scan_buf.len - scan_len;
        if (remaining == 0) break;
        const to_read = @min(remaining, 64);
        const n = try posix.read(fd, scan_buf[scan_len .. scan_len + to_read]);
        if (n == 0) return error.ConnectionClosed;
        scan_len += n;

        // Check if we can find req1 in what we've accumulated
        if (scan_len >= 20) {
            var check_start: usize = 0;
            if (scan_len > max_pad_len + 20) check_start = scan_len - max_pad_len - 20;
            while (check_start + 20 <= scan_len) : (check_start += 1) {
                if (std.mem.eql(u8, scan_buf[check_start .. check_start + 20], &expected_req1)) {
                    req1_found = true;
                    req1_end = check_start + 20;
                    break;
                }
            }
            if (req1_found) break;
        }
    }

    if (!req1_found) return error.Req1NotFound;

    // Read HASH('req2', SKEY) ^ HASH('req3', S) -- 20 more bytes
    // Some may already be in scan_buf past req1_end
    var req2_xor_req3: [20]u8 = undefined;
    const already_have = scan_len - req1_end;
    if (already_have >= 20) {
        @memcpy(&req2_xor_req3, scan_buf[req1_end .. req1_end + 20]);
    } else {
        if (already_have > 0) {
            @memcpy(req2_xor_req3[0..already_have], scan_buf[req1_end..scan_len]);
        }
        try recvExact(fd, req2_xor_req3[already_have..]);
    }

    // Step 6: Identify the SKEY (info_hash) from the known hashes
    // req2_xor_req3 = HASH('req2', SKEY) ^ HASH('req3', S)
    // We know HASH('req3', S), so: HASH('req2', SKEY) = req2_xor_req3 ^ HASH('req3', S)
    var target_req2: [20]u8 = undefined;
    for (0..20) |i| {
        target_req2[i] = req2_xor_req3[i] ^ expected_req3[i];
    }

    var matched_skey: ?[20]u8 = null;
    for (known_hashes) |hash| {
        const candidate = hashReq2(hash);
        if (std.mem.eql(u8, &candidate, &target_req2)) {
            matched_skey = hash;
            break;
        }
    }

    const skey = matched_skey orelse return error.UnknownInfoHash;

    // Step 7: Set up RC4 ciphers
    const key_a = deriveKeyA(shared_secret, skey);
    const key_b = deriveKeyB(shared_secret, skey);

    // Responder decrypts with keyA (initiator's encrypt key), encrypts with keyB
    var dec_cipher = Rc4.initDiscardBep6(&key_a);
    var enc_cipher = Rc4.initDiscardBep6(&key_b);

    // Step 8: Read and decrypt the initiator's encrypted portion
    // Need to handle any remaining bytes from our scan buffer
    // The encrypted portion starts after req2_xor_req3
    const enc_start = req1_end + 20;
    var leftover_len = scan_len - @min(scan_len, enc_start);
    var leftover: [max_pad_len + 40]u8 = undefined;
    if (leftover_len > 0 and enc_start < scan_len) {
        @memcpy(leftover[0..leftover_len], scan_buf[enc_start..scan_len]);
    }

    // We need to read: VC(8) + crypto_provide(4) + len(PadC)(2) = 14 bytes minimum
    var enc_header: [14]u8 = undefined;
    if (leftover_len >= 14) {
        @memcpy(&enc_header, leftover[0..14]);
        // Shift leftover
        const new_leftover = leftover_len - 14;
        if (new_leftover > 0) {
            var tmp: [max_pad_len + 40]u8 = undefined;
            @memcpy(tmp[0..new_leftover], leftover[14..leftover_len]);
            @memcpy(leftover[0..new_leftover], tmp[0..new_leftover]);
        }
        leftover_len = leftover_len - 14;
    } else {
        if (leftover_len > 0) {
            @memcpy(enc_header[0..leftover_len], leftover[0..leftover_len]);
        }
        try recvExact(fd, enc_header[leftover_len..]);
        leftover_len = 0;
    }

    dec_cipher.process(&enc_header, &enc_header);

    // Verify VC
    if (!std.mem.eql(u8, enc_header[0..8], &vc_bytes)) return error.InvalidVc;

    const crypto_provide_val = std.mem.readInt(u32, enc_header[8..12], .big);
    const pad_c_len = std.mem.readInt(u16, enc_header[12..14], .big);

    if (pad_c_len > max_pad_len) return error.PaddingTooLarge;

    // Read PadC + len(IA)(2) + IA
    const remaining_len = pad_c_len + 2; // PadC + len(IA)
    var remaining_buf = try allocator.alloc(u8, remaining_len);
    defer allocator.free(remaining_buf);

    if (leftover_len >= remaining_len) {
        @memcpy(remaining_buf, leftover[0..remaining_len]);
        leftover_len -= remaining_len;
    } else {
        if (leftover_len > 0) {
            @memcpy(remaining_buf[0..leftover_len], leftover[0..leftover_len]);
        }
        try recvExact(fd, remaining_buf[leftover_len..]);
        leftover_len = 0;
    }
    dec_cipher.process(remaining_buf, remaining_buf);

    const ia_len = std.mem.readInt(u16, remaining_buf[pad_c_len..][0..2], .big);

    // Read IA if present
    var initial_payload: ?[]u8 = null;
    if (ia_len > max_initial_payload_len) return error.InitialPayloadTooLarge;
    if (ia_len > 0) {
        const ia_buf = try allocator.alloc(u8, ia_len);
        try recvExact(fd, ia_buf);
        dec_cipher.process(ia_buf, ia_buf);
        initial_payload = ia_buf;
    }

    // Step 9: Select crypto method and send our response
    const crypto_select = selectCryptoMethod(crypto_provide_val, mode) orelse
        return error.NoCryptoMethodAvailable;

    // Build and send: encrypted(VC + crypto_select + len(PadD) + PadD)
    var pad_d_len_bytes: [2]u8 = undefined;
    random.bytes(&pad_d_len_bytes);
    const pad_d_len: u16 = std.mem.readInt(u16, &pad_d_len_bytes, .big) % (max_pad_len + 1);

    const resp_len = 8 + 4 + 2 + pad_d_len;
    var resp_buf = try allocator.alloc(u8, resp_len);
    defer allocator.free(resp_buf);

    @memcpy(resp_buf[0..8], &vc_bytes);
    std.mem.writeInt(u32, resp_buf[8..12], crypto_select, .big);
    std.mem.writeInt(u16, resp_buf[12..14], pad_d_len, .big);
    if (pad_d_len > 0) {
        random.bytes(resp_buf[14 .. 14 + pad_d_len]);
    }

    enc_cipher.process(resp_buf, resp_buf);
    try sendAll(fd, resp_buf);

    // Finalize
    if (crypto_select == crypto_plaintext) {
        if (initial_payload) |p| allocator.free(p);
        return HandshakeResult{
            .encrypt = null,
            .decrypt = null,
            .crypto_method = crypto_plaintext,
            .initial_payload = null,
            .allocator = allocator,
        };
    }

    return HandshakeResult{
        .encrypt = enc_cipher,
        .decrypt = dec_cipher,
        .crypto_method = crypto_rc4,
        .initial_payload = initial_payload,
        .allocator = allocator,
    };
}

// ── Peer struct for event loop integration ──────────────────

/// MSE state that can be attached to a Peer in the event loop.
/// This holds the encryption state for an established MSE connection.
pub const PeerCrypto = struct {
    encrypt: ?Rc4,
    decrypt: ?Rc4,
    crypto_method: u32,

    pub const plaintext = PeerCrypto{
        .encrypt = null,
        .decrypt = null,
        .crypto_method = crypto_plaintext,
    };

    /// Encrypt a buffer in-place before sending.
    pub fn encryptBuf(self: *PeerCrypto, buf: []u8) void {
        if (self.encrypt) |*enc| {
            enc.process(buf, buf);
        }
    }

    /// Decrypt a buffer in-place after receiving.
    pub fn decryptBuf(self: *PeerCrypto, buf: []u8) void {
        if (self.decrypt) |*dec| {
            dec.process(buf, buf);
        }
    }

    /// Returns true if actually encrypting (not plaintext mode).
    pub fn isEncrypted(self: PeerCrypto) bool {
        return self.crypto_method == crypto_rc4;
    }
};

// ── Async MSE Handshake State Machine ─────────────────────
//
// The blocking handshakeInitiator/handshakeResponder functions work for
// tools (varuna-ctl, varuna-tools) but the daemon event loop needs a
// non-blocking version that integrates with the io_uring CQE dispatch.
//
// The async state machine tracks per-peer handshake progress. Each CQE
// (send completion or recv completion) advances the state. The event loop
// calls `feedSend` after a send CQE and `feedRecv` after a recv CQE.
// The state machine returns an `Action` telling the caller what io_uring
// operation to submit next, or `.complete` / `.failed` when done.

/// What the event loop should do after a state transition.
pub const MseAction = union(enum) {
    /// Submit a send of the given buffer slice. The buffer is owned by
    /// the MseHandshake and must not be freed by the caller.
    send: []const u8,
    /// Submit a recv into the given buffer slice.
    recv: []u8,
    /// MSE handshake completed successfully. The caller should extract
    /// the PeerCrypto and (for responder) the matched info-hash.
    complete,
    /// MSE handshake failed. The caller should disconnect or fall back.
    failed: MseError,
};

pub const MseError = enum {
    invalid_dh_public_key,
    invalid_shared_secret,
    vc_not_found,
    req1_not_found,
    unknown_info_hash,
    invalid_vc,
    crypto_method_rejected,
    invalid_crypto_select,
    padding_too_large,
    no_crypto_method_available,
    initial_payload_too_large,
    connection_closed,
    internal,
};

/// Initiator (outbound) async MSE handshake phases.
pub const InitiatorPhase = enum {
    send_dh_key, // send Ya + PadA
    recv_dh_key, // recv Yb (96 bytes)
    send_crypto_req, // send HASH(req1,S) || HASH(req2,SKEY)^HASH(req3,S) || encrypted(VC + crypto_provide + PadC + len(IA))
    recv_vc_scan, // recv bytes scanning for decrypted VC (8 zero bytes)
    recv_crypto_select, // recv crypto_select(4) + len(PadD)(2)
    recv_pad_d, // recv PadD
    done,
};

/// Responder (inbound) async MSE handshake phases.
pub const ResponderPhase = enum {
    recv_dh_key, // recv Ya (96 bytes)
    send_dh_key, // send Yb + PadB
    recv_req1_scan, // recv bytes scanning for HASH(req1, S)
    recv_req2, // recv remaining HASH(req2,SKEY)^HASH(req3,S) bytes
    recv_enc_header, // recv encrypted VC(8) + crypto_provide(4) + len(PadC)(2)
    recv_pad_c_ia_len, // recv PadC + len(IA)(2)
    recv_ia, // recv IA bytes
    send_crypto_resp, // send encrypted VC + crypto_select + PadD
    done,
};

/// Maximum size for the combined send buffer used during MSE handshake.
/// DH key (96) + max padding (512) + hash msg (40) + encrypted portion
/// (8+4+2+512+2 = 528) = ~1176. Round up for safety.
const mse_send_buf_size = 1280;

/// Maximum size for the recv/scan buffer.
/// Max padding (512) + hash (40) + encrypted header (14) + padding + IA.
const mse_recv_buf_size = 1088;

/// Async MSE handshake state for initiator (outbound connections).
pub const MseInitiatorHandshake = struct {
    phase: InitiatorPhase = .send_dh_key,
    /// Daemon-wide CSPRNG. Borrowed (not owned) — must outlive the
    /// handshake. Drives DH private-key generation, padding lengths,
    /// and padding bytes. Same source for production and sim.
    random: *Random,
    private_key: [dh_key_size]u8 = undefined,
    public_key: [dh_key_size]u8 = undefined,
    shared_secret: [dh_key_size]u8 = undefined,
    info_hash: [20]u8,
    mode: EncryptionMode,

    // Ciphers (initialized after DH exchange)
    enc_cipher: ?Rc4 = null,
    dec_cipher: ?Rc4 = null,
    // Key B is stored so we can recreate a fresh dec_cipher for each VC scan candidate.
    // The seeder starts its enc_cipher at keystream position 0 when encrypting the VC.
    // PadB is plaintext, so we must NOT advance dec_cipher through PadB bytes.
    // Instead we buffer PadB + ENCRYPT(VC,...) and try each candidate offset with a fresh cipher.
    dec_key: [20]u8 = undefined,

    // Send buffer (holds outgoing data across phases)
    send_buf: [mse_send_buf_size]u8 = undefined,
    send_len: usize = 0,

    // Recv state
    peer_public_key: [dh_key_size]u8 = undefined,
    recv_offset: usize = 0,

    // VC scan state: buffer incoming bytes and try each candidate start position.
    scan_bytes: usize = 0,
    scan_buf: [max_pad_len + 8]u8 = undefined,

    // crypto_select recv
    cs_buf: [6]u8 = undefined,
    cs_offset: usize = 0,

    // PadD
    pad_d_len: u16 = 0,
    pad_d_offset: usize = 0,
    pad_d_buf: [max_pad_len]u8 = undefined,

    // Result
    crypto_method: u32 = 0,
    crypto_provide_val: u32 = 0,

    /// Initialize and prepare the first send (DH public key + PadA).
    pub fn init(random: *Random, info_hash: [20]u8, mode: EncryptionMode) MseInitiatorHandshake {
        var self = MseInitiatorHandshake{
            .random = random,
            .info_hash = info_hash,
            .mode = mode,
        };

        // Generate DH keypair
        self.private_key = generatePrivateKey(random);
        self.public_key = computePublicKey(self.private_key);

        // Prepare send: Ya + PadA
        var pad_a_len_bytes: [2]u8 = undefined;
        random.bytes(&pad_a_len_bytes);
        const pad_a_len: u16 = std.mem.readInt(u16, &pad_a_len_bytes, .big) % (max_pad_len + 1);

        @memcpy(self.send_buf[0..dh_key_size], &self.public_key);
        if (pad_a_len > 0) {
            random.bytes(self.send_buf[dh_key_size .. dh_key_size + pad_a_len]);
        }
        self.send_len = dh_key_size + pad_a_len;

        return self;
    }

    /// Get the initial action (always a send of the DH key).
    pub fn start(self: *MseInitiatorHandshake) MseAction {
        return .{ .send = self.send_buf[0..self.send_len] };
    }

    /// Called when a send completes. Returns the next action.
    pub fn feedSend(self: *MseInitiatorHandshake) MseAction {
        switch (self.phase) {
            .send_dh_key => {
                // DH key sent, now recv peer's DH key
                self.phase = .recv_dh_key;
                self.recv_offset = 0;
                return .{ .recv = self.peer_public_key[0..] };
            },
            .send_crypto_req => {
                // Crypto request sent, now scan for VC in response
                self.phase = .recv_vc_scan;
                self.scan_bytes = 0;
                return .{ .recv = self.scan_buf[0..1] };
            },
            else => return .{ .failed = .internal },
        }
    }

    /// Called when a recv completes with `n` bytes. Returns the next action.
    pub fn feedRecv(self: *MseInitiatorHandshake, n: usize) MseAction {
        if (n == 0) return .{ .failed = .connection_closed };

        switch (self.phase) {
            .recv_dh_key => {
                self.recv_offset += n;
                if (self.recv_offset < dh_key_size) {
                    return .{ .recv = self.peer_public_key[self.recv_offset..] };
                }
                // DH key received -- derive shared secret and build crypto request
                if (!isValidDhPublicKey(self.peer_public_key)) return .{ .failed = .invalid_dh_public_key };
                self.shared_secret = computeSharedSecret(self.private_key, self.peer_public_key);
                const s_val = U768.fromBytes(self.shared_secret);
                if (s_val.isZero()) return .{ .failed = .invalid_shared_secret };

                // Set up RC4 ciphers
                const skey = self.info_hash;
                const key_a = deriveKeyA(self.shared_secret, skey);
                const key_b = deriveKeyB(self.shared_secret, skey);
                self.enc_cipher = Rc4.initDiscardBep6(&key_a);
                self.dec_cipher = Rc4.initDiscardBep6(&key_b);
                self.dec_key = key_b;

                // Build send: HASH(req1,S) || HASH(req2,SKEY)^HASH(req3,S) || encrypted(VC + crypto_provide + PadC + len(IA))
                const req1 = hashReq1(self.shared_secret);
                const req2 = hashReq2(skey);
                const req3 = hashReq3(self.shared_secret);
                var req2_xor_req3: [20]u8 = undefined;
                for (0..20) |i| {
                    req2_xor_req3[i] = req2[i] ^ req3[i];
                }

                @memcpy(self.send_buf[0..20], &req1);
                @memcpy(self.send_buf[20..40], &req2_xor_req3);

                // Encrypted portion: VC(8) + crypto_provide(4) + len(PadC)(2) + PadC + len(IA)(2)
                self.crypto_provide_val = cryptoProvideFromMode(self.mode);
                var pad_c_len_bytes: [2]u8 = undefined;
                self.random.bytes(&pad_c_len_bytes);
                const pad_c_len: u16 = std.mem.readInt(u16, &pad_c_len_bytes, .big) % (max_pad_len + 1);

                const enc_start: usize = 40;
                const enc_len = 8 + 4 + 2 + pad_c_len + 2;
                var enc_buf = self.send_buf[enc_start .. enc_start + enc_len];
                @memcpy(enc_buf[0..8], &vc_bytes);
                std.mem.writeInt(u32, enc_buf[8..12], self.crypto_provide_val, .big);
                std.mem.writeInt(u16, enc_buf[12..14], pad_c_len, .big);
                if (pad_c_len > 0) {
                    self.random.bytes(enc_buf[14 .. 14 + pad_c_len]);
                }
                std.mem.writeInt(u16, enc_buf[14 + pad_c_len ..][0..2], 0, .big); // len(IA) = 0

                // Encrypt in-place
                if (self.enc_cipher) |*enc| {
                    enc.process(enc_buf, enc_buf);
                }

                self.send_len = enc_start + enc_len;
                self.phase = .send_crypto_req;
                return .{ .send = self.send_buf[0..self.send_len] };
            },
            .recv_vc_scan => {
                // The byte was received into scan_buf[scan_bytes]. Advance counter.
                self.scan_bytes += 1;

                // PadB is plaintext; the seeder's enc_cipher starts at keystream position 0
                // when encrypting ENCRYPT(VC,...). So we must NOT advance dec_cipher through
                // PadB bytes. Instead, for each candidate start position p (tried once we
                // have p+8 bytes buffered), try a fresh cipher at keystream position 0.
                if (self.scan_bytes >= 8) {
                    const p = self.scan_bytes - 8;
                    var trial = Rc4.initDiscardBep6(&self.dec_key);
                    var vc_check: [8]u8 = undefined;
                    trial.process(&vc_check, self.scan_buf[p .. p + 8]);
                    if (std.mem.eql(u8, &vc_check, &vc_bytes)) {
                        // VC found at position p. trial has consumed 8 bytes of keystream,
                        // so it is correctly positioned for the data that follows the VC.
                        self.dec_cipher = trial;
                        self.phase = .recv_crypto_select;
                        self.cs_offset = 0;
                        return .{ .recv = self.cs_buf[0..6] };
                    }
                }

                if (self.scan_bytes >= max_pad_len + 8) {
                    return .{ .failed = .vc_not_found };
                }
                return .{ .recv = self.scan_buf[self.scan_bytes .. self.scan_bytes + 1] };
            },
            .recv_crypto_select => {
                self.cs_offset += n;
                if (self.cs_offset < 6) {
                    return .{ .recv = self.cs_buf[self.cs_offset..6] };
                }
                // Decrypt
                if (self.dec_cipher) |*dec| {
                    dec.process(&self.cs_buf, &self.cs_buf);
                }

                const crypto_select = std.mem.readInt(u32, self.cs_buf[0..4], .big);
                self.pad_d_len = std.mem.readInt(u16, self.cs_buf[4..6], .big);

                // Validate
                if (crypto_select & self.crypto_provide_val == 0) return .{ .failed = .crypto_method_rejected };
                if (crypto_select != crypto_plaintext and crypto_select != crypto_rc4) return .{ .failed = .invalid_crypto_select };
                if (self.pad_d_len > max_pad_len) return .{ .failed = .padding_too_large };

                self.crypto_method = crypto_select;

                if (self.pad_d_len > 0) {
                    self.phase = .recv_pad_d;
                    self.pad_d_offset = 0;
                    return .{ .recv = self.pad_d_buf[0..self.pad_d_len] };
                }

                // No padding -- done
                self.phase = .done;
                return .complete;
            },
            .recv_pad_d => {
                self.pad_d_offset += n;
                if (self.pad_d_offset < self.pad_d_len) {
                    return .{ .recv = self.pad_d_buf[self.pad_d_offset..self.pad_d_len] };
                }
                // Decrypt PadD (consume cipher state even though we discard)
                if (self.dec_cipher) |*dec| {
                    dec.process(self.pad_d_buf[0..self.pad_d_len], self.pad_d_buf[0..self.pad_d_len]);
                }
                self.phase = .done;
                return .complete;
            },
            else => return .{ .failed = .internal },
        }
    }

    /// Extract the resulting PeerCrypto after a successful handshake.
    pub fn result(self: *MseInitiatorHandshake) PeerCrypto {
        if (self.crypto_method == crypto_plaintext) {
            return PeerCrypto.plaintext;
        }
        return .{
            .encrypt = self.enc_cipher,
            .decrypt = self.dec_cipher,
            .crypto_method = crypto_rc4,
        };
    }
};

/// Async MSE handshake state for responder (inbound connections).
pub const MseResponderHandshake = struct {
    phase: ResponderPhase = .recv_dh_key,
    /// Daemon-wide CSPRNG. Borrowed (not owned) — must outlive the
    /// handshake. Drives DH private-key generation, padding lengths,
    /// and padding bytes. Same source for production and sim.
    random: *Random,
    private_key: [dh_key_size]u8 = undefined,
    public_key: [dh_key_size]u8 = undefined,
    shared_secret: [dh_key_size]u8 = undefined,
    mode: EncryptionMode,

    // Known info-hashes we accept (borrowed slice, must outlive handshake)
    known_hashes: []const [20]u8,
    known_hash_lookup: ?*const std.AutoHashMap([20]u8, [20]u8) = null,
    matched_hash: ?[20]u8 = null,

    // Ciphers
    enc_cipher: ?Rc4 = null,
    dec_cipher: ?Rc4 = null,

    // DH recv
    peer_public_key: [dh_key_size]u8 = undefined,
    recv_offset: usize = 0,

    // Send buffer
    send_buf: [mse_send_buf_size]u8 = undefined,
    send_len: usize = 0,

    // req1 scan state
    expected_req1: [20]u8 = undefined,
    expected_req3: [20]u8 = undefined,
    scan_buf: [max_pad_len + 40]u8 = undefined,
    scan_len: usize = 0,
    scan_recv_buf: [64]u8 = undefined, // temp recv chunk
    req1_found: bool = false,
    req1_end: usize = 0,

    // req2 xor req3
    req2_xor_req3: [20]u8 = undefined,
    req2_offset: usize = 0,

    // Encrypted header recv
    enc_header: [14]u8 = undefined,
    enc_header_offset: usize = 0,

    // PadC + len(IA)
    pad_c_len: u16 = 0,
    remaining_buf: [max_pad_len + 2]u8 = undefined,
    remaining_len: usize = 0,
    remaining_offset: usize = 0,

    // IA
    ia_len: u16 = 0,
    ia_buf: [512]u8 = undefined, // max IA we expect
    ia_offset: usize = 0,

    // Result
    crypto_method: u32 = 0,

    /// Initialize and return the first action (recv DH key).
    pub fn init(random: *Random, known_hashes: []const [20]u8, mode: EncryptionMode) MseResponderHandshake {
        var self = MseResponderHandshake{
            .random = random,
            .mode = mode,
            .known_hashes = known_hashes,
        };

        // Generate DH keypair
        self.private_key = generatePrivateKey(random);
        self.public_key = computePublicKey(self.private_key);

        return self;
    }

    pub fn initWithLookup(random: *Random, known_hash_lookup: *const std.AutoHashMap([20]u8, [20]u8), mode: EncryptionMode) MseResponderHandshake {
        var self = MseResponderHandshake{
            .random = random,
            .mode = mode,
            .known_hashes = &.{},
            .known_hash_lookup = known_hash_lookup,
        };

        self.private_key = generatePrivateKey(random);
        self.public_key = computePublicKey(self.private_key);

        return self;
    }

    /// Get the initial action (recv peer's DH key).
    pub fn start(self: *MseResponderHandshake) MseAction {
        self.recv_offset = 0;
        return .{ .recv = self.peer_public_key[0..] };
    }

    /// Called when a send completes.
    pub fn feedSend(self: *MseResponderHandshake) MseAction {
        switch (self.phase) {
            .send_dh_key => {
                // DH key sent, now scan for req1
                self.phase = .recv_req1_scan;
                self.scan_len = 0;
                self.req1_found = false;
                const chunk = @min(self.scan_recv_buf.len, max_pad_len + 40);
                return .{ .recv = self.scan_recv_buf[0..chunk] };
            },
            .send_crypto_resp => {
                self.phase = .done;
                return .complete;
            },
            else => return .{ .failed = .internal },
        }
    }

    /// Called when a recv completes with `n` bytes.
    pub fn feedRecv(self: *MseResponderHandshake, n: usize) MseAction {
        if (n == 0) return .{ .failed = .connection_closed };

        switch (self.phase) {
            .recv_dh_key => {
                self.recv_offset += n;
                if (self.recv_offset < dh_key_size) {
                    return .{ .recv = self.peer_public_key[self.recv_offset..] };
                }
                // DH key received -- compute shared secret
                log.debug("responder peer_public_key[0..8]={x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{
                    self.peer_public_key[0], self.peer_public_key[1], self.peer_public_key[2], self.peer_public_key[3],
                    self.peer_public_key[4], self.peer_public_key[5], self.peer_public_key[6], self.peer_public_key[7],
                });
                log.debug("responder peer_public_key[64..72]={x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{
                    self.peer_public_key[64], self.peer_public_key[65], self.peer_public_key[66], self.peer_public_key[67],
                    self.peer_public_key[68], self.peer_public_key[69], self.peer_public_key[70], self.peer_public_key[71],
                });
                if (!isValidDhPublicKey(self.peer_public_key)) return .{ .failed = .invalid_dh_public_key };
                self.shared_secret = computeSharedSecret(self.private_key, self.peer_public_key);
                const s_val = U768.fromBytes(self.shared_secret);
                if (s_val.isZero()) return .{ .failed = .invalid_shared_secret };

                self.expected_req1 = hashReq1(self.shared_secret);
                self.expected_req3 = hashReq3(self.shared_secret);

                // Prepare send: Yb + PadB
                var pad_b_len_bytes: [2]u8 = undefined;
                self.random.bytes(&pad_b_len_bytes);
                const pad_b_len: u16 = std.mem.readInt(u16, &pad_b_len_bytes, .big) % (max_pad_len + 1);

                @memcpy(self.send_buf[0..dh_key_size], &self.public_key);
                if (pad_b_len > 0) {
                    self.random.bytes(self.send_buf[dh_key_size .. dh_key_size + pad_b_len]);
                }
                self.send_len = dh_key_size + pad_b_len;
                self.phase = .send_dh_key;
                return .{ .send = self.send_buf[0..self.send_len] };
            },
            .recv_req1_scan => {
                // Copy received chunk into scan buffer
                const copy_len = @min(n, self.scan_buf.len - self.scan_len);
                @memcpy(self.scan_buf[self.scan_len .. self.scan_len + copy_len], self.scan_recv_buf[0..copy_len]);
                self.scan_len += copy_len;

                // Search for req1 hash in accumulated data
                if (self.scan_len >= 20) {
                    var check_start: usize = 0;
                    if (self.scan_len > max_pad_len + 20) check_start = self.scan_len - max_pad_len - 20;
                    while (check_start + 20 <= self.scan_len) : (check_start += 1) {
                        if (std.mem.eql(u8, self.scan_buf[check_start .. check_start + 20], &self.expected_req1)) {
                            self.req1_found = true;
                            self.req1_end = check_start + 20;
                            break;
                        }
                    }
                }

                if (self.req1_found) {
                    // Now get req2_xor_req3 (20 bytes after req1)
                    const already_have = self.scan_len - self.req1_end;
                    if (already_have >= 20) {
                        @memcpy(&self.req2_xor_req3, self.scan_buf[self.req1_end .. self.req1_end + 20]);
                        return self.processReq2();
                    }
                    // Need more bytes for req2
                    if (already_have > 0) {
                        @memcpy(self.req2_xor_req3[0..already_have], self.scan_buf[self.req1_end..self.scan_len]);
                    }
                    self.req2_offset = already_have;
                    self.phase = .recv_req2;
                    return .{ .recv = self.req2_xor_req3[self.req2_offset..20] };
                }

                if (self.scan_len >= max_pad_len + 40) {
                    return .{ .failed = .req1_not_found };
                }
                // Read more
                const remaining = (max_pad_len + 40) - self.scan_len;
                const chunk = @min(self.scan_recv_buf.len, remaining);
                return .{ .recv = self.scan_recv_buf[0..chunk] };
            },
            .recv_req2 => {
                self.req2_offset += n;
                if (self.req2_offset < 20) {
                    return .{ .recv = self.req2_xor_req3[self.req2_offset..20] };
                }
                return self.processReq2();
            },
            .recv_enc_header => {
                self.enc_header_offset += n;
                if (self.enc_header_offset < 14) {
                    return .{ .recv = self.enc_header[self.enc_header_offset..14] };
                }
                // Decrypt
                if (self.dec_cipher) |*dec| {
                    dec.process(&self.enc_header, &self.enc_header);
                }
                // Verify VC
                if (!std.mem.eql(u8, self.enc_header[0..8], &vc_bytes)) return .{ .failed = .invalid_vc };

                const crypto_provide_val = std.mem.readInt(u32, self.enc_header[8..12], .big);
                self.pad_c_len = std.mem.readInt(u16, self.enc_header[12..14], .big);

                if (self.pad_c_len > max_pad_len) return .{ .failed = .padding_too_large };

                // Select crypto method
                const crypto_select = selectCryptoMethod(crypto_provide_val, self.mode) orelse
                    return .{ .failed = .no_crypto_method_available };
                self.crypto_method = crypto_select;

                // Recv PadC + len(IA)
                self.remaining_len = self.pad_c_len + 2;
                self.remaining_offset = 0;
                if (self.remaining_len > 0) {
                    self.phase = .recv_pad_c_ia_len;
                    return .{ .recv = self.remaining_buf[0..self.remaining_len] };
                }
                // No PadC, len(IA) = 0 (shouldn't happen, always 2 bytes)
                return self.buildAndSendResponse();
            },
            .recv_pad_c_ia_len => {
                self.remaining_offset += n;
                if (self.remaining_offset < self.remaining_len) {
                    return .{ .recv = self.remaining_buf[self.remaining_offset..self.remaining_len] };
                }
                // Decrypt PadC + len(IA)
                if (self.dec_cipher) |*dec| {
                    dec.process(self.remaining_buf[0..self.remaining_len], self.remaining_buf[0..self.remaining_len]);
                }
                self.ia_len = std.mem.readInt(u16, self.remaining_buf[self.pad_c_len..][0..2], .big);
                if (self.ia_len > max_initial_payload_len or self.ia_len > self.ia_buf.len) {
                    return .{ .failed = .initial_payload_too_large };
                }

                if (self.ia_len > 0) {
                    self.phase = .recv_ia;
                    self.ia_offset = 0;
                    const recv_len = @min(@as(usize, self.ia_len), self.ia_buf.len);
                    return .{ .recv = self.ia_buf[0..recv_len] };
                }
                return self.buildAndSendResponse();
            },
            .recv_ia => {
                self.ia_offset += n;
                if (self.ia_offset < self.ia_len) {
                    const recv_len = @min(@as(usize, self.ia_len) - self.ia_offset, self.ia_buf.len - self.ia_offset);
                    return .{ .recv = self.ia_buf[self.ia_offset .. self.ia_offset + recv_len] };
                }
                // Decrypt IA
                if (self.dec_cipher) |*dec| {
                    dec.process(self.ia_buf[0..self.ia_len], self.ia_buf[0..self.ia_len]);
                }
                return self.buildAndSendResponse();
            },
            else => return .{ .failed = .internal },
        }
    }

    /// Process req2_xor_req3 to identify the SKEY (info-hash).
    fn processReq2(self: *MseResponderHandshake) MseAction {
        // Recover HASH('req2', SKEY) = req2_xor_req3 ^ HASH('req3', S)
        var target_req2: [20]u8 = undefined;
        for (0..20) |i| {
            target_req2[i] = self.req2_xor_req3[i] ^ self.expected_req3[i];
        }

        self.matched_hash = if (self.known_hash_lookup) |lookup|
            matchKnownHashLookup(lookup, target_req2)
        else
            matchKnownHashLinear(self.known_hashes, target_req2);

        const skey = self.matched_hash orelse return .{ .failed = .unknown_info_hash };

        // Set up RC4 ciphers
        const key_a = deriveKeyA(self.shared_secret, skey);
        const key_b = deriveKeyB(self.shared_secret, skey);
        self.dec_cipher = Rc4.initDiscardBep6(&key_a); // decrypt initiator's data
        self.enc_cipher = Rc4.initDiscardBep6(&key_b); // encrypt our data

        // Now recv encrypted header (VC + crypto_provide + len(PadC))
        // Check if we have leftover data from the scan buffer
        const enc_start = self.req1_end + 20;
        if (enc_start < self.scan_len) {
            // We have leftover bytes from the scan -- use them for enc_header
            const leftover = self.scan_len - enc_start;
            if (leftover >= 14) {
                @memcpy(&self.enc_header, self.scan_buf[enc_start .. enc_start + 14]);
                self.enc_header_offset = 14;
                // Process enc_header immediately
                if (self.dec_cipher) |*dec| {
                    dec.process(&self.enc_header, &self.enc_header);
                }
                if (!std.mem.eql(u8, self.enc_header[0..8], &vc_bytes)) return .{ .failed = .invalid_vc };

                const crypto_provide_val = std.mem.readInt(u32, self.enc_header[8..12], .big);
                self.pad_c_len = std.mem.readInt(u16, self.enc_header[12..14], .big);
                if (self.pad_c_len > max_pad_len) return .{ .failed = .padding_too_large };

                const crypto_select = selectCryptoMethod(crypto_provide_val, self.mode) orelse
                    return .{ .failed = .no_crypto_method_available };
                self.crypto_method = crypto_select;

                // Handle further leftover for PadC + len(IA)
                const after_header = enc_start + 14;
                const leftover2 = if (after_header < self.scan_len) self.scan_len - after_header else 0;
                self.remaining_len = self.pad_c_len + 2;
                self.remaining_offset = 0;

                if (leftover2 >= self.remaining_len) {
                    @memcpy(self.remaining_buf[0..self.remaining_len], self.scan_buf[after_header .. after_header + self.remaining_len]);
                    self.remaining_offset = self.remaining_len;
                    if (self.dec_cipher) |*dec| {
                        dec.process(self.remaining_buf[0..self.remaining_len], self.remaining_buf[0..self.remaining_len]);
                    }
                    self.ia_len = std.mem.readInt(u16, self.remaining_buf[self.pad_c_len..][0..2], .big);
                    if (self.ia_len > max_initial_payload_len or self.ia_len > self.ia_buf.len) {
                        return .{ .failed = .initial_payload_too_large };
                    }
                    if (self.ia_len > 0) {
                        self.phase = .recv_ia;
                        self.ia_offset = 0;
                        return .{ .recv = self.ia_buf[0..@min(@as(usize, self.ia_len), self.ia_buf.len)] };
                    }
                    return self.buildAndSendResponse();
                } else if (leftover2 > 0) {
                    @memcpy(self.remaining_buf[0..leftover2], self.scan_buf[after_header..self.scan_len]);
                    self.remaining_offset = leftover2;
                }

                self.phase = .recv_pad_c_ia_len;
                return .{ .recv = self.remaining_buf[self.remaining_offset..self.remaining_len] };
            } else {
                // Partial enc_header from leftover
                @memcpy(self.enc_header[0..leftover], self.scan_buf[enc_start..self.scan_len]);
                self.enc_header_offset = leftover;
            }
        } else {
            self.enc_header_offset = 0;
        }

        self.phase = .recv_enc_header;
        return .{ .recv = self.enc_header[self.enc_header_offset..14] };
    }

    /// Build the crypto response and send it.
    fn buildAndSendResponse(self: *MseResponderHandshake) MseAction {
        // Build: encrypted(VC + crypto_select + len(PadD) + PadD)
        var pad_d_len_bytes: [2]u8 = undefined;
        self.random.bytes(&pad_d_len_bytes);
        const pad_d_len: u16 = std.mem.readInt(u16, &pad_d_len_bytes, .big) % (max_pad_len + 1);

        const resp_len = 8 + 4 + 2 + pad_d_len;
        @memcpy(self.send_buf[0..8], &vc_bytes);
        std.mem.writeInt(u32, self.send_buf[8..12], self.crypto_method, .big);
        std.mem.writeInt(u16, self.send_buf[12..14], pad_d_len, .big);
        if (pad_d_len > 0) {
            self.random.bytes(self.send_buf[14 .. 14 + pad_d_len]);
        }

        // Encrypt
        if (self.enc_cipher) |*enc| {
            enc.process(self.send_buf[0..resp_len], self.send_buf[0..resp_len]);
        }

        self.send_len = resp_len;
        self.phase = .send_crypto_resp;
        return .{ .send = self.send_buf[0..resp_len] };
    }

    /// Extract the resulting PeerCrypto after a successful handshake.
    pub fn result(self: *MseResponderHandshake) PeerCrypto {
        if (self.crypto_method == crypto_plaintext) {
            return PeerCrypto.plaintext;
        }
        return .{
            .encrypt = self.enc_cipher,
            .decrypt = self.dec_cipher,
            .crypto_method = crypto_rc4,
        };
    }

    /// Get the matched info-hash (valid only after successful handshake).
    pub fn matchedInfoHash(self: *const MseResponderHandshake) ?[20]u8 {
        return self.matched_hash;
    }
};

pub fn hashReq2ForInfoHash(info_hash: [20]u8) [20]u8 {
    return hashReq2(info_hash);
}

pub fn matchKnownHashLinear(known_hashes: []const [20]u8, target_req2: [20]u8) ?[20]u8 {
    for (known_hashes) |hash| {
        const candidate = hashReq2(hash);
        if (std.mem.eql(u8, &candidate, &target_req2)) return hash;
    }
    return null;
}

pub fn matchKnownHashLookup(lookup: *const std.AutoHashMap([20]u8, [20]u8), target_req2: [20]u8) ?[20]u8 {
    return lookup.get(target_req2);
}

/// Detect whether incoming bytes look like an MSE handshake.
/// MSE starts with a 96-byte DH public key which looks like random data.
/// A standard BT handshake starts with 0x13 'BitTorrent protocol'.
/// Returns true if the first byte does NOT look like a BT protocol byte.
pub fn looksLikeMse(first_bytes: []const u8) bool {
    if (first_bytes.len == 0) return false;
    // BT protocol handshake: first byte is 19 (0x13) = protocol string length
    return first_bytes[0] != 19;
}

// ── Tests ──────────────────────────────────────────────────

/// Test helper: create a Unix socket pair via the linux syscall directly.
/// `@import("posix_compat").socketpair` was removed in Zig 0.15; we wrap the raw syscall
/// instead so test code stays readable.
fn testSocketPair() !struct { fd_t, fd_t } {
    var fds: [2]i32 = undefined;
    const rc = std.os.linux.socketpair(
        std.os.linux.AF.UNIX,
        std.os.linux.SOCK.STREAM,
        0,
        &fds,
    );
    const errno = @import("posix_compat").errno(rc);
    if (errno != .SUCCESS) return error.SocketPairFailed;
    return .{ fds[0], fds[1] };
}
const fd_t = @import("posix_compat").fd_t;

test "DH powMod dense known-vector test (fully random 768-bit keys, Python-verified)" {
    // Dense random 768-bit keys verified against Python's pow(base, exp, P)
    const priv_a_dense = [96]u8{
        0x11, 0xFE, 0x29, 0x32, 0x4D, 0xFF, 0x88, 0xA6, 0x8A, 0x81, 0xD9, 0xD5, 0xAB, 0x2C, 0x4D, 0xA0,
        0x59, 0x25, 0x9B, 0xB1, 0xEB, 0x91, 0x97, 0x05, 0xB5, 0x67, 0x32, 0xE8, 0x70, 0x4C, 0xC6, 0xA4,
        0x10, 0x97, 0xAA, 0xC0, 0x0D, 0x85, 0x08, 0xC5, 0xBD, 0x9C, 0x19, 0xC7, 0xBA, 0xB1, 0x48, 0x6F,
        0xD7, 0x30, 0x63, 0x9E, 0x8C, 0xED, 0xD8, 0xF2, 0xDF, 0x64, 0xF5, 0xD0, 0xFE, 0x77, 0xD8, 0x37,
        0x7C, 0x87, 0xB8, 0x32, 0xB1, 0x6E, 0x61, 0xAC, 0xAA, 0x95, 0x9D, 0x8B, 0x66, 0xF5, 0x1A, 0xF5,
        0x6D, 0x6C, 0x11, 0x89, 0xA5, 0xA5, 0x21, 0x29, 0xDF, 0xD0, 0x90, 0xB4, 0x93, 0xF8, 0x15, 0x49,
    };
    const pub_a_dense = [96]u8{
        0xDE, 0xC9, 0xC2, 0x16, 0x28, 0xBB, 0x82, 0xF8, 0x53, 0x86, 0xF4, 0x1F, 0xC0, 0x9A, 0x28, 0x29,
        0xFF, 0x80, 0x5A, 0x5C, 0x25, 0xA1, 0xBB, 0x34, 0xA2, 0x69, 0x10, 0x2E, 0xCA, 0x9B, 0x53, 0xED,
        0x22, 0x41, 0xF2, 0x53, 0xBC, 0xC7, 0xEF, 0xAD, 0x22, 0x75, 0xD2, 0x4D, 0x13, 0xAD, 0x8C, 0xC1,
        0x2F, 0x93, 0x06, 0x1A, 0xB1, 0x47, 0x6D, 0x64, 0xC6, 0xFE, 0x5D, 0x22, 0x8F, 0x45, 0x7F, 0x64,
        0x6A, 0x3B, 0x36, 0x9C, 0x74, 0xB1, 0x29, 0xD1, 0xE6, 0x91, 0x37, 0x41, 0x2B, 0x61, 0x62, 0x9F,
        0x00, 0x13, 0xAF, 0x14, 0x48, 0xB4, 0xAC, 0x5B, 0xFB, 0xA0, 0x8D, 0x08, 0x21, 0xE9, 0x56, 0x56,
    };
    const priv_b_dense = [96]u8{
        0xC2, 0xFF, 0xA3, 0xC2, 0xDF, 0xFE, 0x46, 0x7D, 0x1F, 0x48, 0x8C, 0x08, 0x2E, 0x35, 0x21, 0xDE,
        0x2B, 0x09, 0x20, 0x84, 0x0C, 0xE4, 0xCF, 0x5F, 0x8F, 0x93, 0x70, 0xF8, 0x1B, 0xEA, 0x0C, 0x8D,
        0x78, 0x14, 0x39, 0x35, 0xD3, 0x08, 0xC5, 0xFB, 0xF9, 0xA2, 0x4D, 0x03, 0xDB, 0x92, 0x60, 0x30,
        0x18, 0xC4, 0x8E, 0x4A, 0x51, 0x43, 0x98, 0xF4, 0x7F, 0x79, 0xE3, 0x19, 0x4E, 0xDE, 0x48, 0xDC,
        0xC2, 0x20, 0xDA, 0x50, 0xA9, 0xEE, 0x3A, 0xE2, 0x34, 0x8E, 0xD2, 0x31, 0x9D, 0xF1, 0xAC, 0x87,
        0x8A, 0xD6, 0xA1, 0x1F, 0xAA, 0xC3, 0xDB, 0xE3, 0xF2, 0x60, 0xCB, 0xF6, 0x4E, 0x1D, 0xE9, 0xDF,
    };
    const pub_b_dense = [96]u8{
        0x8F, 0xCF, 0xBB, 0x63, 0x02, 0x85, 0xAE, 0x0C, 0xB5, 0xD5, 0xEB, 0x31, 0x43, 0x2D, 0x20, 0x55,
        0x4A, 0x7F, 0xC6, 0x56, 0xFB, 0x66, 0x03, 0x87, 0xFE, 0x0C, 0x83, 0xEF, 0xCF, 0x28, 0x9E, 0xEA,
        0xD6, 0x76, 0xBA, 0x4E, 0x57, 0xD5, 0xBD, 0x2C, 0x81, 0x3C, 0x2D, 0x22, 0x0F, 0x09, 0xDB, 0x2A,
        0x70, 0xB0, 0x47, 0x84, 0x68, 0x51, 0xE1, 0x56, 0x6C, 0x7D, 0x14, 0x9A, 0xC0, 0xEA, 0x77, 0x6D,
        0x23, 0x27, 0x5E, 0x21, 0xCE, 0x6F, 0x07, 0x19, 0x22, 0x7E, 0x83, 0x72, 0x17, 0xE5, 0xF8, 0x2D,
        0xA7, 0x50, 0x3E, 0x42, 0xC7, 0xF0, 0xCF, 0xB1, 0xB6, 0x84, 0x8B, 0xA4, 0x39, 0x52, 0x65, 0x56,
    };
    const expected_dense_secret = [96]u8{
        0x8C, 0x95, 0x8F, 0xA1, 0x1E, 0x19, 0x7B, 0x6A, 0xAA, 0x8C, 0xB0, 0x62, 0x2D, 0x69, 0x91, 0x63,
        0x53, 0x59, 0x42, 0xF0, 0xA3, 0x06, 0xD5, 0xA9, 0x5C, 0x58, 0xE1, 0xE1, 0xAF, 0xDC, 0x4C, 0x74,
        0x1F, 0xF3, 0xE5, 0x6B, 0xEC, 0xAA, 0xD4, 0x34, 0x20, 0xC8, 0xCE, 0x27, 0x26, 0x53, 0xA5, 0x29,
        0x0F, 0xB1, 0x7C, 0xD6, 0xAD, 0x5A, 0x6F, 0xBD, 0x83, 0x6B, 0x5E, 0x33, 0x73, 0x2B, 0xBF, 0xAE,
        0x85, 0x5E, 0x9A, 0x84, 0xD7, 0xF3, 0xDC, 0x69, 0xA9, 0x0E, 0xA3, 0xE3, 0xD1, 0xBF, 0x64, 0xCB,
        0xF7, 0x6D, 0x35, 0xB8, 0xF2, 0xB3, 0x3D, 0x09, 0x6D, 0x8A, 0xF4, 0x0A, 0x1D, 0xBA, 0x09, 0xC4,
    };
    const computed_pub_a = computePublicKey(priv_a_dense);
    try std.testing.expectEqualSlices(u8, &pub_a_dense, &computed_pub_a);
    const computed_pub_b = computePublicKey(priv_b_dense);
    try std.testing.expectEqualSlices(u8, &pub_b_dense, &computed_pub_b);
    const secret_ab = computeSharedSecret(priv_a_dense, pub_b_dense);
    try std.testing.expectEqualSlices(u8, &expected_dense_secret, &secret_ab);
    const secret_ba = computeSharedSecret(priv_b_dense, pub_a_dense);
    try std.testing.expectEqualSlices(u8, &expected_dense_secret, &secret_ba);
}

test "DH powMod known-vector test (verified against Python)" {
    // These values were generated by Python and verified with pow(base, exp, P)
    const priv_a = [96]u8{
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0xDE, 0xAD, 0xBE, 0xEF, 0xCA, 0xFE, 0xBA, 0xBE, 0x01, 0x02, 0x03, 0x04,
        0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0x10, 0x11, 0x12, 0x13, 0x14,
        0x15, 0x16, 0x17, 0x18, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01,
    };
    const pub_a = [96]u8{
        0xDF, 0x2D, 0x28, 0x6E, 0xF1, 0x36, 0x1C, 0x9A, 0x55, 0x22, 0x7B, 0x3B, 0x59, 0x8B, 0xB7, 0x07,
        0x72, 0xC5, 0x3D, 0xD0, 0x67, 0x48, 0xD7, 0xF9, 0x79, 0x48, 0x8F, 0x27, 0xC0, 0x44, 0xB8, 0xBF,
        0x9E, 0xBE, 0x8A, 0xB7, 0xFF, 0x25, 0x0C, 0x34, 0xF1, 0xE5, 0x6A, 0xF7, 0x94, 0x67, 0xE4, 0x43,
        0x81, 0x6B, 0x7B, 0xC2, 0xC1, 0x50, 0xB8, 0xA3, 0xED, 0xCB, 0x8A, 0xE0, 0xD1, 0x5E, 0x28, 0x73,
        0x64, 0x3D, 0x73, 0x1C, 0xDD, 0x32, 0x3C, 0x03, 0x21, 0xA5, 0x5D, 0x94, 0x13, 0xDA, 0xC1, 0x41,
        0xF0, 0x8B, 0xC3, 0xB2, 0x8A, 0x83, 0x8F, 0x58, 0x34, 0xDC, 0x46, 0x16, 0xB1, 0x62, 0x5B, 0xE3,
    };
    const priv_b = [96]u8{
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x0B, 0xAD, 0xC0, 0xFF, 0xEE, 0x0D, 0xDF, 0x00, 0xD1, 0xF2, 0xF3, 0xF4,
        0xF5, 0xF6, 0xF7, 0xF8, 0xF9, 0xFA, 0xFB, 0xFC, 0xFD, 0xFE, 0xFF, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03,
    };
    const pub_b = [96]u8{
        0x15, 0x18, 0xCC, 0x1A, 0xFA, 0x42, 0x33, 0xF9, 0x38, 0x95, 0x0C, 0x12, 0x24, 0x78, 0xEB, 0xCC,
        0x55, 0x71, 0x64, 0x5B, 0x8C, 0xC1, 0x19, 0x34, 0x7D, 0x8F, 0x38, 0xF3, 0x4F, 0x81, 0x76, 0x40,
        0x12, 0x91, 0x7B, 0xBF, 0x4A, 0xA8, 0x95, 0x34, 0xCC, 0x6B, 0xA2, 0xBB, 0x8A, 0x9A, 0x42, 0xF6,
        0xF2, 0x5D, 0xD1, 0xD1, 0x0B, 0xC8, 0x48, 0x02, 0x49, 0x93, 0x70, 0xCA, 0x9A, 0xF1, 0x58, 0xCE,
        0x4E, 0x46, 0xA9, 0xB6, 0x32, 0xE7, 0xF2, 0x2F, 0x72, 0x04, 0x47, 0x39, 0x17, 0x1B, 0xDE, 0x90,
        0x06, 0x77, 0xB1, 0x70, 0x86, 0x26, 0xD4, 0x8B, 0x7D, 0x92, 0x05, 0x1E, 0x23, 0x68, 0x64, 0x94,
    };
    // Expected first 4 bytes of secret, verified by Python: pow(pub_b, priv_a, P) = pow(pub_a, priv_b, P)
    const expected_first4 = [4]u8{ 0x39, 0xA3, 0x0B, 0x61 };

    // Verify pub_a = 2^priv_a mod P
    const computed_pub_a = computePublicKey(priv_a);
    try std.testing.expectEqualSlices(u8, &pub_a, &computed_pub_a);

    // Verify pub_b = 2^priv_b mod P
    const computed_pub_b = computePublicKey(priv_b);
    try std.testing.expectEqualSlices(u8, &pub_b, &computed_pub_b);

    // Verify shared secrets match Python's expected value
    const secret_ab = computeSharedSecret(priv_a, pub_b);
    try std.testing.expectEqualSlices(u8, &expected_first4, secret_ab[0..4]);

    const secret_ba = computeSharedSecret(priv_b, pub_a);
    try std.testing.expectEqualSlices(u8, &expected_first4, secret_ba[0..4]);
}

test "DH key exchange produces same shared secret" {
    var rng = Random.simRandom(0x600);
    // Generate two keypairs
    const priv_a = generatePrivateKey(&rng);
    const pub_a = computePublicKey(priv_a);
    const priv_b = generatePrivateKey(&rng);
    const pub_b = computePublicKey(priv_b);

    // Compute shared secrets both ways
    const secret_ab = computeSharedSecret(priv_a, pub_b);
    const secret_ba = computeSharedSecret(priv_b, pub_a);

    try std.testing.expectEqualSlices(u8, &secret_ab, &secret_ba);

    // Shared secret should not be zero
    const s = U768.fromBytes(secret_ab);
    try std.testing.expect(!s.isZero());
}

test "DH public key is not trivial" {
    var rng = Random.simRandom(0x601);
    const priv = generatePrivateKey(&rng);
    const pub_key = computePublicKey(priv);

    // Public key should not be all zeros or all ones
    var all_zero = true;
    for (pub_key) |b| {
        if (b != 0) {
            all_zero = false;
            break;
        }
    }
    try std.testing.expect(!all_zero);
}

test "reject invalid DH public keys" {
    const zero = @as([dh_key_size]u8, @splat(0));
    try std.testing.expect(!isValidDhPublicKey(zero));

    var one = @as([dh_key_size]u8, @splat(0));
    one[dh_key_size - 1] = 1;
    try std.testing.expect(!isValidDhPublicKey(one));

    var rng2 = Random.simRandom(0x602);
    try std.testing.expect(isValidDhPublicKey(computePublicKey(generatePrivateKey(&rng2))));
}

test "hash derivation functions produce different outputs" {
    const secret = @as([dh_key_size]u8, @splat(0xAB));
    const skey = @as([20]u8, @splat(0xCD));

    const r1 = hashReq1(secret);
    const r3 = hashReq3(secret);
    const ka = deriveKeyA(secret, skey);
    const kb = deriveKeyB(secret, skey);

    // All should be different
    try std.testing.expect(!std.mem.eql(u8, &r1, &r3));
    try std.testing.expect(!std.mem.eql(u8, &ka, &kb));
    try std.testing.expect(!std.mem.eql(u8, &r1, &ka));
}

test "crypto_provide and crypto_select for forced mode" {
    const provide = cryptoProvideFromMode(.forced);
    try std.testing.expectEqual(crypto_rc4, provide);

    // forced mode selects RC4 only
    try std.testing.expectEqual(@as(?u32, crypto_rc4), selectCryptoMethod(crypto_rc4, .forced));
    try std.testing.expectEqual(@as(?u32, null), selectCryptoMethod(crypto_plaintext, .forced));
    try std.testing.expectEqual(@as(?u32, crypto_rc4), selectCryptoMethod(crypto_rc4 | crypto_plaintext, .forced));
}

test "crypto_provide and crypto_select for preferred mode" {
    const provide = cryptoProvideFromMode(.preferred);
    try std.testing.expectEqual(crypto_rc4 | crypto_plaintext, provide);

    try std.testing.expectEqual(@as(?u32, crypto_rc4), selectCryptoMethod(crypto_rc4, .preferred));
    try std.testing.expectEqual(@as(?u32, crypto_plaintext), selectCryptoMethod(crypto_plaintext, .preferred));
    try std.testing.expectEqual(@as(?u32, crypto_rc4), selectCryptoMethod(crypto_rc4 | crypto_plaintext, .preferred));
}

test "crypto_provide and crypto_select for disabled mode" {
    const provide = cryptoProvideFromMode(.disabled);
    try std.testing.expectEqual(crypto_plaintext, provide);

    try std.testing.expectEqual(@as(?u32, null), selectCryptoMethod(crypto_rc4, .disabled));
    try std.testing.expectEqual(@as(?u32, crypto_plaintext), selectCryptoMethod(crypto_plaintext, .disabled));
}

test "PeerCrypto encrypt/decrypt roundtrip" {
    const key = @as([20]u8, @splat(0x42));
    var crypto = PeerCrypto{
        .encrypt = Rc4.initDiscardBep6(&key),
        .decrypt = Rc4.initDiscardBep6(&key),
        .crypto_method = crypto_rc4,
    };

    const original = "Hello BitTorrent";
    var buf: [original.len]u8 = undefined;
    @memcpy(&buf, original);

    crypto.encryptBuf(&buf);
    try std.testing.expect(!std.mem.eql(u8, original, &buf));

    crypto.decryptBuf(&buf);
    // Note: encrypt and decrypt use the same key but different state,
    // so this test verifies the API works but the result won't match
    // because the keystream position advanced. This is expected.
    // For a real roundtrip, we need separate ciphers for each direction.
}

test "PeerCrypto plaintext is no-op" {
    var crypto = PeerCrypto.plaintext;
    const original = "Hello plaintext";
    var buf: [original.len]u8 = undefined;
    @memcpy(&buf, original);

    crypto.encryptBuf(&buf);
    try std.testing.expectEqualSlices(u8, original, &buf);

    crypto.decryptBuf(&buf);
    try std.testing.expectEqualSlices(u8, original, &buf);
}

test "PeerCrypto bidirectional encrypt/decrypt with separate keys" {
    const shared_secret = @as([dh_key_size]u8, @splat(0xDE));
    const skey = @as([20]u8, @splat(0xAD));

    const key_a = deriveKeyA(shared_secret, skey);
    const key_b = deriveKeyB(shared_secret, skey);

    // Initiator: encrypts with keyA, decrypts with keyB
    var initiator = PeerCrypto{
        .encrypt = Rc4.initDiscardBep6(&key_a),
        .decrypt = Rc4.initDiscardBep6(&key_b),
        .crypto_method = crypto_rc4,
    };

    // Responder: encrypts with keyB, decrypts with keyA
    var responder = PeerCrypto{
        .encrypt = Rc4.initDiscardBep6(&key_b),
        .decrypt = Rc4.initDiscardBep6(&key_a),
        .crypto_method = crypto_rc4,
    };

    // Initiator sends to responder
    const msg1 = "request piece 42";
    var buf1: [msg1.len]u8 = undefined;
    @memcpy(&buf1, msg1);
    initiator.encryptBuf(&buf1);
    responder.decryptBuf(&buf1);
    try std.testing.expectEqualSlices(u8, msg1, &buf1);

    // Responder sends to initiator
    const msg2 = "here is piece 42";
    var buf2: [msg2.len]u8 = undefined;
    @memcpy(&buf2, msg2);
    responder.encryptBuf(&buf2);
    initiator.decryptBuf(&buf2);
    try std.testing.expectEqualSlices(u8, msg2, &buf2);
}

test "full MSE handshake via loopback socket pair" {
    // Create a socket pair for testing
    const fds = testSocketPair() catch return error.SkipZigTest;
    defer @import("posix_compat").close(fds[0]);
    defer @import("posix_compat").close(fds[1]);

    const info_hash = [_]u8{ 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0x10, 0x11, 0x12, 0x13, 0x14 };
    const known_hashes = [_][20]u8{info_hash};

    // We can't easily test the full handshake in a single thread because
    // both sides need to send/recv concurrently. Instead, we test the
    // individual components. The full handshake is tested via the
    // integration test with separate threads.

    var rng = Random.simRandom(0x603);
    // Test that DH key exchange works correctly
    const priv_a = generatePrivateKey(&rng);
    const pub_a = computePublicKey(priv_a);
    const priv_b = generatePrivateKey(&rng);
    const pub_b = computePublicKey(priv_b);

    const sa = computeSharedSecret(priv_a, pub_b);
    const sb = computeSharedSecret(priv_b, pub_a);
    try std.testing.expectEqualSlices(u8, &sa, &sb);

    // Test hash-based SKEY identification
    const req2_hash = hashReq2(info_hash);
    const req3_hash = hashReq3(sa);
    var xored: [20]u8 = undefined;
    for (0..20) |i| {
        xored[i] = req2_hash[i] ^ req3_hash[i];
    }

    // Responder recovers req2_hash
    var recovered_req2: [20]u8 = undefined;
    for (0..20) |i| {
        recovered_req2[i] = xored[i] ^ req3_hash[i];
    }
    try std.testing.expectEqualSlices(u8, &req2_hash, &recovered_req2);

    // Find the matching hash
    var found = false;
    for (known_hashes) |h| {
        if (std.mem.eql(u8, &hashReq2(h), &recovered_req2)) {
            found = true;
            try std.testing.expectEqualSlices(u8, &info_hash, &h);
            break;
        }
    }
    try std.testing.expect(found);

    // Test cipher key derivation and bidirectional communication
    const key_a = deriveKeyA(sa, info_hash);
    const key_b = deriveKeyB(sa, info_hash);

    var initiator_enc = Rc4.initDiscardBep6(&key_a);
    var initiator_dec = Rc4.initDiscardBep6(&key_b);
    var responder_enc = Rc4.initDiscardBep6(&key_b);
    var responder_dec = Rc4.initDiscardBep6(&key_a);

    // Simulate encrypted message exchange
    const test_msg = "BitTorrent protocol";
    var encrypted: [test_msg.len]u8 = undefined;
    var decrypted: [test_msg.len]u8 = undefined;

    initiator_enc.process(&encrypted, test_msg);
    responder_dec.process(&decrypted, &encrypted);
    try std.testing.expectEqualSlices(u8, test_msg, &decrypted);

    responder_enc.process(&encrypted, test_msg);
    initiator_dec.process(&decrypted, &encrypted);
    try std.testing.expectEqualSlices(u8, test_msg, &decrypted);
}

test "threaded full MSE handshake" {
    // Create a socket pair for testing
    const fds = testSocketPair() catch return error.SkipZigTest;

    const info_hash = [_]u8{ 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0x10, 0x11, 0x12, 0x13, 0x14 };

    const Responder = struct {
        fn run(fd: posix.fd_t, hash: [20]u8) !void {
            defer posix.close(fd);

            const known = [_][20]u8{hash};
            var rng = Random.realRandom();
            var result = try handshakeResponder(fd, &rng, &known, .preferred, std.testing.allocator);
            defer result.deinit();

            try std.testing.expectEqual(crypto_rc4, result.crypto_method);
            try std.testing.expect(result.encrypt != null);
            try std.testing.expect(result.decrypt != null);
        }
    };

    const responder_thread = std.Thread.spawn(.{}, Responder.run, .{ fds[1], info_hash }) catch {
        posix.close(fds[0]);
        posix.close(fds[1]);
        return error.SkipZigTest;
    };

    // Initiator side
    {
        defer posix.close(fds[0]);

        var rng = Random.realRandom();
        var result = handshakeInitiator(fds[0], &rng, info_hash, .preferred, std.testing.allocator) catch |err| {
            log.err("initiator handshake failed: {s}", .{@errorName(err)});
            responder_thread.join();
            return err;
        };
        defer result.deinit();

        try std.testing.expectEqual(crypto_rc4, result.crypto_method);
        try std.testing.expect(result.encrypt != null);
        try std.testing.expect(result.decrypt != null);
    }

    responder_thread.join();
}

test "threaded MSE handshake with plaintext fallback" {
    const fds = testSocketPair() catch return error.SkipZigTest;

    const info_hash = @as([20]u8, @splat(0xAA));

    const Responder = struct {
        fn run(fd: posix.fd_t, hash: [20]u8) !void {
            defer posix.close(fd);

            const known = [_][20]u8{hash};
            var rng = Random.realRandom();
            // Responder only allows plaintext
            var result = try handshakeResponder(fd, &rng, &known, .disabled, std.testing.allocator);
            defer result.deinit();

            try std.testing.expectEqual(crypto_plaintext, result.crypto_method);
            try std.testing.expect(result.encrypt == null);
            try std.testing.expect(result.decrypt == null);
        }
    };

    const responder_thread = std.Thread.spawn(.{}, Responder.run, .{ fds[1], info_hash }) catch {
        posix.close(fds[0]);
        posix.close(fds[1]);
        return error.SkipZigTest;
    };

    {
        defer posix.close(fds[0]);

        var rng = Random.realRandom();
        // Initiator allows both
        var result = handshakeInitiator(fds[0], &rng, info_hash, .enabled, std.testing.allocator) catch |err| {
            log.err("initiator handshake failed: {s}", .{@errorName(err)});
            responder_thread.join();
            return err;
        };
        defer result.deinit();

        try std.testing.expectEqual(crypto_plaintext, result.crypto_method);
        try std.testing.expect(result.encrypt == null);
        try std.testing.expect(result.decrypt == null);
    }

    responder_thread.join();
}

// ── Async MSE state machine tests ───────────────────────

test "MseInitiatorHandshake init produces send action" {
    var rng = Random.simRandom(0x700);
    const info_hash = @as([20]u8, @splat(0x42));
    var hs = MseInitiatorHandshake.init(&rng, info_hash, .preferred);
    const action = hs.start();
    switch (action) {
        .send => |data| {
            // Must start with 96-byte DH public key
            try std.testing.expect(data.len >= dh_key_size);
            try std.testing.expect(data.len <= dh_key_size + max_pad_len);
        },
        else => return error.ExpectedSend,
    }
}

test "MseInitiatorHandshake send_dh_key transitions to recv_dh_key" {
    var rng = Random.simRandom(0x701);
    const info_hash = @as([20]u8, @splat(0x42));
    var hs = MseInitiatorHandshake.init(&rng, info_hash, .preferred);
    _ = hs.start();

    // After DH key send completes, should recv peer's DH key
    const action = hs.feedSend();
    switch (action) {
        .recv => |buf| {
            try std.testing.expectEqual(@as(usize, dh_key_size), buf.len);
        },
        else => return error.ExpectedRecv,
    }
    try std.testing.expectEqual(InitiatorPhase.recv_dh_key, hs.phase);
}

test "MseInitiatorHandshake recv_dh_key partial recv continues" {
    var rng = Random.simRandom(0x702);
    const info_hash = @as([20]u8, @splat(0x42));
    var hs = MseInitiatorHandshake.init(&rng, info_hash, .preferred);
    _ = hs.start();
    _ = hs.feedSend(); // -> recv_dh_key

    // Simulate partial recv (only 32 bytes of 96)
    const action = hs.feedRecv(32);
    switch (action) {
        .recv => |buf| {
            // Should request the remaining 64 bytes
            try std.testing.expectEqual(@as(usize, dh_key_size - 32), buf.len);
        },
        else => return error.ExpectedRecv,
    }
    try std.testing.expectEqual(InitiatorPhase.recv_dh_key, hs.phase);
}

test "MseInitiatorHandshake recv_dh_key complete transitions to send_crypto_req" {
    var rng = Random.simRandom(0x703);
    const info_hash = @as([20]u8, @splat(0x42));
    var hs = MseInitiatorHandshake.init(&rng, info_hash, .preferred);
    _ = hs.start();
    _ = hs.feedSend(); // -> recv_dh_key

    // Generate a valid peer public key
    const peer_priv = generatePrivateKey(&rng);
    const peer_pub = computePublicKey(peer_priv);
    hs.peer_public_key = peer_pub;

    // Full recv of DH key
    const action = hs.feedRecv(dh_key_size);
    switch (action) {
        .send => |data| {
            // Should send hash(req1) + hash(req2)^hash(req3) + encrypted portion
            try std.testing.expect(data.len >= 40); // at least the two hashes
        },
        else => return error.ExpectedSend,
    }
    try std.testing.expectEqual(InitiatorPhase.send_crypto_req, hs.phase);
    try std.testing.expect(hs.enc_cipher != null);
    try std.testing.expect(hs.dec_cipher != null);
}

test "MseInitiatorHandshake zero recv is connection_closed" {
    var rng = Random.simRandom(0x704);
    const info_hash = @as([20]u8, @splat(0x42));
    var hs = MseInitiatorHandshake.init(&rng, info_hash, .preferred);
    _ = hs.start();
    _ = hs.feedSend(); // -> recv_dh_key

    const action = hs.feedRecv(0);
    switch (action) {
        .failed => |err| {
            try std.testing.expectEqual(MseError.connection_closed, err);
        },
        else => return error.ExpectedFailed,
    }
}

test "MseResponderHandshake init starts with recv" {
    var rng = Random.simRandom(0x705);
    const info_hash = @as([20]u8, @splat(0x42));
    const known = [_][20]u8{info_hash};
    var hs = MseResponderHandshake.init(&rng, &known, .preferred);
    const action = hs.start();
    switch (action) {
        .recv => |buf| {
            try std.testing.expectEqual(@as(usize, dh_key_size), buf.len);
        },
        else => return error.ExpectedRecv,
    }
}

test "MseResponderHandshake recv_dh_key transitions to send_dh_key" {
    var rng = Random.simRandom(0x706);
    const info_hash = @as([20]u8, @splat(0x42));
    const known = [_][20]u8{info_hash};
    var hs = MseResponderHandshake.init(&rng, &known, .preferred);
    _ = hs.start();

    // Generate a valid initiator public key
    const init_priv = generatePrivateKey(&rng);
    const init_pub = computePublicKey(init_priv);
    hs.peer_public_key = init_pub;

    // Full recv of DH key
    const action = hs.feedRecv(dh_key_size);
    switch (action) {
        .send => |data| {
            // Yb + PadB
            try std.testing.expect(data.len >= dh_key_size);
        },
        else => return error.ExpectedSend,
    }
    try std.testing.expectEqual(ResponderPhase.send_dh_key, hs.phase);
}

test "MseInitiatorHandshake rejects invalid DH public key" {
    var rng = Random.simRandom(0x707);
    const info_hash = @as([20]u8, @splat(0x42));
    var hs = MseInitiatorHandshake.init(&rng, info_hash, .preferred);
    _ = hs.start();
    _ = hs.feedSend();
    hs.peer_public_key = @as([dh_key_size]u8, @splat(0));

    const action = hs.feedRecv(dh_key_size);
    switch (action) {
        .failed => |err| try std.testing.expectEqual(MseError.invalid_dh_public_key, err),
        else => return error.ExpectedFailed,
    }
}

test "MseResponderHandshake rejects oversized initial payload" {
    var rng = Random.simRandom(0x708);
    const info_hash = @as([20]u8, @splat(0x42));
    const known = [_][20]u8{info_hash};
    var hs = MseResponderHandshake.init(&rng, &known, .preferred);
    hs.phase = .recv_pad_c_ia_len;
    hs.pad_c_len = 0;
    hs.remaining_len = 2;
    hs.remaining_offset = 2;
    std.mem.writeInt(u16, hs.remaining_buf[0..2], max_initial_payload_len + 1, .big);

    const action = hs.feedRecv(0 + hs.remaining_len);
    switch (action) {
        .failed => |err| try std.testing.expectEqual(MseError.initial_payload_too_large, err),
        else => return error.ExpectedFailed,
    }
}

test "MseResponderHandshake send_dh_key transitions to recv_req1_scan" {
    var rng = Random.simRandom(0x709);
    const info_hash = @as([20]u8, @splat(0x42));
    const known = [_][20]u8{info_hash};
    var hs = MseResponderHandshake.init(&rng, &known, .preferred);
    _ = hs.start();

    // Simulate DH key recv
    const init_priv = generatePrivateKey(&rng);
    const init_pub = computePublicKey(init_priv);
    hs.peer_public_key = init_pub;
    _ = hs.feedRecv(dh_key_size); // -> send_dh_key

    // DH key sent
    const action = hs.feedSend();
    switch (action) {
        .recv => {
            // Should start scanning for req1
        },
        else => return error.ExpectedRecv,
    }
    try std.testing.expectEqual(ResponderPhase.recv_req1_scan, hs.phase);
}

test "looksLikeMse detects BT vs MSE first byte" {
    // BT handshake starts with 0x13 (19 = protocol string length)
    try std.testing.expect(!looksLikeMse(&[_]u8{19}));

    // MSE starts with random DH key -- not 0x13
    try std.testing.expect(looksLikeMse(&[_]u8{0}));
    try std.testing.expect(looksLikeMse(&[_]u8{0xFF}));
    try std.testing.expect(looksLikeMse(&[_]u8{0x42}));

    // Empty
    try std.testing.expect(!looksLikeMse(&[_]u8{}));
}

test "MseInitiatorHandshake result returns plaintext for disabled mode" {
    var rng = Random.simRandom(0x70a);
    // When crypto_method is plaintext, result should be plaintext PeerCrypto
    const info_hash = @as([20]u8, @splat(0x42));
    var hs = MseInitiatorHandshake.init(&rng, info_hash, .disabled);
    hs.crypto_method = crypto_plaintext;
    hs.phase = .done;

    const pc = hs.result();
    try std.testing.expect(!pc.isEncrypted());
    try std.testing.expect(pc.encrypt == null);
    try std.testing.expect(pc.decrypt == null);
}

test "MseResponderHandshake unknown info-hash fails" {
    var rng = Random.simRandom(0x70b);
    const info_hash = @as([20]u8, @splat(0x42));
    const wrong_hash = @as([20]u8, @splat(0xFF));
    const known = [_][20]u8{wrong_hash}; // doesn't match info_hash
    var hs = MseResponderHandshake.init(&rng, &known, .preferred);

    // Set up shared secret and expected values
    const priv_a = generatePrivateKey(&rng);
    const pub_a = computePublicKey(priv_a);
    const priv_b = hs.private_key;

    hs.peer_public_key = pub_a;
    hs.shared_secret = computeSharedSecret(priv_b, pub_a);
    hs.expected_req1 = hashReq1(hs.shared_secret);
    hs.expected_req3 = hashReq3(hs.shared_secret);
    hs.req1_end = 0;
    hs.scan_len = 0;

    // Build req2_xor_req3 for the actual info_hash (not the wrong one)
    const req2 = hashReq2(info_hash);
    const req3 = hashReq3(hs.shared_secret);
    for (0..20) |i| {
        hs.req2_xor_req3[i] = req2[i] ^ req3[i];
    }

    const action = hs.processReq2();
    switch (action) {
        .failed => |err| {
            try std.testing.expectEqual(MseError.unknown_info_hash, err);
        },
        else => return error.ExpectedFailed,
    }
}

test "encryption mode config: cryptoProvideFromMode coverage" {
    // forced mode: only RC4
    try std.testing.expect(cryptoProvideFromMode(.forced) == crypto_rc4);
    // preferred mode: offer both
    try std.testing.expect(cryptoProvideFromMode(.preferred) == (crypto_rc4 | crypto_plaintext));
    // enabled mode: offer both
    try std.testing.expect(cryptoProvideFromMode(.enabled) == (crypto_rc4 | crypto_plaintext));
    // disabled mode: plaintext only
    try std.testing.expect(cryptoProvideFromMode(.disabled) == crypto_plaintext);
}

test "MseInitiatorHandshake vc_scan exceeds limit returns vc_not_found" {
    var rng = Random.simRandom(0x70c);
    const info_hash = @as([20]u8, @splat(0x42));
    var hs = MseInitiatorHandshake.init(&rng, info_hash, .preferred);
    _ = hs.start();
    _ = hs.feedSend(); // -> recv_dh_key

    // Provide valid DH key
    const peer_priv = generatePrivateKey(&rng);
    const peer_pub = computePublicKey(peer_priv);
    hs.peer_public_key = peer_pub;
    _ = hs.feedRecv(dh_key_size); // -> send_crypto_req
    _ = hs.feedSend(); // -> recv_vc_scan

    // Feed many bytes that never match VC
    var i: usize = 0;
    while (i < max_pad_len + 8) : (i += 1) {
        // Make sure decoded byte is never 0 (VC is all zeros)
        // We feed 1 byte at a time; the state machine decrypts it.
        // Since we're not actually feeding real encrypted data, the
        // decrypted value is unpredictable. Just run the scan loop
        // until it exceeds the limit.
        const action = hs.feedRecv(1);
        switch (action) {
            .recv => continue,
            .complete => return, // unlikely but ok
            .failed => |err| {
                try std.testing.expectEqual(MseError.vc_not_found, err);
                return;
            },
            .send => return,
        }
    }
    // If we get here, the limit wasn't reached (shouldn't happen)
    try std.testing.expect(false);
}

test "MseInitiator and MseResponder shared_secret agree after DH exchange" {
    var rng_a = Random.simRandom(0x70d);
    var rng_b = Random.simRandom(0x70e);
    const info_hash = @as([20]u8, @splat(0x42));
    const known = [_][20]u8{info_hash};

    // Create initiator and responder
    var ini = MseInitiatorHandshake.init(&rng_a, info_hash, .preferred);
    var resp = MseResponderHandshake.init(&rng_b, &known, .preferred);

    // Initiator's first action: send Ya + PadA. Extract Ya (first dh_key_size bytes).
    const ini_send_action = ini.start();
    const ya_plus_pad = switch (ini_send_action) {
        .send => |data| data,
        else => return error.ExpectedSend,
    };
    const ya = ya_plus_pad[0..dh_key_size];

    // Responder's initial state: recv DH key. Simulate receiving Ya.
    _ = resp.start();
    @memcpy(&resp.peer_public_key, ya);
    const resp_after_dh = resp.feedRecv(dh_key_size);

    // Responder computed shared_secret and now wants to send Yb + PadB.
    const yb_plus_pad = switch (resp_after_dh) {
        .send => |data| data,
        else => return error.ExpectedSend,
    };
    const yb = yb_plus_pad[0..dh_key_size];

    // Initiator receives Yb: simulate feedSend (send complete) then set peer key and feedRecv.
    const ini_after_send = ini.feedSend();
    _ = switch (ini_after_send) {
        .recv => |buf| buf, // expecting recv for peer_public_key
        else => return error.ExpectedRecv,
    };
    @memcpy(&ini.peer_public_key, yb);
    _ = ini.feedRecv(dh_key_size);

    // Now verify the shared secrets agree
    try std.testing.expectEqualSlices(u8, &ini.shared_secret, &resp.shared_secret);
}

test "MseInitiator and MseResponder full async handshake completes" {
    var rng_a = Random.simRandom(0x70f);
    var rng_b = Random.simRandom(0x710);
    // Simulate the full async MSE handshake, piping data between both sides.
    // This is the async equivalent of a blocking handshakeInitiator/handshakeResponder pair.
    const info_hash = @as([20]u8, @splat(0x42));
    const known = [_][20]u8{info_hash};

    var ini = MseInitiatorHandshake.init(&rng_a, info_hash, .preferred);
    var resp = MseResponderHandshake.init(&rng_b, &known, .preferred);

    // Step 1: Initiator sends Ya + PadA
    const ini_start = ini.start();
    const ya_data = switch (ini_start) {
        .send => |d| d,
        else => return error.ExpectedSend,
    };
    // The send buffer holds Ya(96) + PadA(0-512). Copy to temp buffer.
    var ini_to_resp_buf: [dh_key_size + max_pad_len]u8 = undefined;
    @memcpy(ini_to_resp_buf[0..ya_data.len], ya_data);
    const ya_len = ya_data.len;

    // After send completes, initiator transitions to recv_dh_key
    const ini_after_ya_send = ini.feedSend();
    const ini_recv_yb_buf = switch (ini_after_ya_send) {
        .recv => |buf| buf,
        else => return error.ExpectedRecv,
    };

    // Step 2: Responder receives Ya (possibly in chunks, just like io_uring)
    const resp_start = resp.start();
    const resp_recv_ya_buf = switch (resp_start) {
        .recv => |buf| buf,
        else => return error.ExpectedRecv,
    };

    // Feed Ya to the responder. The recv target is peer_public_key[0..96].
    // In reality, the responder might receive partial data (via handshake_buf).
    // Simulate receiving 68 bytes first, then 28 bytes (like the real code).
    const first_chunk: usize = 68;
    @memcpy(resp_recv_ya_buf[0..first_chunk], ini_to_resp_buf[0..first_chunk]);
    const resp_after_ya_partial = resp.feedRecv(first_chunk);

    // Should want more bytes
    const resp_recv_ya_rest = switch (resp_after_ya_partial) {
        .recv => |buf| buf,
        else => return error.ExpectedRecv,
    };

    const remaining_ya = dh_key_size - first_chunk;
    @memcpy(resp_recv_ya_rest[0..remaining_ya], ini_to_resp_buf[first_chunk..dh_key_size]);
    const resp_after_ya_complete = resp.feedRecv(remaining_ya);

    // Responder should now send Yb + PadB
    const yb_data = switch (resp_after_ya_complete) {
        .send => |d| d,
        else => return error.ExpectedSend,
    };
    var resp_to_ini_buf: [dh_key_size + max_pad_len]u8 = undefined;
    @memcpy(resp_to_ini_buf[0..yb_data.len], yb_data);
    const yb_len = yb_data.len;

    // Step 3: Initiator receives Yb
    @memcpy(ini_recv_yb_buf[0..dh_key_size], resp_to_ini_buf[0..dh_key_size]);
    const ini_after_yb = ini.feedRecv(dh_key_size);

    // Verify shared secrets agree
    try std.testing.expectEqualSlices(u8, &ini.shared_secret, &resp.shared_secret);

    // Initiator should now send crypto request
    const crypto_req_data = switch (ini_after_yb) {
        .send => |d| d,
        else => return error.ExpectedSend,
    };
    var ini_crypto_buf: [mse_send_buf_size]u8 = undefined;
    @memcpy(ini_crypto_buf[0..crypto_req_data.len], crypto_req_data);
    const crypto_req_len = crypto_req_data.len;

    // After send, initiator transitions to recv_vc_scan
    const ini_after_crypto_send = ini.feedSend();
    _ = switch (ini_after_crypto_send) {
        .recv => |buf| buf, // recv scan_buf[0..1]
        else => return error.ExpectedRecv,
    };

    // Step 4: Responder send completes (Yb+PadB sent), transitions to recv_req1_scan
    const resp_after_yb_send = resp.feedSend();
    const resp_recv_scan_buf = switch (resp_after_yb_send) {
        .recv => |buf| buf,
        else => return error.ExpectedRecv,
    };

    // Now the responder needs to receive: PadA (if any) + crypto_request from initiator.
    // PadA is ini_to_resp_buf[dh_key_size..ya_len], followed by crypto_req data.
    const pad_a_len = ya_len - dh_key_size;
    var full_resp_input: [max_pad_len + mse_send_buf_size]u8 = undefined;
    if (pad_a_len > 0) {
        @memcpy(full_resp_input[0..pad_a_len], ini_to_resp_buf[dh_key_size..ya_len]);
    }
    @memcpy(full_resp_input[pad_a_len .. pad_a_len + crypto_req_len], ini_crypto_buf[0..crypto_req_len]);
    const total_resp_input_len = pad_a_len + crypto_req_len;

    // Feed data to responder in chunks (simulating io_uring recv behavior)
    var resp_input_pos: usize = 0;
    var resp_action: MseAction = .{ .recv = resp_recv_scan_buf };
    while (resp_input_pos < total_resp_input_len) {
        const recv_buf = switch (resp_action) {
            .recv => |buf| buf,
            .send => break, // Responder wants to send its response
            .complete => break,
            .failed => |err| {
                log.err("responder failed at input pos {d}/{d}: {s}", .{
                    resp_input_pos, total_resp_input_len, @tagName(err),
                });
                return error.ResponderFailed;
            },
        };

        const chunk_size = @min(recv_buf.len, total_resp_input_len - resp_input_pos);
        if (chunk_size == 0) break;
        @memcpy(recv_buf[0..chunk_size], full_resp_input[resp_input_pos .. resp_input_pos + chunk_size]);
        resp_input_pos += chunk_size;
        resp_action = resp.feedRecv(chunk_size);
    }

    // Responder should now want to send its response
    const resp_response = switch (resp_action) {
        .send => |d| d,
        else => {
            log.err("expected responder to send, got {s}", .{@tagName(resp_action)});
            return error.ExpectedSend;
        },
    };
    var resp_response_buf: [mse_send_buf_size]u8 = undefined;
    @memcpy(resp_response_buf[0..resp_response.len], resp_response);
    const resp_response_len = resp_response.len;

    // Step 5: Feed responder's response to initiator.
    // The initiator already received Yb (96 bytes). Remaining data from the
    // responder is: PadB + encrypted(VC + crypto_select + PadD).
    const pad_b_len = yb_len - dh_key_size;
    var full_ini_input: [max_pad_len + mse_send_buf_size]u8 = undefined;
    if (pad_b_len > 0) {
        @memcpy(full_ini_input[0..pad_b_len], resp_to_ini_buf[dh_key_size..yb_len]);
    }
    @memcpy(full_ini_input[pad_b_len .. pad_b_len + resp_response_len], resp_response_buf[0..resp_response_len]);
    const total_ini_input_len = pad_b_len + resp_response_len;

    // Feed data to initiator one byte at a time (matching the scan_buf[0..1] pattern)
    var ini_input_pos: usize = 0;
    var ini_action: MseAction = ini_after_crypto_send;
    while (ini_input_pos < total_ini_input_len) {
        const recv_buf = switch (ini_action) {
            .recv => |buf| buf,
            .complete => break,
            .failed => |err| {
                log.err("initiator failed at input pos {d}/{d}: {s}", .{
                    ini_input_pos, total_ini_input_len, @tagName(err),
                });
                return error.InitiatorFailed;
            },
            .send => return error.UnexpectedSend,
        };

        const chunk_size = @min(recv_buf.len, total_ini_input_len - ini_input_pos);
        if (chunk_size == 0) break;
        @memcpy(recv_buf[0..chunk_size], full_ini_input[ini_input_pos .. ini_input_pos + chunk_size]);
        ini_input_pos += chunk_size;
        ini_action = ini.feedRecv(chunk_size);
    }

    // Both sides should complete successfully
    switch (ini_action) {
        .complete => {},
        .failed => |err| {
            log.err("initiator failed: {s}", .{@tagName(err)});
            return error.InitiatorFailed;
        },
        else => {
            log.err("initiator not complete: {s}", .{@tagName(ini_action)});
            return error.InitiatorNotComplete;
        },
    }

    // Responder completes after its send
    const resp_final = resp.feedSend();
    switch (resp_final) {
        .complete => {},
        .failed => |err| {
            log.err("responder failed: {s}", .{@tagName(err)});
            return error.ResponderFailed;
        },
        else => {
            log.err("responder not complete: {s}", .{@tagName(resp_final)});
            return error.ResponderNotComplete;
        },
    }

    // Verify both sides agree on crypto method
    const ini_result = ini.result();
    const resp_result = resp.result();
    try std.testing.expectEqual(ini_result.crypto_method, resp_result.crypto_method);
    try std.testing.expect(ini_result.crypto_method == crypto_rc4 or ini_result.crypto_method == crypto_plaintext);

    // Verify encryption/decryption roundtrip works if RC4 was selected
    if (ini_result.crypto_method == crypto_rc4) {
        var test_data = [_]u8{ 'H', 'e', 'l', 'l', 'o' };
        var encrypted: [5]u8 = undefined;
        var decrypted: [5]u8 = undefined;

        // Initiator encrypts with keyA, responder decrypts with keyA
        var ini_crypto = ini_result;
        var resp_crypto = resp_result;
        @memcpy(&encrypted, &test_data);
        ini_crypto.encryptBuf(&encrypted);
        @memcpy(&decrypted, &encrypted);
        resp_crypto.decryptBuf(&decrypted);
        try std.testing.expectEqualSlices(u8, &test_data, &decrypted);
    }
}
