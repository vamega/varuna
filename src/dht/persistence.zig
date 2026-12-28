const std = @import("std");
const sqlite = @import("../storage/sqlite3.zig");
const node_id = @import("node_id.zig");
const net = @import("net_compat");
const posix = @import("posix_compat");
const NodeId = node_id.NodeId;
const NodeInfo = node_id.NodeInfo;

/// DHT routing table persistence using SQLite.
/// Runs on the existing SQLite background thread -- never on the event loop.
pub const DhtPersistence = struct {
    db: *sqlite.Db,
    save_node_stmt: ?*sqlite.Stmt = null,
    load_nodes_stmt: ?*sqlite.Stmt = null,
    save_config_stmt: ?*sqlite.Stmt = null,
    load_config_stmt: ?*sqlite.Stmt = null,

    /// Initialize DHT tables in an existing SQLite database.
    pub fn init(db: *sqlite.Db) !DhtPersistence {
        // Create DHT tables
        if (sqlite.sqlite3_exec(
            db,
            "CREATE TABLE IF NOT EXISTS dht_config (" ++
                "key TEXT PRIMARY KEY, " ++
                "value BLOB NOT NULL" ++
                ")",
            null,
            null,
            null,
        ) != sqlite.SQLITE_OK) {
            return error.SqliteSchemaFailed;
        }

        if (sqlite.sqlite3_exec(
            db,
            "CREATE TABLE IF NOT EXISTS dht_nodes (" ++
                "node_id BLOB NOT NULL, " ++
                "ip TEXT NOT NULL, " ++
                "port INTEGER NOT NULL, " ++
                "last_seen INTEGER NOT NULL, " ++
                "PRIMARY KEY (node_id)" ++
                ")",
            null,
            null,
            null,
        ) != sqlite.SQLITE_OK) {
            return error.SqliteSchemaFailed;
        }

        // Prepare statements
        var save_node_stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(
            db,
            "INSERT OR REPLACE INTO dht_nodes (node_id, ip, port, last_seen) VALUES (?1, ?2, ?3, ?4)",
            -1,
            &save_node_stmt,
            null,
        ) != sqlite.SQLITE_OK) {
            return error.SqlitePrepareFailed;
        }

        var load_nodes_stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(
            db,
            "SELECT node_id, ip, port, last_seen FROM dht_nodes ORDER BY last_seen DESC LIMIT 300",
            -1,
            &load_nodes_stmt,
            null,
        ) != sqlite.SQLITE_OK) {
            _ = sqlite.sqlite3_finalize(save_node_stmt.?);
            return error.SqlitePrepareFailed;
        }

        var save_config_stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(
            db,
            "INSERT OR REPLACE INTO dht_config (key, value) VALUES (?1, ?2)",
            -1,
            &save_config_stmt,
            null,
        ) != sqlite.SQLITE_OK) {
            _ = sqlite.sqlite3_finalize(save_node_stmt.?);
            _ = sqlite.sqlite3_finalize(load_nodes_stmt.?);
            return error.SqlitePrepareFailed;
        }

        var load_config_stmt: ?*sqlite.Stmt = null;
        if (sqlite.sqlite3_prepare_v2(
            db,
            "SELECT value FROM dht_config WHERE key = ?1",
            -1,
            &load_config_stmt,
            null,
        ) != sqlite.SQLITE_OK) {
            _ = sqlite.sqlite3_finalize(save_node_stmt.?);
            _ = sqlite.sqlite3_finalize(load_nodes_stmt.?);
            _ = sqlite.sqlite3_finalize(save_config_stmt.?);
            return error.SqlitePrepareFailed;
        }

        return .{
            .db = db,
            .save_node_stmt = save_node_stmt,
            .load_nodes_stmt = load_nodes_stmt,
            .save_config_stmt = save_config_stmt,
            .load_config_stmt = load_config_stmt,
        };
    }

    pub fn deinit(self: *DhtPersistence) void {
        if (self.save_node_stmt) |s| _ = sqlite.sqlite3_finalize(s);
        if (self.load_nodes_stmt) |s| _ = sqlite.sqlite3_finalize(s);
        if (self.save_config_stmt) |s| _ = sqlite.sqlite3_finalize(s);
        if (self.load_config_stmt) |s| _ = sqlite.sqlite3_finalize(s);
    }

    pub fn lastErrorMessage(self: *const DhtPersistence) []const u8 {
        return std.mem.span(sqlite.sqlite3_errmsg(self.db));
    }

    /// Save the node ID to the config table.
    pub fn saveNodeId(self: *DhtPersistence, id: NodeId) !void {
        const stmt = self.save_config_stmt orelse return error.SqlitePrepareFailed;
        if (sqlite.sqlite3_reset(stmt) != sqlite.SQLITE_OK) return error.SqliteResetFailed;
        errdefer _ = sqlite.sqlite3_reset(stmt);

        if (sqlite.sqlite3_bind_text(stmt, 1, "node_id", 7, sqlite.SQLITE_TRANSIENT) != sqlite.SQLITE_OK) {
            return error.SqliteBindFailed;
        }
        if (sqlite.sqlite3_bind_blob(stmt, 2, &id, 20, sqlite.SQLITE_TRANSIENT) != sqlite.SQLITE_OK) {
            return error.SqliteBindFailed;
        }
        if (sqlite.sqlite3_step(stmt) != sqlite.SQLITE_DONE) {
            return error.SqliteInsertFailed;
        }
        if (sqlite.sqlite3_reset(stmt) != sqlite.SQLITE_OK) return error.SqliteResetFailed;
    }

    /// Load the node ID from the config table.
    /// Returns null if not found (first run).
    pub fn loadNodeId(self: *DhtPersistence) !?NodeId {
        const stmt = self.load_config_stmt orelse return error.SqlitePrepareFailed;
        if (sqlite.sqlite3_reset(stmt) != sqlite.SQLITE_OK) return error.SqliteResetFailed;
        defer _ = sqlite.sqlite3_reset(stmt);

        if (sqlite.sqlite3_bind_text(stmt, 1, "node_id", 7, sqlite.SQLITE_TRANSIENT) != sqlite.SQLITE_OK) {
            return error.SqliteBindFailed;
        }

        if (sqlite.sqlite3_step(stmt) != sqlite.SQLITE_ROW) {
            return null;
        }

        const blob = sqlite.sqlite3_column_blob(stmt, 0);
        const blob_len = sqlite.sqlite3_column_bytes(stmt, 0);
        if (blob == null or blob_len != 20) return null;

        var id: NodeId = undefined;
        const src: [*]const u8 = @ptrCast(blob.?);
        @memcpy(&id, src[0..20]);
        return id;
    }

    /// Save routing table nodes to the database.
    /// Called on graceful shutdown and periodically (~30 minutes).
    pub fn saveNodes(self: *DhtPersistence, nodes: []const NodeInfo) !void {
        const stmt = self.save_node_stmt orelse return error.SqlitePrepareFailed;

        // Use a transaction for batch insert
        if (sqlite.sqlite3_exec(self.db, "BEGIN", null, null, null) != sqlite.SQLITE_OK) {
            return error.SqliteTransactionFailed;
        }
        var in_transaction = true;
        errdefer {
            if (in_transaction) _ = sqlite.sqlite3_exec(self.db, "ROLLBACK", null, null, null);
        }

        // Clear old nodes first
        if (sqlite.sqlite3_exec(self.db, "DELETE FROM dht_nodes", null, null, null) != sqlite.SQLITE_OK) {
            return error.SqliteDeleteFailed;
        }

        for (nodes) |node| {
            if (sqlite.sqlite3_reset(stmt) != sqlite.SQLITE_OK) return error.SqliteResetFailed;
            if (sqlite.sqlite3_bind_blob(stmt, 1, &node.id, 20, sqlite.SQLITE_TRANSIENT) != sqlite.SQLITE_OK) {
                return error.SqliteBindFailed;
            }

            // Format IP address as text
            var ip_buf: [46]u8 = undefined; // max IPv6 length
            const ip_str = formatAddress(node.address, &ip_buf) orelse continue;
            if (sqlite.sqlite3_bind_text(
                stmt,
                2,
                ip_str.ptr,
                @intCast(ip_str.len),
                sqlite.SQLITE_TRANSIENT,
            ) != sqlite.SQLITE_OK) return error.SqliteBindFailed;

            const port = node.address.getPort();
            if (sqlite.sqlite3_bind_int(stmt, 3, @intCast(port)) != sqlite.SQLITE_OK) return error.SqliteBindFailed;
            if (sqlite.sqlite3_bind_int64(stmt, 4, node.last_seen) != sqlite.SQLITE_OK) return error.SqliteBindFailed;

            if (sqlite.sqlite3_step(stmt) != sqlite.SQLITE_DONE) {
                _ = sqlite.sqlite3_reset(stmt);
                return error.SqliteInsertFailed;
            }
            if (sqlite.sqlite3_reset(stmt) != sqlite.SQLITE_OK) return error.SqliteResetFailed;
        }

        if (sqlite.sqlite3_exec(self.db, "COMMIT", null, null, null) != sqlite.SQLITE_OK) {
            return error.SqliteCommitFailed;
        }
        in_transaction = false;
    }

    /// Load persisted routing table nodes.
    pub fn loadNodes(self: *DhtPersistence, allocator: std.mem.Allocator) ![]NodeInfo {
        const stmt = self.load_nodes_stmt orelse return error.SqlitePrepareFailed;
        if (sqlite.sqlite3_reset(stmt) != sqlite.SQLITE_OK) return error.SqliteResetFailed;
        defer _ = sqlite.sqlite3_reset(stmt);

        var nodes = std.ArrayList(NodeInfo).empty;
        errdefer nodes.deinit(allocator);

        while (sqlite.sqlite3_step(stmt) == sqlite.SQLITE_ROW) {
            const id_blob = sqlite.sqlite3_column_blob(stmt, 0);
            const id_len = sqlite.sqlite3_column_bytes(stmt, 0);
            if (id_blob == null or id_len != 20) continue;

            var id: NodeId = undefined;
            const src: [*]const u8 = @ptrCast(id_blob.?);
            @memcpy(&id, src[0..20]);

            const ip_text = sqlite.sqlite3_column_text(stmt, 1);
            if (ip_text == null) continue;
            // A damaged database may have any number here.
            const port = std.math.cast(u16, sqlite.sqlite3_column_int64(stmt, 2)) orelse continue;
            if (port == 0) continue;
            const last_seen = sqlite.sqlite3_column_int64(stmt, 3);

            // Parse IP address
            const addr = net.Address.resolveIp(std.mem.span(ip_text.?), port) catch continue;

            try nodes.append(allocator, .{
                .id = id,
                .address = addr,
                .last_seen = last_seen,
                .ever_responded = true, // persisted nodes were good at save time
            });
        }

        return nodes.toOwnedSlice(allocator);
    }
};

