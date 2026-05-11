const std = @import("std");
const Random = @import("../runtime/random.zig").Random;

/// Session-based authentication matching qBittorrent's auth flow.
/// Sessions are identified by a random 32-character hex string (SID).
/// Sessions expire after a configurable inactivity timeout.
pub const SessionStore = struct {
    const max_sessions = 10;
    pub const sid_len = 32;

    sessions: [max_sessions]?Session = @as([max_sessions]?Session, @splat(null)),
    session_timeout_secs: i64 = 3600, // 1 hour default

    const Session = struct {
        sid: [sid_len]u8,
        last_active: i64,
    };

    /// Create a new session, returning the SID hex string.
    /// If max sessions are reached, evicts the oldest one.
    ///
    /// `random` is the daemon-wide CSPRNG (`runtime.Random`).
    /// Production holds an OS-seeded ChaCha8; sim tests inject a known
    /// seed so SIDs are byte-deterministic across runs.
    pub fn createSession(self: *SessionStore, random: *Random) [sid_len]u8 {
        const now = @import("time_compat").timestamp();

        // Find a free slot or the oldest session
        var target: usize = 0;
        var oldest_time: i64 = std.math.maxInt(i64);

        for (self.sessions, 0..) |session, i| {
            if (session == null) {
                target = i;
                break;
            }
            if (session.?.last_active < oldest_time) {
                oldest_time = session.?.last_active;
                target = i;
            }
        }

        var sid: [sid_len]u8 = undefined;
        generateSessionId(random, &sid);

        self.sessions[target] = .{
            .sid = sid,
            .last_active = now,
        };

        return sid;
    }

    /// Validate a session ID. Returns true if valid and not expired.
    /// Refreshes the session's last_active timestamp on success.
    pub fn validateSession(self: *SessionStore, sid: []const u8) bool {
        if (sid.len != sid_len) return false;
        const now = @import("time_compat").timestamp();

        for (&self.sessions) |*slot| {
            if (slot.*) |*session| {
                if (std.mem.eql(u8, &session.sid, sid)) {
                    if (now - session.last_active > self.session_timeout_secs) {
                        // Expired
                        slot.* = null;
                        return false;
                    }
                    session.last_active = now;
                    return true;
                }
            }
        }
        return false;
    }

    /// Remove a session (logout).
    pub fn removeSession(self: *SessionStore, sid: []const u8) void {
        if (sid.len != sid_len) return;
        for (&self.sessions) |*slot| {
            if (slot.*) |session| {
                if (std.mem.eql(u8, &session.sid, sid)) {
                    slot.* = null;
                    return;
                }
            }
        }
    }

    /// Count active (non-expired) sessions.
    pub fn activeCount(self: *const SessionStore) usize {
        const now = @import("time_compat").timestamp();
        var count: usize = 0;
        for (self.sessions) |session| {
            if (session) |s| {
                if (now - s.last_active <= self.session_timeout_secs) {
                    count += 1;
                }
            }
        }
        return count;
    }
};

fn generateSessionId(random: *Random, buf: *[SessionStore.sid_len]u8) void {
    const charset = "0123456789abcdef";
    var random_bytes: [SessionStore.sid_len / 2]u8 = undefined;
    random.bytes(&random_bytes);
    for (random_bytes, 0..) |byte, i| {
        buf[i * 2] = charset[byte >> 4];
        buf[i * 2 + 1] = charset[byte & 0x0f];
    }
}

/// Extract the SID value from a Cookie header line.
/// Expects the raw header data (all headers), searches for Cookie: ...SID=xxx...
pub fn extractSidFromHeaders(data: []const u8) ?[]const u8 {
    // Search through header lines for Cookie header
    var line_start: usize = 0;
    while (line_start < data.len) {
        const line_end = std.mem.indexOfPos(u8, data, line_start, "\r\n") orelse data.len;
        const line = data[line_start..line_end];

        // Check for "Cookie:" header (case-insensitive on the header name)
        if (line.len > 7 and std.ascii.eqlIgnoreCase(line[0..7], "Cookie:")) {
            // Parse cookie value: "Cookie: SID=abc123; other=val"
            const cookie_value = std.mem.trimStart(u8, line[7..], " ");
            return extractSidFromCookieValue(cookie_value);
        }

        if (line_end >= data.len) break;
        line_start = line_end + 2;
        // Stop at end of headers
        if (line.len == 0) break;
    }
    return null;
}