fn formatAddress(addr: net.Address, buf: *[46]u8) ?[]const u8 {
    return switch (addr.any.family) {
        posix.AF.INET => blk: {
            const ip4 = @as(*const posix.sockaddr.in, @ptrCast(@alignCast(&addr.any)));
            const bytes = std.mem.asBytes(&ip4.addr);
            break :blk std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{
                bytes[0], bytes[1], bytes[2], bytes[3],
            }) catch null;
        },
        posix.AF.INET6 => blk: {
            const ip6 = @as(*const posix.sockaddr.in6, @ptrCast(@alignCast(&addr.any)));
            // `Ip6Address.format` wraps the address in brackets and appends
            // the port (e.g. "[2001:db8::]:0"), but `loadNodes` parses with
            // `Ip6Address.parse`, which rejects the brackets and the `:0`.
            // Format the bare canonical address through `Unresolved`, which
            // writes a plain compressed IPv6 string ("2001:db8::") that
            // `parse` accepts back, matching IPv4's bare dotted-quad format.
            const bare: std.Io.net.Ip6Address.Unresolved = .{
                .bytes = ip6.addr,
                .interface_name = null,
            };
            break :blk std.fmt.bufPrint(buf, "{f}", .{bare}) catch null;
        },
        else => null,
    };
}