fn extractSidFromCookieValue(cookie: []const u8) ?[]const u8 {
    // Parse "SID=abc123" or "SID=abc123; other=val"
    var iter = std.mem.splitScalar(u8, cookie, ';');
    while (iter.next()) |pair| {
        const trimmed = std.mem.trim(u8, pair, " \t");
        if (trimmed.len > 4 and std.mem.eql(u8, trimmed[0..4], "SID=")) {
            return trimmed[4..];
        }
    }
    return null;
}

// ── Tests ─────────────────────────────────────────────────

test "create and validate session" {
    var rng = Random.simRandom(0x800);
    var store = SessionStore{};
    const sid = store.createSession(&rng);

    try std.testing.expect(store.validateSession(&sid));
    try std.testing.expect(!store.validateSession("not-a-valid-sid-at-all-too-short"));
    try std.testing.expect(!store.validateSession("xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"));
}

test "remove session invalidates it" {
    var rng = Random.simRandom(0x801);
    var store = SessionStore{};
    const sid = store.createSession(&rng);

    try std.testing.expect(store.validateSession(&sid));
    store.removeSession(&sid);
    try std.testing.expect(!store.validateSession(&sid));
}

test "expired session is rejected" {
    var rng = Random.simRandom(0x802);
    var store = SessionStore{ .session_timeout_secs = 0 };
    const sid = store.createSession(&rng);

    // With 0 timeout, any session created in the past is expired
    // Force expiry by setting last_active to the past
    for (&store.sessions) |*slot| {
        if (slot.*) |*session| {
            session.last_active -= 1;
        }
    }
    try std.testing.expect(!store.validateSession(&sid));
}

test "max sessions evicts oldest" {
    var rng = Random.simRandom(0x803);
    var store = SessionStore{};
    const now = @import("time_compat").timestamp();

    // Fill all slots
    var sids: [SessionStore.max_sessions][SessionStore.sid_len]u8 = undefined;
    for (0..SessionStore.max_sessions) |i| {
        sids[i] = store.createSession(&rng);
        // Stagger timestamps so oldest is deterministic, but anchor them
        // to "now" — `validateSession` rejects anything older than
        // `session_timeout_secs` (default 1h) relative to current time.
        // Using raw indices 0..9 (as the original test did) put every
        // session ~50 years in the past and they all came back expired.
        for (&store.sessions) |*slot| {
            if (slot.*) |*session| {
                if (std.mem.eql(u8, &session.sid, &sids[i])) {
                    session.last_active = now - @as(i64, @intCast(SessionStore.max_sessions - i));
                }
            }
        }
    }

    // Create one more -- should evict the oldest (index 0)
    const new_sid = store.createSession(&rng);
    try std.testing.expect(store.validateSession(&new_sid));
    try std.testing.expect(!store.validateSession(&sids[0]));
    // Most recent should still be valid
    try std.testing.expect(store.validateSession(&sids[SessionStore.max_sessions - 1]));
}

test "extract SID from headers" {
    const headers = "Host: localhost\r\nCookie: SID=abcdef0123456789abcdef0123456789\r\nAccept: */*\r\n\r\n";
    const sid = extractSidFromHeaders(headers);
    try std.testing.expect(sid != null);
    try std.testing.expectEqualStrings("abcdef0123456789abcdef0123456789", sid.?);
}

test "extract SID from cookie with multiple values" {
    const headers = "Cookie: other=123; SID=abcdef0123456789abcdef0123456789; foo=bar\r\n\r\n";
    const sid = extractSidFromHeaders(headers);
    try std.testing.expect(sid != null);
    try std.testing.expectEqualStrings("abcdef0123456789abcdef0123456789", sid.?);
}