test "DhtPersistence format address" {
    var buf: [46]u8 = undefined;
    const addr = net.Address.initIp4(.{ 192, 168, 1, 100 }, 6881);
    const result = formatAddress(addr, &buf);
    try std.testing.expect(result != null);
    try std.testing.expectEqualStrings("192.168.1.100", result.?);
}

test "DhtPersistence format IPv6 address" {
    var buf: [46]u8 = undefined;
    const addr = net.Address.initIp6(.{ 0x20, 0x01, 0x0d, 0xb8 } ++ (@as([12]u8, @splat(0))), 6881, 0, 0);
    const result = formatAddress(addr, &buf);
    try std.testing.expect(result != null);
    // Bare canonical form: no brackets, no appended `:port`.
    try std.testing.expectEqualStrings("2001:db8::", result.?);
}

test "DhtPersistence IPv6 addresses survive a save and load" {
    var db: ?*sqlite.Db = null;
    try std.testing.expectEqual(
        sqlite.SQLITE_OK,
        sqlite.sqlite3_open_v2(
            ":memory:",
            &db,
            sqlite.SQLITE_OPEN_READWRITE | sqlite.SQLITE_OPEN_CREATE | sqlite.SQLITE_OPEN_FULLMUTEX,
            null,
        ),
    );
    defer _ = sqlite.sqlite3_close(db.?);

    var persistence = try DhtPersistence.init(db.?);
    defer persistence.deinit();

    // A compressed form, a full form, and a form with trailing zero groups.
    const compressed: NodeId = @splat(1);
    const full: NodeId = @splat(2);
    const trailing: NodeId = @splat(3);
    const nodes = [_]NodeInfo{
        .{
            .id = compressed,
            .address = net.Address.initIp6(.{ 0x20, 0x01, 0x0d, 0xb8 } ++ (@as([12]u8, @splat(0))), 6881, 0, 0),
            .last_seen = 42,
            .ever_responded = true,
        },
        .{
            .id = full,
            // 2001:db8:0:1:2:3:4:5 in full form (no zero run to compress).
            .address = net.Address.initIp6(.{ 0x20, 0x01, 0x0d, 0xb8, 0x00, 0x00, 0x00, 0x01, 0x00, 0x02, 0x00, 0x03, 0x00, 0x04, 0x00, 0x05 }, 61680, 0, 0),
            .last_seen = 43,
            .ever_responded = true,
        },
        .{
            .id = trailing,
            // ::1 with the port in the last address byte group slot.
            .address = net.Address.initIp6(@as([15]u8, @splat(0)) ++ .{1}, 65535, 0, 0),
            .last_seen = 44,
            .ever_responded = true,
        },
    };

    try persistence.saveNodes(&nodes);
    const loaded = try persistence.loadNodes(std.testing.allocator);
    defer std.testing.allocator.free(loaded);
    try std.testing.expectEqual(@as(usize, 3), loaded.len);

    for (loaded) |node| {
        const expected = switch (node.id[0]) {
            1 => nodes[0].address,
            2 => nodes[1].address,
            3 => nodes[2].address,
            else => return error.TestUnexpectedResult,
        };
        // The address bytes and the port both survive the round-trip.
        try std.testing.expect(net.Address.eql(node.address, expected));
        try std.testing.expectEqual(expected.getPort(), node.address.getPort());
    }
}

test "DHT persistence saves nodes before node ID on shutdown" {
    var db: ?*sqlite.Db = null;
    try std.testing.expectEqual(
        sqlite.SQLITE_OK,
        sqlite.sqlite3_open_v2(
            ":memory:",
            &db,
            sqlite.SQLITE_OPEN_READWRITE | sqlite.SQLITE_OPEN_CREATE | sqlite.SQLITE_OPEN_FULLMUTEX,
            null,
        ),
    );
    defer _ = sqlite.sqlite3_close(db.?);

    var persistence = try DhtPersistence.init(db.?);
    defer persistence.deinit();

    var persisted_id: NodeId = @splat(0);
    persisted_id[19] = 1;
    const nodes = [_]NodeInfo{.{
        .id = persisted_id,
        .address = net.Address.initIp4(.{ 127, 0, 0, 1 }, 6881),
        .last_seen = 42,
        .ever_responded = true,
    }};

    try persistence.saveNodes(&nodes);

    var own_id: NodeId = @splat(9);
    try persistence.saveNodeId(own_id);

    const loaded_id = try persistence.loadNodeId();
    try std.testing.expect(loaded_id != null);
    try std.testing.expectEqualSlices(u8, &own_id, &loaded_id.?);

    const loaded_nodes = try persistence.loadNodes(std.testing.allocator);
    defer std.testing.allocator.free(loaded_nodes);
    try std.testing.expectEqual(@as(usize, 1), loaded_nodes.len);
    try std.testing.expectEqualSlices(u8, &persisted_id, &loaded_nodes[0].id);
    try std.testing.expectEqual(@as(u16, 6881), loaded_nodes[0].address.getPort());
}