test "RPC parser extracts SID from semicolon-delimited cookies without spaces" {
    const headers = "Cookie: other=123;SID=abcdef0123456789abcdef0123456789;foo=bar\r\n\r\n";
    const sid = extractSidFromHeaders(headers);
    try std.testing.expect(sid != null);
    try std.testing.expectEqualStrings("abcdef0123456789abcdef0123456789", sid.?);
}

test "no cookie header returns null" {
    const headers = "Host: localhost\r\nAccept: */*\r\n\r\n";
    try std.testing.expect(extractSidFromHeaders(headers) == null);
}

test "active count tracks sessions" {
    var rng = Random.simRandom(0x804);
    var store = SessionStore{};
    try std.testing.expectEqual(@as(usize, 0), store.activeCount());

    _ = store.createSession(&rng);
    try std.testing.expectEqual(@as(usize, 1), store.activeCount());

    const sid2 = store.createSession(&rng);
    try std.testing.expectEqual(@as(usize, 2), store.activeCount());

    store.removeSession(&sid2);
    try std.testing.expectEqual(@as(usize, 1), store.activeCount());
}

// ── Additional session store tests ───────────────────────

test "validate session with wrong length returns false" {
    var rng = Random.simRandom(0x805);
    var store = SessionStore{};
    _ = store.createSession(&rng);

    // Too short
    try std.testing.expect(!store.validateSession("abc"));
    // Too long
    try std.testing.expect(!store.validateSession(&@as([33]u8, @splat('a'))));
    // Empty
    try std.testing.expect(!store.validateSession(""));
    // Exactly 32 but wrong content
    try std.testing.expect(!store.validateSession("00000000000000000000000000000000"));
}

test "remove session with wrong length is no-op" {
    var rng = Random.simRandom(0x806);
    var store = SessionStore{};
    const sid = store.createSession(&rng);

    // Removing with wrong length should not affect the valid session
    store.removeSession("short");
    store.removeSession(&@as([33]u8, @splat('a')));
    store.removeSession("");

    // Original session should still be valid
    try std.testing.expect(store.validateSession(&sid));
}

test "remove nonexistent session is no-op" {
    var rng = Random.simRandom(0x807);
    var store = SessionStore{};
    const sid = store.createSession(&rng);

    // Remove a session that doesn't exist (correct length but wrong content)
    store.removeSession("zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz");

    // Original session should still be valid
    try std.testing.expect(store.validateSession(&sid));
    try std.testing.expectEqual(@as(usize, 1), store.activeCount());
}

test "created session IDs are unique" {
    var rng = Random.simRandom(0x808);
    var store = SessionStore{};
    const sid1 = store.createSession(&rng);
    const sid2 = store.createSession(&rng);
    const sid3 = store.createSession(&rng);

    try std.testing.expect(!std.mem.eql(u8, &sid1, &sid2));
    try std.testing.expect(!std.mem.eql(u8, &sid2, &sid3));
    try std.testing.expect(!std.mem.eql(u8, &sid1, &sid3));
}

test "session IDs are 32-char hex strings" {
    var rng = Random.simRandom(0x809);
    var store = SessionStore{};
    const sid = store.createSession(&rng);
    const hex_chars = "0123456789abcdef";

    for (sid) |c| {
        try std.testing.expect(std.mem.indexOfScalar(u8, hex_chars, c) != null);
    }
}

test "session IDs are byte-deterministic under SimRandom" {
    var r1 = Random.simRandom(0x80a);
    var r2 = Random.simRandom(0x80a);
    var s1 = SessionStore{};
    var s2 = SessionStore{};
    const sid1 = s1.createSession(&r1);
    const sid2 = s2.createSession(&r2);
    try std.testing.expectEqualSlices(u8, &sid1, &sid2);
}

test "active count excludes expired sessions" {
    var rng = Random.simRandom(0x80b);
    var store = SessionStore{ .session_timeout_secs = 0 };
    const sid = store.createSession(&rng);

    // Force session into the past
    for (&store.sessions) |*slot| {
        if (slot.*) |*session| {
            if (std.mem.eql(u8, &session.sid, &sid)) {
                session.last_active -= 1;
            }
        }
    }

    try std.testing.expectEqual(@as(usize, 0), store.activeCount());
}

test "validate refreshes last_active timestamp" {
    var rng = Random.simRandom(0x80c);
    var store = SessionStore{ .session_timeout_secs = 100 };
    const sid = store.createSession(&rng);

    // Manually set last_active to something old but not expired
    for (&store.sessions) |*slot| {
        if (slot.*) |*session| {
            if (std.mem.eql(u8, &session.sid, &sid)) {
                session.last_active = @import("time_compat").timestamp() - 50;
            }
        }
    }

    // Validate should refresh the timestamp
    try std.testing.expect(store.validateSession(&sid));

    // Check that last_active was updated to approximately now
    for (store.sessions) |slot| {
        if (slot) |session| {
            if (std.mem.eql(u8, &session.sid, &sid)) {
                const now = @import("time_compat").timestamp();
                try std.testing.expect(now - session.last_active < 5);
            }
        }
    }
}

test "max sessions eviction picks oldest by last_active" {
    var rng = Random.simRandom(0x80d);
    var store = SessionStore{};

    // Fill all slots and stagger timestamps
    for (0..SessionStore.max_sessions) |i| {
        _ = store.createSession(&rng);
        // Set last_active so slot 0 is oldest (timestamp 0), slot 1 is 1, etc.
        store.sessions[i].?.last_active = @intCast(i);
    }

    // All slots full. Creating another session should evict the slot with
    // last_active=0 (the oldest).
    const old_sid_0 = store.sessions[0].?.sid;
    const new_sid = store.createSession(&rng);

    // The old session at slot 0 should be gone
    try std.testing.expect(!store.validateSession(&old_sid_0));
    // The new session should be valid
    try std.testing.expect(store.validateSession(&new_sid));
}

// ── Additional header extraction tests ───────────────────

test "extractSidFromHeaders handles missing SID in cookie" {
    const headers = "Cookie: other=abc123\r\n\r\n";
    try std.testing.expect(extractSidFromHeaders(headers) == null);
}

test "extractSidFromHeaders handles empty cookie value" {
    const headers = "Cookie: \r\n\r\n";
    try std.testing.expect(extractSidFromHeaders(headers) == null);
}

test "extractSidFromHeaders handles cookie header with SID at end" {
    const headers = "Host: localhost\r\nCookie: foo=bar; SID=abcdef0123456789abcdef0123456789\r\n\r\n";
    const sid = extractSidFromHeaders(headers);
    try std.testing.expect(sid != null);
    try std.testing.expectEqualStrings("abcdef0123456789abcdef0123456789", sid.?);
}

test "extractSidFromHeaders is case sensitive for Cookie header name" {
    // The implementation checks for "Cookie:" specifically
    const headers = "COOKIE: SID=abcdef0123456789abcdef0123456789\r\n\r\n";
    // Should still match because extractSidFromHeaders uses eqlIgnoreCase
    const sid = extractSidFromHeaders(headers);
    try std.testing.expect(sid != null);
    try std.testing.expectEqualStrings("abcdef0123456789abcdef0123456789", sid.?);
}

test "extractSidFromHeaders handles cookie lowercase" {
    const headers = "cookie: SID=abcdef0123456789abcdef0123456789\r\n\r\n";
    const sid = extractSidFromHeaders(headers);
    try std.testing.expect(sid != null);
    try std.testing.expectEqualStrings("abcdef0123456789abcdef0123456789", sid.?);
}

test "extractSidFromHeaders ignores non-cookie headers" {
    const headers = "X-SID: fake\r\nAuthorization: SID=fake\r\n\r\n";
    try std.testing.expect(extractSidFromHeaders(headers) == null);
}

test "extractSidFromHeaders handles multiple headers before cookie" {
    const headers = "Host: localhost:8080\r\nAccept: */*\r\nUser-Agent: test\r\nCookie: SID=abcdef0123456789abcdef0123456789\r\nConnection: keep-alive\r\n\r\n";
    const sid = extractSidFromHeaders(headers);
    try std.testing.expect(sid != null);
    try std.testing.expectEqualStrings("abcdef0123456789abcdef0123456789", sid.?);
}