test "DHT persistence saves after loading existing state" {
    var db: ?*sqlite.Db = null;
    try std.testing.expectEqual(
        sqlite.SQLITE_OK,
        sqlite.sqlite3_open_v2(
            ":memory:",
            &db,
            sqlite.SQLITE_OPEN_READWRITE | sqlite.SQLITE_OPEN_CREATE | sqlite.SQLITE_OPEN_FULLMUTEX,
            null,
        ),
    );
    defer _ = sqlite.sqlite3_close(db.?);

    const first_id: NodeId = @splat(1);
    var second_id: NodeId = @splat(2);
    const own_id: NodeId = @splat(3);
    const first_nodes = [_]NodeInfo{.{
        .id = first_id,
        .address = net.Address.initIp4(.{ 127, 0, 0, 1 }, 6881),
        .last_seen = 42,
        .ever_responded = true,
    }};
    const second_nodes = [_]NodeInfo{.{
        .id = second_id,
        .address = net.Address.initIp4(.{ 127, 0, 0, 2 }, 6882),
        .last_seen = 43,
        .ever_responded = true,
    }};

    {
        var seed = try DhtPersistence.init(db.?);
        defer seed.deinit();
        try seed.saveNodeId(own_id);
        try seed.saveNodes(&first_nodes);
    }

    var persistence = try DhtPersistence.init(db.?);
    defer persistence.deinit();

    try std.testing.expect((try persistence.loadNodeId()) != null);
    const loaded_nodes = try persistence.loadNodes(std.testing.allocator);
    defer std.testing.allocator.free(loaded_nodes);
    try std.testing.expectEqual(@as(usize, 1), loaded_nodes.len);

    try persistence.saveNodes(&second_nodes);
    try persistence.saveNodeId(own_id);

    const reloaded_nodes = try persistence.loadNodes(std.testing.allocator);
    defer std.testing.allocator.free(reloaded_nodes);
    try std.testing.expectEqual(@as(usize, 1), reloaded_nodes.len);
    try std.testing.expectEqualSlices(u8, &second_id, &reloaded_nodes[0].id);
    try std.testing.expectEqual(@as(u16, 6882), reloaded_nodes[0].address.getPort());
}

test "damaged DHT nodes in the database do not stop the daemon" {
    const DhtEngine = @import("dht.zig").DhtEngine;
    const Random = @import("../runtime/random.zig").Random;
    const allocator = std.testing.allocator;
    var db: ?*sqlite.Db = null;
    try std.testing.expectEqual(sqlite.SQLITE_OK, sqlite.sqlite3_open_v2(
        ":memory:",
        &db,
        sqlite.SQLITE_OPEN_READWRITE | sqlite.SQLITE_OPEN_CREATE | sqlite.SQLITE_OPEN_FULLMUTEX,
        null,
    ));
    defer _ = sqlite.sqlite3_close(db.?);
    var persistence = try DhtPersistence.init(db.?);
    defer persistence.deinit();
    // The last port is 6881 in its low 32 bits.
    try std.testing.expectEqual(sqlite.SQLITE_OK, sqlite.sqlite3_exec(db.?,
        \\INSERT INTO dht_nodes VALUES
        \\(x'0100000000000000000000000000000000000000', '10.0.0.1', 6881, 999900),
        \\(x'0200000000000000000000000000000000000000', '10.0.0.2', 70000, 999000),
        \\(x'0300000000000000000000000000000000000000', '10.0.0.3', -1, 999000),
        \\(x'0400000000000000000000000000000000000000', '10.0.0.4', 0, 999000),
        \\(x'0500000000000000000000000000000000000000', '10.0.0.5', 4294974177, 999000),
        \\(x'0600000000000000000000000000000000000000', '10.0.0.6', 6881, -9223372036854775808),
        \\(x'0700000000000000000000000000000000000000', '10.0.0.7', 6881, 9223372036854775807)
    , null, null, null));

    const nodes = try persistence.loadNodes(allocator);
    defer allocator.free(nodes);
    try std.testing.expectEqual(3, nodes.len);
    for (nodes) |node| {
        try std.testing.expect(std.mem.findScalar(u8, &.{ 1, 6, 7 }, node.id[0]) != null);
        try std.testing.expectEqual(6881, node.address.getPort());
    }

    var random = Random.simRandom(0x34);
    const engine = try DhtEngine.create(allocator, &random, @splat(0));
    defer allocator.destroy(engine);
    defer engine.deinit();
    engine.clock = .simAtSecs(1_000_000);
    engine.loadPersistedNodes(nodes);
    try std.testing.expectEqual(3, engine.nodeCount());
    // Only the first one was seen lately.
    try std.testing.expectEqual(1, engine.table.goodNodeCount(engine.clock.now()));
    for (0..3) |_| {
        engine.tick(engine.clock.now());
        engine.clock.advance(5);
    }
}
