const std = @import("std");
const Clock = @import("../runtime/clock.zig").Clock;
const server = @import("server.zig");
const auth = @import("auth.zig");
const params_mod = @import("params.zig");
const Params = params_mod.Params;
const sync_mod = @import("sync.zig");
const json_response = @import("json_body.zig");
const compat = @import("compat.zig");
const mse = @import("../crypto/mse.zig");
const session_manager_mod = @import("../daemon/session_manager.zig");
const TorrentSession = @import("../daemon/torrent_session.zig");
const backend = @import("../io/backend.zig");
const metainfo_mod = @import("../torrent/metainfo.zig");
const BanList = @import("../net/ban_list.zig").BanList;
const net = @import("net_compat");
const isValidCategoryName = @import("../daemon/categories.zig").isValidName;
const ipfilter_parser = @import("../net/ipfilter_parser.zig");

/// The qBittorrent release whose API this follows, as `zig build test-api-compat`
/// checks. Clients choose the names of requests by these. See DECISIONS.md.
const app_version = "v5.1.4";
const webapi_version = "2.11.4";

/// API handler that routes requests to the appropriate endpoint.
/// Holds a reference to the SessionManager for state access.
pub fn ApiHandlerOf(comptime IO: type) type {
    return struct {
        const Self = @This();
        const SessionManager = session_manager_mod.SessionManagerOf(IO);

        session_manager: *SessionManager,
        session_store: auth.SessionStore = .{},
        sync_state: sync_mod.SyncState,
        peer_sync_state: sync_mod.PeerSyncState,
        api_username: []const u8 = "admin",
        api_password: []const u8 = "adminadmin",

        /// Standard CORS headers attached to every API response.
        const cors_headers = "Access-Control-Allow-Origin: *\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\nAccess-Control-Allow-Headers: Content-Type, Authorization\r\n";

        /// Wrap a response with CORS headers.
        fn withCors(resp: server.Response) server.Response {
            var r = resp;
            if (r.extra_headers == null) {
                r.extra_headers = cors_headers;
            }
            return r;
        }

        pub fn handle(self: *Self, allocator: std.mem.Allocator, request_arg: server.Request) server.Response {
            var request = request_arg;
            var owned_path: ?[]u8 = null;
            defer if (owned_path) |path| allocator.free(path);
            var owned_body: ?[]u8 = null;
            defer if (owned_body) |body| allocator.free(body);

            if (request.path.len > 0) {
                owned_path = allocator.dupe(u8, request.path) catch
                    return withCors(.{ .status = 500, .body = "{\"error\":\"internal\"}" });
                request.path = owned_path.?;
            }
            if (request.body.len > 0) {
                owned_body = allocator.dupe(u8, request.body) catch
                    return withCors(.{ .status = 500, .body = "{\"error\":\"internal\"}" });
                request.body = owned_body.?;
            }
            const query_start = std.mem.indexOfScalar(u8, request.path, '?') orelse request.path.len;
            const route_path = request.path[0..query_start];

            // CORS preflight
            if (std.mem.eql(u8, request.method, "OPTIONS")) {
                return .{
                    .status = 200,
                    .content_type = "text/plain",
                    .body = "",
                    .extra_headers = cors_headers,
                };
            }

            if (std.mem.eql(u8, route_path, "/api/v2/auth/logout")) {
                return withCors(self.handleLogout(request.cookie_sid));
            }

            // Everything but the log-in needs a valid session. Check it before
            // the parameters are parsed, so that strangers do not reach the parsers.
            const is_login = std.mem.eql(u8, route_path, "/api/v2/auth/login") and std.mem.eql(u8, request.method, "POST");
            if (!is_login) {
                const sid = request.cookie_sid orelse
                    return withCors(.{ .status = 403, .body = "Forbidden" });
                if (!self.session_store.validateSession(sid)) {
                    return withCors(.{ .status = 403, .body = "Forbidden" });
                }
            }

            var params_storage = Params.parse(allocator, request) catch |err| return withCors(switch (err) {
                error.OutOfMemory => .{ .status = 500, .body = "{\"error\":\"internal\"}" },
                error.MalformedMultipart => .{ .status = 400, .body = "{\"error\":\"malformed multipart body\"}" },
            });
            defer params_storage.deinit();
            const params = &params_storage;

            if (is_login) return self.handleLogin(allocator, params);

            if (std.mem.eql(u8, route_path, "/api/v2/app/webapiVersion")) {
                return withCors(.{ .body = webapi_version, .content_type = "text/plain" });
            }

            if (std.mem.eql(u8, route_path, "/api/v2/app/version")) {
                return withCors(.{ .body = app_version, .content_type = "text/plain" });
            }

            if (std.mem.eql(u8, route_path, "/api/v2/app/buildInfo")) {
                return withCors(json_response.response(allocator, 200, BuildInfoResponse{}));
            }

            if (std.mem.eql(u8, route_path, "/api/v2/app/preferences")) {
                return withCors(self.handlePreferences(allocator));
            }

            if (std.mem.eql(u8, route_path, "/api/v2/app/setPreferences") and std.mem.eql(u8, request.method, "POST")) {
                return withCors(self.handleSetPreferences(allocator, params));
            }

            if (std.mem.eql(u8, route_path, "/api/v2/app/defaultSavePath")) {
                return withCors(self.handleDefaultSavePath());
            }

            if (std.mem.startsWith(u8, route_path, "/api/v2/app/shutdown") and std.mem.eql(u8, request.method, "POST")) {
                return withCors(self.handleShutdown(params));
            }

            if (std.mem.eql(u8, route_path, "/api/v2/transfer/info")) {
                return withCors(self.handleTransferInfo(allocator));
            }

            if (std.mem.eql(u8, route_path, "/api/v2/transfer/speedLimitsMode")) {
                return withCors(self.handleSpeedLimitsMode(allocator));
            }

            if (std.mem.eql(u8, route_path, "/api/v2/transfer/toggleSpeedLimitsMode") and std.mem.eql(u8, request.method, "POST")) {
                return withCors(self.handleToggleSpeedLimitsMode());
            }

            if (std.mem.eql(u8, route_path, "/api/v2/transfer/downloadLimit")) {
                return withCors(self.handleGlobalDlLimit(allocator));
            }

            if (std.mem.eql(u8, route_path, "/api/v2/transfer/uploadLimit")) {
                return withCors(self.handleGlobalUlLimit(allocator));
            }

            if (std.mem.eql(u8, route_path, "/api/v2/transfer/setDownloadLimit") and std.mem.eql(u8, request.method, "POST")) {
                return withCors(self.handleSetGlobalDlLimit(params));
            }

            if (std.mem.eql(u8, route_path, "/api/v2/transfer/setUploadLimit") and std.mem.eql(u8, request.method, "POST")) {
                return withCors(self.handleSetGlobalUlLimit(params));
            }

            // ── Ban management endpoints ──────────────────────────
            if (std.mem.eql(u8, route_path, "/api/v2/transfer/banPeers") and std.mem.eql(u8, request.method, "POST")) {
                return withCors(self.handleBanPeers(params));
            }

            if (std.mem.eql(u8, route_path, "/api/v2/transfer/unbanPeers") and std.mem.eql(u8, request.method, "POST")) {
                return withCors(self.handleUnbanPeers(allocator, params));
            }

            if (std.mem.eql(u8, route_path, "/api/v2/transfer/bannedPeers")) {
                return withCors(self.handleBannedPeers(allocator));
            }

            if (std.mem.eql(u8, route_path, "/api/v2/transfer/importBanList") and std.mem.eql(u8, request.method, "POST")) {
                return withCors(self.handleImportBanList(allocator, params));
            }

            if (std.mem.startsWith(u8, route_path, "/api/v2/varuna/torrents/move")) {
                return withCors(self.handleVarunaMove(allocator, request.method, route_path, params));
            }

            if (std.mem.startsWith(u8, route_path, "/api/v2/torrents/")) {
                const action = route_path["/api/v2/torrents/".len..];
                return withCors(self.handleTorrents(allocator, request.method, action, params));
            }

            // varuna logs to stderr and keeps no log for clients.
            if (std.mem.eql(u8, route_path, "/api/v2/log/main") or std.mem.eql(u8, route_path, "/api/v2/log/peers")) {
                return withCors(.{ .body = "[]" });
            }

            if (std.mem.startsWith(u8, route_path, "/api/v2/sync/maindata")) {
                return withCors(self.handleSyncMaindata(allocator, params));
            }

            if (std.mem.startsWith(u8, route_path, "/api/v2/sync/torrentPeers")) {
                return withCors(self.handleSyncTorrentPeers(allocator, params));
            }

            return withCors(.{ .status = 404, .body = "{\"error\":\"not found\"}" });
        }

        fn handleLogin(self: *Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const username = params.get("username") orelse
                return withCors(.{ .status = 400, .body = "missing username" });
            const password = params.get("password") orelse
                return withCors(.{ .status = 400, .body = "missing password" });

            if (!std.mem.eql(u8, username, self.api_username) or !std.mem.eql(u8, password, self.api_password)) {
                return withCors(.{ .body = "Fails.", .content_type = "text/plain" });
            }

            // Pull the daemon-wide CSPRNG from the shared event loop. In
            // tests that build an ApiHandler without an event loop this
            // path is unreachable because login predates any RPC call,
            // but we defensively fall back to a freshly-seeded
            // realRandom() if the shared event loop is missing.
            const sid = if (self.session_manager.shared_event_loop) |el|
                self.session_store.createSession(&el.random)
            else blk: {
                var fallback = @import("../runtime/random.zig").Random.realRandom();
                break :blk self.session_store.createSession(&fallback);
            };
            const header = std.fmt.allocPrint(allocator, "Set-Cookie: SID={s}; HttpOnly; SameSite=Lax; path=/\r\n" ++ cors_headers, .{sid}) catch
                return .{ .status = 500, .body = "{\"error\":\"internal\"}" };
            return .{
                .body = "Ok.",
                .content_type = "text/plain",
                .extra_headers = header,
                .owned_extra_headers = header,
            };
        }

        fn handleLogout(self: *Self, cookie_sid: ?[]const u8) server.Response {
            if (cookie_sid) |sid| {
                self.session_store.removeSession(sid);
            }
            return .{ .body = "Ok.", .content_type = "text/plain" };
        }

        fn handleTransferInfo(self: *const Self, allocator: std.mem.Allocator) server.Response {
            const info = self.session_manager.getTransferInfo(allocator) catch
                return .{ .status = 500, .body = "{\"error\":\"internal\"}" };

            return json_response.response(allocator, 200, TransferInfoResponse{
                .dht_nodes = info.dht_nodes,
                .dl_info_speed = info.dl_speed,
                .up_info_speed = info.ul_speed,
                .dl_info_data = info.dl_data,
                .up_info_data = info.ul_data,
                .dl_rate_limit = info.dl_limit,
                .up_rate_limit = info.ul_limit,
            });
        }

        /// Requests that change something. A GET must not, because any web page
        /// can make the user's browser send one.
        const post_actions = std.StaticStringMap(void).initComptime(.{
            .{"add"},                   .{"addPeers"},                 .{"addTags"},
            .{"addTrackers"},           .{"bottomPrio"},               .{"createCategory"},
            .{"createTags"},            .{"decreasePrio"},             .{"delete"},
            .{"deleteTags"},            .{"editCategory"},             .{"editTracker"},
            .{"filePrio"},              .{"forceReannounce"},          .{"increasePrio"},
            .{"pause"},                 .{"reannounce"},               .{"recheck"},
            .{"removeCategories"},      .{"removeTags"},               .{"removeTrackers"},
            .{"rename"},                .{"renameFile"},               .{"renameFolder"},
            .{"resume"},                .{"setAutoManagement"},        .{"setCategory"},
            .{"setDownloadLimit"},      .{"setForceStart"},            .{"setLocation"},
            .{"setSequentialDownload"}, .{"setShareLimits"},           .{"setSuperSeeding"},
            .{"setTags"},               .{"setUploadLimit"},           .{"start"},
            .{"stop"},                  .{"toggleFirstLastPiecePrio"}, .{"toggleSequentialDownload"},
            .{"topPrio"},
        });

        fn handleTorrents(self: *const Self, allocator: std.mem.Allocator, method: []const u8, action_name: []const u8, params: *const Params) server.Response {
            if (!std.mem.eql(u8, method, "POST") and post_actions.has(action_name)) {
                return .{ .status = 405, .body = "{\"error\":\"method not allowed\"}" };
            }

            if (std.mem.eql(u8, action_name, "info")) {
                return self.handleTorrentsInfo(allocator, params);
            }

            if (std.mem.eql(u8, action_name, "count")) {
                const body = std.fmt.allocPrint(allocator, "{d}", .{self.session_manager.count()}) catch
                    return .{ .status = 500, .body = "{\"error\":\"internal\"}" };
                return .{ .body = body, .owned_body = body, .content_type = "text/plain" };
            }

            if (std.mem.eql(u8, action_name, "addTrackers")) {
                return self.handleTorrentsAddTrackers(allocator, params);
            }

            if (std.mem.eql(u8, action_name, "add")) {
                return self.handleTorrentsAdd(allocator, params);
            }

            if (std.mem.eql(u8, action_name, "removeTrackers")) {
                return self.handleTorrentsRemoveTrackers(allocator, params);
            }

            if (std.mem.eql(u8, action_name, "editTracker")) {
                return self.handleTorrentsEditTracker(allocator, params);
            }

            if (std.mem.eql(u8, action_name, "delete")) {
                return self.handleTorrentsDelete(allocator, params);
            }

            if (std.mem.eql(u8, action_name, "pause") or std.mem.eql(u8, action_name, "stop")) {
                return self.applyToTorrents(allocator, params, SessionManager.pauseTorrent, .{});
            }

            if (std.mem.eql(u8, action_name, "resume") or std.mem.eql(u8, action_name, "start")) {
                return self.applyToTorrents(allocator, params, SessionManager.resumeTorrent, .{});
            }

            if (std.mem.eql(u8, action_name, "setDownloadLimit")) {
                return self.handleSetTorrentDlLimit(allocator, params);
            }

            if (std.mem.eql(u8, action_name, "setUploadLimit")) {
                return self.handleSetTorrentUlLimit(allocator, params);
            }

            if (std.mem.eql(u8, action_name, "downloadLimit")) {
                return self.handleTorrentLimits(allocator, params, "dl_limit");
            }

            if (std.mem.eql(u8, action_name, "uploadLimit")) {
                return self.handleTorrentLimits(allocator, params, "ul_limit");
            }

            if (std.mem.eql(u8, action_name, "files")) {
                return self.handleTorrentsFiles(allocator, params);
            }

            if (std.mem.eql(u8, action_name, "trackers")) {
                return self.handleTorrentsTrackers(allocator, params);
            }

            if (std.mem.eql(u8, action_name, "properties")) {
                return self.handleTorrentsProperties(allocator, params);
            }

            if (std.mem.eql(u8, action_name, "filePrio")) {
                return self.handleTorrentsFilePrio(allocator, params);
            }

            if (std.mem.eql(u8, action_name, "setSequentialDownload")) {
                return self.handleTorrentsSetSequentialDownload(allocator, params);
            }

            if (std.mem.eql(u8, action_name, "forceReannounce") or std.mem.eql(u8, action_name, "reannounce")) {
                return self.applyToTorrents(allocator, params, SessionManager.forceReannounce, .{});
            }

            if (std.mem.eql(u8, action_name, "setSuperSeeding")) {
                return self.handleTorrentsSetSuperSeeding(allocator, params);
            }

            if (std.mem.eql(u8, action_name, "recheck")) {
                return self.applyToTorrents(allocator, params, SessionManager.forceRecheck, .{});
            }

            if (std.mem.eql(u8, action_name, "setLocation")) {
                return self.handleTorrentsSetLocation(allocator, params);
            }

            if (std.mem.eql(u8, action_name, "connDiagnostics")) {
                return self.handleTorrentsConnDiagnostics(allocator, params);
            }

            if (std.mem.eql(u8, action_name, "setShareLimits")) {
                return self.handleSetShareLimits(allocator, params);
            }

            if (std.mem.eql(u8, action_name, "webseeds") or std.mem.eql(u8, action_name, "webSeeds")) {
                return self.handleTorrentsWebSeeds(allocator, params);
            }

            // Category endpoints
            if (std.mem.eql(u8, action_name, "categories")) {
                return self.handleCategories(allocator);
            }

            if (std.mem.eql(u8, action_name, "createCategory")) {
                return self.handleCreateCategory(allocator, params);
            }

            if (std.mem.eql(u8, action_name, "removeCategories")) {
                return self.handleRemoveCategories(params);
            }

            if (std.mem.eql(u8, action_name, "editCategory")) {
                return self.handleEditCategory(allocator, params);
            }

            if (std.mem.eql(u8, action_name, "setCategory")) {
                return self.handleSetCategory(allocator, params);
            }

            // Tag endpoints
            if (std.mem.eql(u8, action_name, "tags")) {
                return self.handleTags(allocator);
            }

            if (std.mem.eql(u8, action_name, "createTags")) {
                return self.handleCreateTags(params);
            }

            if (std.mem.eql(u8, action_name, "deleteTags")) {
                return self.handleDeleteTags(params);
            }

            if (std.mem.eql(u8, action_name, "addTags")) {
                return self.handleAddTags(allocator, params);
            }

            if (std.mem.eql(u8, action_name, "removeTags")) {
                return self.handleRemoveTags(allocator, params);
            }

            // Queue management endpoints (qBittorrent-compatible)
            if (std.mem.eql(u8, action_name, "increasePrio")) {
                return self.handleQueuePrio(allocator, params, SessionManager.queueIncreasePrio);
            }

            if (std.mem.eql(u8, action_name, "decreasePrio")) {
                return self.handleQueuePrio(allocator, params, SessionManager.queueDecreasePrio);
            }

            if (std.mem.eql(u8, action_name, "topPrio")) {
                return self.handleQueuePrio(allocator, params, SessionManager.queueTopPrio);
            }

            if (std.mem.eql(u8, action_name, "bottomPrio")) {
                return self.handleQueuePrio(allocator, params, SessionManager.queueBottomPrio);
            }

            if (std.mem.eql(u8, action_name, "rename")) {
                return self.handleTorrentsRename(allocator, params);
            }

            if (std.mem.eql(u8, action_name, "toggleSequentialDownload")) {
                return self.applyToTorrents(allocator, params, SessionManager.toggleSequentialDownload, .{});
            }

            if (std.mem.eql(u8, action_name, "toggleFirstLastPiecePrio")) {
                return self.applyToTorrents(allocator, params, SessionManager.toggleFirstLastPiecePrio, .{});
            }

            if (std.mem.eql(u8, action_name, "setTags")) {
                const tags = params.get("tags") orelse return missing("tags");
                return self.applyToTorrents(allocator, params, SessionManager.setTorrentTags, .{tags});
            }

            if (std.mem.eql(u8, action_name, "setAutoManagement")) {
                return handleTorrentsSetAutoManagement(params);
            }

            if (std.mem.eql(u8, action_name, "setForceStart")) {
                return self.handleTorrentsSetForceStart(allocator, params);
            }

            if (std.mem.eql(u8, action_name, "pieceStates")) {
                return self.handleTorrentsPieceStates(allocator, params);
            }

            if (std.mem.eql(u8, action_name, "pieceHashes")) {
                return self.handleTorrentsPieceHashes(allocator, params);
            }

            if (std.mem.eql(u8, action_name, "pieceAvailability")) {
                return self.handleTorrentsPieceAvailability(allocator, params);
            }

            if (std.mem.eql(u8, action_name, "renameFile")) {
                return self.handleTorrentsRenameFile();
            }

            if (std.mem.eql(u8, action_name, "renameFolder")) {
                return self.handleTorrentsRenameFolder();
            }

            if (std.mem.eql(u8, action_name, "export")) {
                return self.handleTorrentsExport(allocator, params);
            }

            if (std.mem.eql(u8, action_name, "addPeers")) {
                return self.handleTorrentsAddPeers(allocator, params);
            }

            return .{ .status = 404, .body = "{\"error\":\"unknown action\"}" };
        }

        /// The first error that is not about an unknown torrent decides the
        /// status. As in qBittorrent, unknown torrents are skipped.
        fn applyToTorrents(
            self: *const Self,
            allocator: std.mem.Allocator,
            params: *const Params,
            comptime method: anytype,
            args: anytype,
        ) server.Response {
            const selection = requireHashes(params) orelse return missing("hashes");
            const hashes = self.selectTorrents(allocator, selection) catch
                return .{ .status = 500, .body = "{\"error\":\"internal\"}" };
            defer allocator.free(hashes);

            var failure: ?anyerror = null;
            for (hashes) |*hash| {
                @call(.auto, method, .{ self.session_manager, @as([]const u8, hash) } ++ args) catch |err| {
                    if (@as(anyerror, err) != error.TorrentNotFound and failure == null) failure = err;
                };
            }
            if (failure) |err| return errorResponse(allocator, if (err == error.OutOfMemory) 500 else 409, err);
            return .{ .body = "{\"status\":\"ok\"}" };
        }

        /// The torrents in a list separated by `|`, or every torrent for `all`.
        /// Leaves out text that cannot be a hash.
        fn selectTorrents(self: *const Self, allocator: std.mem.Allocator, selection: []const u8) ![]const [40]u8 {
            var hashes: std.ArrayList([40]u8) = .empty;
            errdefer hashes.deinit(allocator);

            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, selection, " \t\r\n"), "all")) {
                const stats = try self.session_manager.getAllStats(allocator);
                defer allocator.free(stats);
                for (stats) |stat| try hashes.append(allocator, stat.info_hash_hex);
                return hashes.toOwnedSlice(allocator);
            }

            var iter = std.mem.splitScalar(u8, selection, '|');
            while (iter.next()) |item| {
                const text = std.mem.trim(u8, item, " \t\r\n");
                if (text.len != 40) continue;
                var hash: [40]u8 = undefined;
                try hashes.append(allocator, std.ascii.lowerString(&hash, text)[0..40].*);
            }
            return hashes.toOwnedSlice(allocator);
        }

        fn handleTorrentsInfo(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            return self.torrentsInfo(allocator, params) catch |err| switch (err) {
                error.InvalidSortKey => .{ .status = 400, .body = "{\"error\":\"invalid sort\"}" },
                error.OutOfMemory, error.WriteFailed => .{ .status = 500, .body = "{\"error\":\"internal\"}" },
            };
        }

        fn torrentsInfo(self: *const Self, allocator: std.mem.Allocator, params: *const Params) !server.Response {
            const stats = try self.session_manager.getAllStats(allocator);
            defer allocator.free(stats);

            const selected_hashes = if (params.getNonEmpty("hashes") orelse params.getNonEmpty("hash")) |selection|
                try self.selectTorrents(allocator, selection)
            else
                null;
            defer if (selected_hashes) |hashes| allocator.free(hashes);

            const filter = params.get("filter") orelse "all";
            const category = params.get("category");
            const tag = params.get("tag");
            const private = parseBoolParam(params, "private");

            var matching: std.ArrayList(TorrentSession.Stats) = .empty;
            defer matching.deinit(allocator);
            for (stats) |stat| {
                if (!matchesHashSelection(selected_hashes, stat.info_hash_hex)) continue;
                if (!matchesInfoFilter(stat, filter)) continue;
                if (!matchesCategory(stat, category)) continue;
                if (!matchesTag(stat, tag)) continue;
                if (private) |wanted| if (!stat.has_metadata or stat.is_private != wanted) continue;
                try matching.append(allocator, stat);
            }

            if (params.getNonEmpty("sort")) |key| {
                try sortTorrentStats(matching.items, key, parseBoolParam(params, "reverse") orelse false);
            }

            const limit = parseOptionalI64(params, "limit") orelse -1;
            const offset = parseOptionalI64(params, "offset") orelse 0;
            const window = pagedWindow(matching.items.len, offset, limit);
            const include_trackers = parseBoolParam(params, "includeTrackers") orelse false;

            var json: std.ArrayList(u8) = .empty;
            defer json.deinit(allocator);
            try json.append(allocator, '[');
            for (matching.items[window.start..window.end], 0..) |stat, i| {
                if (i > 0) try json.append(allocator, ',');
                try serializeTorrentInfo(allocator, &json, stat);
                if (include_trackers) try self.appendTrackers(allocator, &json, &stat.info_hash_hex);
            }
            try json.append(allocator, ']');

            const body = try json.toOwnedSlice(allocator);
            return .{ .body = body, .owned_body = body };
        }

        /// Add the trackers to the JSON object that `json` ends with.
        fn appendTrackers(self: *const Self, allocator: std.mem.Allocator, json: *std.ArrayList(u8), hash: []const u8) !void {
            const trackers = self.session_manager.getSessionTrackers(allocator, hash) catch |err| switch (err) {
                error.TorrentNotFound => return,
                error.OutOfMemory => return error.OutOfMemory,
            };
            defer SessionManager.freeTrackerInfos(allocator, trackers);
            const rows = try allocator.alloc(TorrentTrackerResponse, trackers.len);
            defer allocator.free(rows);
            for (rows, trackers) |*row, tracker| row.* = .init(tracker);

            const brace = json.pop();
            std.debug.assert(brace == '}');
            try json.appendSlice(allocator, ",\"trackers\":");
            try json_response.append(allocator, json, rows);
            try json.append(allocator, '}');
        }

        /// Replies "Ok." if anything was added and "Fails." if nothing was, such
        /// as for a torrent that is there already. Options that varuna does not
        /// have are ignored; see docs/api-compatibility.md.
        fn handleTorrentsAdd(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const sm = self.session_manager;
            const save_path = blk: {
                const path = std.mem.trim(u8, params.get("savepath") orelse "", " \t\r\n");
                if (path.len == 0) break :blk allocator.dupe(u8, sm.default_save_path);
                break :blk std.fs.path.resolve(allocator, &.{ sm.default_save_path, path });
            } catch return .{ .status = 500, .body = "{\"error\":\"internal\"}" };
            defer allocator.free(save_path);

            const options: session_manager_mod.AddOptions = .{
                .category = params.get("category") orelse "",
                .tags = params.get("tags") orelse "",
                .name = std.mem.trim(u8, params.get("rename") orelse "", " \t\r\n"),
                // `paused` is the name before qBittorrent 5.
                .stopped = parseBoolParam(params, "stopped") orelse parseBoolParam(params, "paused") orelse false,
                .sequential_download = parseBoolParam(params, "sequentialDownload") orelse false,
                .first_last_piece_prio = parseBoolParam(params, "firstLastPiecePrio") orelse false,
                .top_of_queue = parseBoolParam(params, "addToTopOfQueue") orelse false,
                .dl_limit = parseLimit(params.get("dlLimit") orelse "") catch 0,
                .ul_limit = parseLimit(params.get("upLimit") orelse "") catch 0,
                .ratio_limit = parseRatioLimit(params.get("ratioLimit") orelse "") catch -2,
                .seeding_time_limit = parseOptionalI64(params, "seedingTimeLimit") orelse -2,
            };

            var added: usize = 0;
            if (params.getNonEmpty("urls")) |urls| {
                added += sm.addTorrentUrls(urls, save_path, options) catch |err| {
                    return errorResponse(allocator, if (err == error.OutOfMemory) 500 else 400, err);
                };
            }
            for (params.files) |torrent_data| {
                _ = sm.addTorrent(torrent_data, save_path, options) catch |err| switch (err) {
                    error.TorrentAlreadyExists => continue,
                    error.OutOfMemory, error.SharedEventLoopNotConfigured => return errorResponse(allocator, 500, err),
                    else => return errorResponse(allocator, 415, err),
                };
                added += 1;
            }
            return .{ .body = if (added > 0) "Ok." else "Fails.", .content_type = "text/plain" };
        }

        fn handleTorrentsDelete(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const delete_files = params.get("deleteFiles") orelse return missing("deleteFiles");
            return self.applyToTorrents(allocator, params, SessionManager.removeTorrentEx, .{parseBoolLoose(delete_files)});
        }

        // ── Speed limit handlers ─────────────────────────────

        fn handlePreferences(self: *const Self, allocator: std.mem.Allocator) server.Response {
            const sm = self.session_manager;
            const el = sm.shared_event_loop;
            const dl_limit: u64 = if (el) |e| e.getGlobalDlLimit() else 0;
            const ul_limit: u64 = if (el) |e| e.getGlobalUlLimit() else 0;
            const save_path = sm.default_save_path;

            // qBittorrent encryption: 0 = prefer, 1 = force, 2 = disable
            const enc_mode: u8 = if (el) |e| switch (e.encryption_mode) {
                .forced => 1,
                .preferred => 0,
                .enabled => 0,
                .disabled => 2,
            } else 0;

            const piece_cache_enabled = if (el) |e|
                (if (e.huge_page_cache) |*hpc| hpc.isAllocated() else false)
            else
                false;

            // Build banned_IPs string for preferences
            const banned_ips_str: []const u8 = if (sm.ban_list) |bl|
                bl.getBannedIpsString(allocator) catch ""
            else
                "";
            defer if (banned_ips_str.len > 0 and sm.ban_list != null) allocator.free(banned_ips_str);

            const qcfg = self.session_manager.queue_manager.config;

            return json_response.response(allocator, 200, PreferencesResponse{
                .dl_limit = dl_limit,
                .up_limit = ul_limit,
                .save_path = json_response.text(save_path),
                .listen_port = sm.port,
                .queueing_enabled = qcfg.enabled,
                .max_active_downloads = qcfg.max_active_downloads,
                .max_active_torrents = qcfg.max_active_torrents,
                .max_active_uploads = qcfg.max_active_uploads,
                .max_ratio_enabled = sm.max_ratio_enabled,
                .max_ratio = .{ .value = sm.max_ratio },
                .max_ratio_act = sm.max_ratio_act,
                .max_seeding_time_enabled = sm.max_seeding_time_enabled,
                .max_seeding_time = sm.max_seeding_time,
                .dht = if (el) |e| e.dht_engine != null else false,
                .pex = if (el) |e| e.pex_enabled else false,
                .encryption = enc_mode,
                .enable_utp = if (el) |e| e.transport_disposition.toEnableUtp() else false,
                .outgoing_tcp = if (el) |e| e.transport_disposition.outgoing_tcp else true,
                .outgoing_utp = if (el) |e| e.transport_disposition.outgoing_utp else false,
                .incoming_tcp = if (el) |e| e.transport_disposition.incoming_tcp else true,
                .incoming_utp = if (el) |e| e.transport_disposition.incoming_utp else false,
                .transport_disposition = if (el) |e| e.transport_disposition.toBitfield() else @as(u8, 15),
                .piece_cache_enabled = if (piece_cache_enabled) 1 else 0,
                .web_seed_max_request_bytes = if (el) |e| e.web_seed_max_request_bytes else @as(u32, 16 * 1024 * 1024),
                .banned_IPs = banned_ips_str,
            });
        }

        fn handleSetPreferences(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const el = self.session_manager.shared_event_loop orelse
                return .{ .status = 500, .body = "{\"error\":\"no event loop\"}" };

            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            var problem: []const u8 = "json";
            const update = PreferencesUpdate.parse(arena.allocator(), params, &problem) catch
                return json_response.errorMessage(
                    allocator,
                    400,
                    std.fmt.allocPrint(arena.allocator(), "invalid {s}", .{problem}) catch "invalid preferences",
                );
            if (update.banned_IPs) |banned| if (self.session_manager.ban_list) |bl| {
                bl.setBannedIpsFromString(banned) catch
                    return .{ .status = 500, .body = "{\"error\":\"internal\"}" };
                el.ban_list_dirty.store(true, .release);
                self.session_manager.persistBanList();
            };
            self.applyPreferences(el, update);
            return .{ .body = "{\"status\":\"ok\"}" };
        }

        fn applyPreferences(self: *const Self, el: anytype, update: PreferencesUpdate) void {
            const sm = self.session_manager;
            if (update.dl_limit) |v| el.setGlobalDlLimit(v);
            if (update.up_limit) |v| el.setGlobalUlLimit(v);

            if (update.max_ratio_enabled) |v| sm.max_ratio_enabled = v;
            if (update.max_ratio) |v| sm.max_ratio = v;
            // qBittorrent also has 2, super seeding, and 3, remove with files.
            // Do what is closest without deleting anything.
            if (update.max_ratio_act) |v| sm.max_ratio_act = if (v == 1 or v == 3) 1 else 0;
            if (update.max_seeding_time_enabled) |v| sm.max_seeding_time_enabled = v;
            if (update.max_seeding_time) |v| sm.max_seeding_time = v;

            const queue = &sm.queue_manager.config;
            if (update.queueing_enabled) |v| queue.enabled = v;
            if (update.max_active_downloads) |v| queue.max_active_downloads = v;
            if (update.max_active_uploads) |v| queue.max_active_uploads = v;
            if (update.max_active_torrents) |v| queue.max_active_torrents = v;
            if (update.queueing_enabled != null or update.max_active_downloads != null or
                update.max_active_uploads != null or update.max_active_torrents != null)
            {
                sm.runQueueEnforcement();
            }

            if (update.dht) |v| sm.setDhtEnabled(v);
            if (update.pex) |v| el.pex_enabled = v;

            // The older `enable_utp` counts only when no finer field is given.
            const transport = &el.transport_disposition;
            if (update.enable_utp) |v| {
                if (update.outgoing_tcp == null and update.outgoing_utp == null and
                    update.incoming_tcp == null and update.incoming_utp == null)
                {
                    transport.* = .fromEnableUtp(v);
                }
            }
            if (update.outgoing_tcp) |v| transport.outgoing_tcp = v;
            if (update.outgoing_utp) |v| transport.outgoing_utp = v;
            if (update.incoming_tcp) |v| transport.incoming_tcp = v;
            if (update.incoming_utp) |v| transport.incoming_utp = v;
            if (update.transport_disposition) |v| transport.* = .fromBitfield(v);

            if (update.web_seed_max_request_bytes) |v| el.web_seed_max_request_bytes = v;
            el.reconcileListeners();
        }

        fn handleSpeedLimitsMode(_: *const Self, _: std.mem.Allocator) server.Response {
            // qBittorrent uses 0 = normal, 1 = alternative limits active.
            // We always report 0 (no alternative mode).
            return .{ .body = "0" };
        }

        fn handleSetTorrentDlLimit(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const limit = parseLimit(params.get("limit") orelse return missing("limit")) catch
                return .{ .status = 400, .body = "{\"error\":\"invalid limit\"}" };
            return self.applyToTorrents(allocator, params, SessionManager.setTorrentDlLimit, .{limit});
        }

        fn handleSetTorrentUlLimit(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const limit = parseLimit(params.get("limit") orelse return missing("limit")) catch
                return .{ .status = 400, .body = "{\"error\":\"invalid limit\"}" };
            return self.applyToTorrents(allocator, params, SessionManager.setTorrentUlLimit, .{limit});
        }

        /// An object from hash to limit: 0 for no limit, -1 for an unknown torrent.
        fn handleTorrentLimits(self: *const Self, allocator: std.mem.Allocator, params: *const Params, comptime field: []const u8) server.Response {
            const selection = requireHashes(params) orelse return missing("hashes");
            const hashes = self.selectTorrents(allocator, selection) catch
                return .{ .status = 500, .body = "{\"error\":\"internal\"}" };
            defer allocator.free(hashes);

            var limits: std.json.ArrayHashMap(i64) = .{};
            defer limits.deinit(allocator);
            for (hashes) |*hash| {
                const limit: i64 = if (self.session_manager.getStats(hash)) |stats|
                    std.math.cast(i64, @field(stats, field)) orelse std.math.maxInt(i64)
                else |_|
                    -1;
                limits.map.put(allocator, hash, limit) catch
                    return .{ .status = 500, .body = "{\"error\":\"internal\"}" };
            }
            return json_response.response(allocator, 200, limits);
        }

        // ── New endpoints ────────────────────────────────────

        fn handleTorrentsFiles(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const hash = params.get("hash") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing hash\"}" };

            const files = self.session_manager.getSessionFiles(allocator, hash) catch |err| switch (err) {
                error.TorrentNotFound => return .{ .status = 404, .body = "{\"error\":\"torrent not found\"}" },
                error.TorrentNotReady => return .{ .body = "[]" },
                else => return .{ .status = 500, .body = "{\"error\":\"internal\"}" },
            };
            defer SessionManager.freeFileInfos(allocator, files);

            var is_seed = true;
            for (files) |file| is_seed = is_seed and file.progress >= 1;

            var response_files: std.ArrayList(TorrentFileResponse) = .empty;
            defer response_files.deinit(allocator);
            var indexes = std.mem.splitScalar(u8, params.get("indexes") orelse "", '|');
            var next: usize = 0;
            while (true) {
                const index = if (params.getNonEmpty("indexes") != null)
                    std.fmt.parseInt(usize, indexes.next() orelse break, 10) catch files.len
                else
                    next;
                next += 1;
                if (index >= files.len) {
                    if (params.getNonEmpty("indexes") == null) break;
                    return .{ .status = 409, .body = "{\"error\":\"invalid file index\"}" };
                }
                const file = files[index];
                response_files.append(allocator, .{
                    .index = index,
                    .id = index,
                    .name = json_response.text(file.name),
                    .size = file.size,
                    .progress = .{ .value = file.progress },
                    .priority = file.priority,
                    .availability = .{ .value = file.progress },
                    .is_seed = is_seed,
                    .piece_range = .{ file.first_piece, file.last_piece },
                }) catch return .{ .status = 500, .body = "[]" };
            }

            return json_response.response(allocator, 200, response_files.items);
        }

        fn handleTorrentsTrackers(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const hash = params.get("hash") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing hash\"}" };

            const trackers = self.session_manager.getSessionTrackers(allocator, hash) catch |err| switch (err) {
                error.TorrentNotFound => return .{ .status = 404, .body = "{\"error\":\"torrent not found\"}" },
                error.OutOfMemory => return .{ .status = 500, .body = "{\"error\":\"internal\"}" },
            };
            defer SessionManager.freeTrackerInfos(allocator, trackers);

            const stats = self.session_manager.getStats(hash) catch
                return .{ .status = 404, .body = "{\"error\":\"torrent not found\"}" };
            const el = self.session_manager.shared_event_loop;

            const response_trackers = allocator.alloc(TorrentTrackerResponse, 3 + trackers.len) catch
                return .{ .status = 500, .body = "[]" };
            defer allocator.free(response_trackers);

            // qBittorrent lists the other sources of peers first. varuna has no
            // local peer discovery.
            response_trackers[0] = .peerSource("** [DHT] **", if (el) |e| e.dht_engine != null else false, stats.is_private);
            response_trackers[1] = .peerSource("** [PeX] **", if (el) |e| e.pex_enabled else false, stats.is_private);
            response_trackers[2] = .peerSource("** [LSD] **", false, stats.is_private);
            for (response_trackers[3..], trackers) |*row, tracker| row.* = .init(tracker);

            return json_response.response(allocator, 200, response_trackers);
        }

        fn handleTorrentsProperties(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const hash = params.get("hash") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing hash\"}" };

            const info = self.session_manager.getSessionProperties(allocator, hash) catch |err| switch (err) {
                error.TorrentNotFound => return .{ .status = 404, .body = "{\"error\":\"torrent not found\"}" },
                else => return .{ .status = 500, .body = "{\"error\":\"internal\"}" },
            };
            defer SessionManager.freePropertiesInfo(allocator, info);

            // Time active since added
            const now = Clock.realClock().now();
            const time_active: i64 = now - info.added_on;
            const v2_hex = compat.formatInfoHashV2(info.info_hash_v2);
            const v2_str: []const u8 = if (v2_hex) |*hex| hex else "";
            const completion_date: i64 = if (info.completion_on > 0) info.completion_on else if (info.state == .seeding) info.added_on else -1;
            const download_duration: i64 = if (info.completion_on > info.added_on)
                info.completion_on - info.added_on
            else
                time_active;

            return json_response.response(allocator, 200, TorrentPropertiesResponse{
                .save_path = json_response.text(info.save_path),
                .creation_date = info.creation_date orelse -1,
                .piece_size = if (info.has_metadata) info.piece_size else -1,
                .comment = json_response.text(info.comment),
                .created_by = json_response.text(info.created_by),
                .total_size = if (info.has_metadata) @intCast(info.total_size) else -1,
                .pieces_have = info.pieces_have,
                .pieces_num = if (info.has_metadata) info.pieces_total else -1,
                .progress = .{ .value = info.progress },
                .has_metadata = info.has_metadata,
                .private = if (info.has_metadata) info.is_private else null,
                .nb_connections_limit = info.connections_limit,
                .reannounce = info.reannounce_in,
                .dl_speed = info.download_speed,
                .dl_speed_avg = compat.averageSpeed(info.total_downloaded, download_duration),
                .up_speed = info.upload_speed,
                .up_speed_avg = compat.averageSpeed(info.total_uploaded, time_active),
                .dl_limit = if (info.dl_limit > 0) std.math.cast(i64, info.dl_limit) orelse -1 else -1,
                .up_limit = if (info.ul_limit > 0) std.math.cast(i64, info.ul_limit) orelse -1 else -1,
                .eta = info.eta orelse compat.unknown_eta,
                .hash = info.info_hash_hex[0..],
                .infohash_v1 = compat.infoHashV1(&info.info_hash_hex, v2_str),
                .infohash_v2 = v2_str,
                .name = json_response.text(info.name),
                .ratio = .{ .value = info.ratio },
                .share_ratio = .{ .value = info.ratio },
                .time_elapsed = time_active,
                .time_active = time_active,
                .seeding_time = info.seeding_time,
                .nb_connections = info.peers_connected,
                .peers = info.scrape_incomplete,
                .peers_total = info.scrape_complete,
                .seeds = info.scrape_complete,
                .seeds_total = info.scrape_complete,
                .addition_date = info.added_on,
                .completion_date = completion_date,
                .total_downloaded = info.total_downloaded,
                .total_downloaded_session = info.total_downloaded,
                .total_uploaded = info.total_uploaded,
                .total_uploaded_session = info.total_uploaded,
                .total_wasted = info.total_wasted,
                .is_private = info.is_private,
                .seq_dl = info.sequential_download,
                .super_seeding = if (info.super_seeding) 1 else 0,
                .web_seeds_count = info.web_seeds_count,
                .partial_seed = info.partial_seed,
                .ratio_limit = .{ .value = info.ratio_limit },
                .seeding_time_limit = info.seeding_time_limit,
                .availability = .{ .value = info.availability },
                .popularity = .{ .value = info.popularity },
            });
        }

        fn handleTorrentsFilePrio(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const hash = params.get("hash") orelse return missing("hash");
            const ids = params.get("id") orelse return missing("id");
            const priority = std.fmt.parseInt(u8, params.get("priority") orelse return missing("priority"), 10) catch 255;
            switch (priority) {
                0, 1, 6, 7 => {},
                else => return .{ .status = 400, .body = "{\"error\":\"priority must be 0, 1, 6, or 7\"}" },
            }

            var indices: std.ArrayList(u32) = .empty;
            defer indices.deinit(allocator);
            var iter = std.mem.splitScalar(u8, ids, '|');
            while (iter.next()) |id| {
                const index = std.fmt.parseInt(i64, id, 10) catch
                    return .{ .status = 400, .body = "{\"error\":\"file ids must be integers\"}" };
                // No torrent has this many files, so the lookup below fails.
                const file = std.math.cast(u32, index) orelse std.math.maxInt(u32);
                indices.append(allocator, file) catch
                    return .{ .status = 500, .body = "{\"error\":\"internal\"}" };
            }

            self.session_manager.setFilePriority(hash, indices.items, priority) catch |err| {
                return errorResponse(allocator, torrentErrorStatus(err), err);
            };
            return .{ .body = "{\"status\":\"ok\"}" };
        }

        fn handleTorrentsSetSequentialDownload(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const value = params.get("value") orelse return missing("value");
            return self.applyToTorrents(allocator, params, SessionManager.setSequentialDownload, .{parseBoolLoose(value)});
        }

        fn handleTorrentsSetSuperSeeding(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const value = params.get("value") orelse return missing("value");
            return self.applyToTorrents(allocator, params, SessionManager.setSuperSeeding, .{parseBoolLoose(value)});
        }

        // ── Tracker editing handlers ────────────────────────────

        fn handleTorrentsAddTrackers(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const hash = params.get("hash") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing hash\"}" };
            const urls_str = params.get("urls") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing urls\"}" };

            // URLs are newline-separated (qBittorrent compat: %0A is \n)
            var url_list = std.ArrayList([]const u8).empty;
            defer url_list.deinit(allocator);
            var iter = std.mem.splitSequence(u8, urls_str, "%0A");
            while (iter.next()) |part| {
                // Also handle literal newlines
                var sub_iter = std.mem.splitScalar(u8, part, '\n');
                while (sub_iter.next()) |url| {
                    const trimmed = std.mem.trim(u8, url, " \r\t");
                    if (trimmed.len > 0) {
                        url_list.append(allocator, trimmed) catch continue;
                    }
                }
            }

            if (url_list.items.len == 0) {
                return .{ .status = 400, .body = "{\"error\":\"no valid urls\"}" };
            }

            self.session_manager.addTrackers(hash, url_list.items) catch |err| {
                return errorResponse(allocator, 404, err);
            };

            return .{ .body = "{\"status\":\"ok\"}" };
        }

        fn handleTorrentsRemoveTrackers(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const hash = params.get("hash") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing hash\"}" };
            const urls_str = params.get("urls") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing urls\"}" };

            // URLs are pipe-separated (qBittorrent compat: %7C is |)
            var url_list = std.ArrayList([]const u8).empty;
            defer url_list.deinit(allocator);
            var iter = std.mem.splitSequence(u8, urls_str, "%7C");
            while (iter.next()) |part| {
                var sub_iter = std.mem.splitScalar(u8, part, '|');
                while (sub_iter.next()) |url| {
                    const trimmed = std.mem.trim(u8, url, " \r\t\n");
                    if (trimmed.len > 0) {
                        url_list.append(allocator, trimmed) catch continue;
                    }
                }
            }

            if (url_list.items.len == 0) {
                return .{ .status = 400, .body = "{\"error\":\"no valid urls\"}" };
            }

            self.session_manager.removeTrackers(hash, url_list.items) catch |err| {
                return errorResponse(allocator, 404, err);
            };

            return .{ .body = "{\"status\":\"ok\"}" };
        }

        fn handleTorrentsEditTracker(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const hash = params.get("hash") orelse return missing("hash");
            // `url` is the name from qBittorrent 5.2.
            const orig_url = params.get("origUrl") orelse params.get("url") orelse return missing("origUrl");
            const new_url = params.get("newUrl") orelse return missing("newUrl");
            const parsed = std.Uri.parse(new_url) catch null;
            if (parsed == null or parsed.?.host == null) {
                return .{ .status = 400, .body = "{\"error\":\"invalid newUrl\"}" };
            }

            self.session_manager.editTracker(hash, orig_url, new_url) catch |err| {
                return errorResponse(allocator, torrentErrorStatus(err), err);
            };
            return .{ .body = "{\"status\":\"ok\"}" };
        }

        /// Starts to move the files and returns, as qBittorrent does. The state is
        /// `moving` until the new path is in use. The varuna endpoint below also
        /// gives progress and can cancel.
        fn handleTorrentsSetLocation(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const location = std.mem.trim(u8, params.get("location") orelse return missing("location"), " \t\r\n");
            if (location.len == 0) return .{ .status = 400, .body = "{\"error\":\"empty location\"}" };
            return self.applyToTorrents(allocator, params, SessionManager.setLocation, .{location});
        }

        /// Varuna-native async move endpoint. Routes:
        ///
        ///   POST   /api/v2/varuna/torrents/move           — start a move
        ///   GET    /api/v2/varuna/torrents/move/<id>      — poll progress
        ///   POST   /api/v2/varuna/torrents/move/<id>/cancel  — request cancel
        ///   POST   /api/v2/varuna/torrents/move/<id>/commit  — apply save_path
        ///   DELETE /api/v2/varuna/torrents/move/<id>      — forget terminal job
        ///
        /// The path uses the `/varuna/` prefix to make it unambiguously
        /// non-qBittorrent (clients reaching it have explicitly opted in).
        fn handleVarunaMove(self: *const Self, allocator: std.mem.Allocator, method: []const u8, path: []const u8, params: *const Params) server.Response {
            const prefix = "/api/v2/varuna/torrents/move";
            const tail = path[prefix.len..];

            // POST /move (no id) → start
            if (tail.len == 0) {
                if (!std.mem.eql(u8, method, "POST")) {
                    return .{ .status = 405, .body = "{\"error\":\"method not allowed\"}" };
                }
                return self.handleVarunaMoveStart(allocator, params);
            }

            // tail begins with `/<id>`. Strip the leading slash.
            if (tail[0] != '/') {
                return .{ .status = 404, .body = "{\"error\":\"not found\"}" };
            }
            const after_slash = tail[1..];

            // Split into id and optional sub-action.
            const sub_sep = std.mem.indexOfScalar(u8, after_slash, '/');
            const id_str = if (sub_sep) |s| after_slash[0..s] else after_slash;
            const sub = if (sub_sep) |s| after_slash[s + 1 ..] else "";

            const id = std.fmt.parseInt(@import("../daemon/session_manager.zig").MoveJobId, id_str, 10) catch
                return .{ .status = 400, .body = "{\"error\":\"invalid job id\"}" };

            if (sub.len == 0) {
                if (std.mem.eql(u8, method, "GET")) return self.handleVarunaMoveStatus(allocator, id);
                if (std.mem.eql(u8, method, "DELETE")) return self.handleVarunaMoveForget(allocator, id);
                return .{ .status = 405, .body = "{\"error\":\"method not allowed\"}" };
            }

            if (std.mem.eql(u8, sub, "cancel")) {
                if (!std.mem.eql(u8, method, "POST")) {
                    return .{ .status = 405, .body = "{\"error\":\"method not allowed\"}" };
                }
                return self.handleVarunaMoveCancel(allocator, id);
            }
            if (std.mem.eql(u8, sub, "commit")) {
                if (!std.mem.eql(u8, method, "POST")) {
                    return .{ .status = 405, .body = "{\"error\":\"method not allowed\"}" };
                }
                return self.handleVarunaMoveCommit(allocator, id);
            }
            return .{ .status = 404, .body = "{\"error\":\"not found\"}" };
        }

        fn handleVarunaMoveStart(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const hash = requireHashes(params) orelse
                return .{ .status = 400, .body = "{\"error\":\"missing hashes\"}" };
            const location = params.get("location") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing location\"}" };
            if (location.len == 0) {
                return .{ .status = 400, .body = "{\"error\":\"empty location\"}" };
            }

            const id = self.session_manager.startMoveJob(hash, location) catch |err| {
                // Map domain errors to specific status codes.
                return switch (err) {
                    error.TorrentNotFound => .{ .status = 404, .body = "{\"error\":\"torrent not found\"}" },
                    error.TorrentBusy => .{ .status = 409, .body = "{\"error\":\"torrent already has a pending move\"}" },
                    error.SrcPathNotAbsolute, error.DstPathNotAbsolute => .{
                        .status = 400,
                        .body = "{\"error\":\"paths must be absolute\"}",
                    },
                    else => errorResponse(allocator, 500, err),
                };
            };

            return json_response.response(allocator, 202, MoveStartedResponse{ .id = id });
        }

        fn handleVarunaMoveStatus(self: *const Self, allocator: std.mem.Allocator, id: @import("../daemon/session_manager.zig").MoveJobId) server.Response {
            const p = self.session_manager.getMoveJobProgress(id) catch |err| {
                return switch (err) {
                    error.JobNotFound => .{ .status = 404, .body = "{\"error\":\"job not found\"}" },
                };
            };

            const state_str = switch (p.state) {
                .created => "created",
                .running => "running",
                .succeeded => "succeeded",
                .failed => "failed",
                .canceled => "canceled",
            };
            const err_str: []const u8 = if (p.error_message) |m| m else "";

            return json_response.response(allocator, 200, MoveStatusResponse{
                .id = id,
                .state = state_str,
                .bytes_copied = p.bytes_copied,
                .total_bytes = p.total_bytes,
                .files_done = p.files_done,
                .total_files = p.total_files,
                .used_rename = p.used_rename,
                .@"error" = json_response.text(err_str),
            });
        }

        fn handleVarunaMoveCancel(self: *const Self, allocator: std.mem.Allocator, id: @import("../daemon/session_manager.zig").MoveJobId) server.Response {
            self.session_manager.cancelMoveJob(id) catch |err| {
                return switch (err) {
                    error.JobNotFound => .{ .status = 404, .body = "{\"error\":\"job not found\"}" },
                };
            };
            return json_response.ok(allocator);
        }

        fn handleVarunaMoveCommit(self: *const Self, allocator: std.mem.Allocator, id: @import("../daemon/session_manager.zig").MoveJobId) server.Response {
            self.session_manager.commitMoveJob(id) catch |err| {
                return switch (err) {
                    error.JobNotFound => .{ .status = 404, .body = "{\"error\":\"job not found\"}" },
                    error.JobNotFinished => .{ .status = 409, .body = "{\"error\":\"job not yet succeeded\"}" },
                    error.TorrentNotFound => .{ .status = 410, .body = "{\"error\":\"torrent removed before commit\"}" },
                    error.OutOfMemory => errorResponse(allocator, 500, err),
                };
            };
            return json_response.ok(allocator);
        }

        fn handleVarunaMoveForget(self: *const Self, allocator: std.mem.Allocator, id: @import("../daemon/session_manager.zig").MoveJobId) server.Response {
            self.session_manager.forgetMoveJob(id) catch |err| {
                return switch (err) {
                    error.JobNotFound => .{ .status = 404, .body = "{\"error\":\"job not found\"}" },
                    error.JobStillRunning => .{ .status = 409, .body = "{\"error\":\"cancel first; job is still running\"}" },
                };
            };
            return json_response.ok(allocator);
        }

        fn handleTorrentsConnDiagnostics(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const hash = params.get("hash") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing hash\"}" };

            const diag = self.session_manager.getConnDiagnostics(hash) catch
                return .{ .status = 404, .body = "{\"error\":\"torrent not found\"}" };

            return json_response.response(allocator, 200, ConnDiagnosticsResponse{
                .connection_attempts = diag.connection_attempts,
                .connection_failures = diag.connection_failures,
                .timeout_failures = diag.timeout_failures,
                .refused_failures = diag.refused_failures,
                .peers_connected = diag.peers_connected,
                .peers_half_open = diag.peers_half_open,
                .dht_enabled = diag.dht_enabled,
                .dht_bootstrapped = diag.dht_bootstrapped,
                .dht_bootstrap_pending = diag.dht_bootstrap_pending,
                .dht_nodes = diag.dht_nodes,
                .dht_registered_searches = diag.dht_registered_searches,
                .dht_registered_searches_done = diag.dht_registered_searches_done,
                .dht_active_lookups = diag.dht_active_lookups,
                .dht_pending_queries = diag.dht_pending_queries,
                .dht_send_queue_len = diag.dht_send_queue_len,
                .dht_peer_result_queue_len = diag.dht_peer_result_queue_len,
                .utp_send_queue_len = diag.utp_send_queue_len,
                .utp_send_pending = diag.utp_send_pending,
                .web_seed_idle = diag.web_seed_idle,
                .web_seed_active = diag.web_seed_active,
                .web_seed_backoff = diag.web_seed_backoff,
                .web_seed_disabled = diag.web_seed_disabled,
                .web_seed_active_requests = diag.web_seed_active_requests,
                .web_seed_downloading_slots = diag.web_seed_downloading_slots,
                .web_seed_hashing_slots = diag.web_seed_hashing_slots,
                .web_seed_bytes_downloaded = diag.web_seed_bytes_downloaded,
                .web_seed_failed_requests = diag.web_seed_failed_requests,
                .dht_search_registered = diag.dht_search_registered,
                .dht_search_done = diag.dht_search_done,
                .dht_active_lookup_for_hash = diag.dht_active_lookup_for_hash,
            });
        }

        fn handleSetShareLimits(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const ratio_limit = parseRatioLimit(params.get("ratioLimit") orelse return missing("ratioLimit")) catch
                return .{ .status = 400, .body = "{\"error\":\"invalid ratioLimit\"}" };
            const seeding_time_text = params.get("seedingTimeLimit") orelse return missing("seedingTimeLimit");
            const seeding_time_limit = std.fmt.parseInt(i64, seeding_time_text, 10) catch
                return .{ .status = 400, .body = "{\"error\":\"invalid seedingTimeLimit\"}" };
            return self.applyToTorrents(allocator, params, SessionManager.setShareLimits, .{ ratio_limit, seeding_time_limit });
        }

        fn handleTorrentsWebSeeds(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const hash = params.get("hash") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing hash\"}" };

            const urls = self.session_manager.getWebSeedUrls(allocator, hash) catch
                return .{ .status = 404, .body = "{\"error\":\"torrent not found\"}" };
            defer {
                for (urls) |u| allocator.free(u);
                allocator.free(urls);
            }

            const response_urls = allocator.alloc(WebSeedResponse, urls.len) catch
                return .{ .status = 500, .body = "{\"error\":\"internal\"}" };
            defer allocator.free(response_urls);

            for (urls, 0..) |url, i| {
                response_urls[i] = .{ .url = json_response.text(url) };
            }

            return json_response.response(allocator, 200, response_urls);
        }

        // ── Category endpoints ────────────────────────────────

        fn handleCategories(self: *const Self, allocator: std.mem.Allocator) server.Response {
            self.session_manager.mutex.lock();
            defer self.session_manager.mutex.unlock();

            const body = self.session_manager.category_store.serializeJson(allocator) catch
                return .{ .status = 500, .body = "{\"error\":\"internal\"}" };
            return .{ .body = body, .owned_body = body };
        }

        fn handleCreateCategory(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const name = params.get("category") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing category\"}" };
            const save_path = params.get("savePath") orelse "";
            if (name.len == 0) return .{ .status = 400, .body = "{\"error\":\"empty category\"}" };
            if (!isValidCategoryName(name)) return .{ .status = 409, .body = "{\"error\":\"invalid category name\"}" };

            self.session_manager.mutex.lock();
            defer self.session_manager.mutex.unlock();

            self.session_manager.category_store.create(name, save_path) catch |err| {
                return errorResponse(allocator, 409, err);
            };

            // Persist to DB
            if (self.session_manager.resume_db) |*db| db.saveCategory(name, save_path) catch {};

            return .{ .body = "{\"status\":\"ok\"}" };
        }

        fn handleRemoveCategories(self: *const Self, params: *const Params) server.Response {
            const names = params.get("categories") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing categories\"}" };

            self.session_manager.mutex.lock();
            defer self.session_manager.mutex.unlock();

            // Categories are newline-separated per qBittorrent API
            var iter = std.mem.splitScalar(u8, names, '\n');
            while (iter.next()) |raw_name| {
                const name = std.mem.trim(u8, raw_name, " \r");
                if (name.len == 0) continue;
                self.session_manager.category_store.remove(name);

                // Persist removal to DB
                if (self.session_manager.resume_db) |*db| {
                    db.removeCategory(name) catch {};
                    db.clearCategoryFromTorrents(name) catch {};
                }

                // Clear category from any torrents that had it
                var sess_iter = self.session_manager.sessions.iterator();
                while (sess_iter.next()) |entry| {
                    const session = entry.value_ptr.*;
                    if (session.category) |cat| {
                        if (std.mem.eql(u8, cat, name)) {
                            self.session_manager.allocator.free(cat);
                            session.category = null;
                        }
                    }
                }
            }

            return .{ .body = "{\"status\":\"ok\"}" };
        }

        fn handleEditCategory(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const name = params.get("category") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing category\"}" };
            const save_path = params.get("savePath") orelse return missing("savePath");

            self.session_manager.mutex.lock();
            defer self.session_manager.mutex.unlock();

            self.session_manager.category_store.edit(name, save_path) catch |err| {
                return errorResponse(allocator, 409, err);
            };

            // Persist to DB (saveCategory upserts)
            if (self.session_manager.resume_db) |*db| db.saveCategory(name, save_path) catch {};

            return .{ .body = "{\"status\":\"ok\"}" };
        }

        fn handleSetCategory(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const category = params.get("category") orelse return missing("category");
            return self.applyToTorrents(allocator, params, SessionManager.setTorrentCategory, .{category});
        }

        // ── Tag endpoints ────────────────────────────────────

        fn handleTags(self: *const Self, allocator: std.mem.Allocator) server.Response {
            self.session_manager.mutex.lock();
            defer self.session_manager.mutex.unlock();

            const body = self.session_manager.tag_store.serializeJson(allocator) catch
                return .{ .status = 500, .body = "{\"error\":\"internal\"}" };
            return .{ .body = body, .owned_body = body };
        }

        fn handleCreateTags(self: *const Self, params: *const Params) server.Response {
            const tags_str = params.get("tags") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing tags\"}" };

            self.session_manager.mutex.lock();
            defer self.session_manager.mutex.unlock();

            var iter = std.mem.splitScalar(u8, tags_str, ',');
            while (iter.next()) |raw_tag| {
                const tag = std.mem.trim(u8, raw_tag, " ");
                if (tag.len == 0) continue;
                self.session_manager.tag_store.create(tag) catch continue;
                if (self.session_manager.resume_db) |*db| db.saveGlobalTag(tag) catch {};
            }

            return .{ .body = "{\"status\":\"ok\"}" };
        }

        fn handleDeleteTags(self: *const Self, params: *const Params) server.Response {
            const tags_str = params.get("tags") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing tags\"}" };

            self.session_manager.mutex.lock();
            defer self.session_manager.mutex.unlock();

            var iter = std.mem.splitScalar(u8, tags_str, ',');
            while (iter.next()) |raw_tag| {
                const tag = std.mem.trim(u8, raw_tag, " ");
                if (tag.len == 0) continue;
                self.session_manager.tag_store.delete(tag);

                // Persist removal to DB
                if (self.session_manager.resume_db) |*db| {
                    db.removeGlobalTag(tag) catch {};
                    db.removeTagFromTorrents(tag) catch {};
                }

                // Also remove from all torrents that have this tag
                var sess_iter = self.session_manager.sessions.iterator();
                while (sess_iter.next()) |entry| {
                    const session = entry.value_ptr.*;
                    var i: usize = 0;
                    while (i < session.tags.items.len) {
                        if (std.mem.eql(u8, session.tags.items[i], tag)) {
                            self.session_manager.allocator.free(session.tags.items[i]);
                            _ = session.tags.swapRemove(i);
                            session.rebuildTagsString();
                            break;
                        }
                        i += 1;
                    }
                }
            }

            return .{ .body = "{\"status\":\"ok\"}" };
        }

        fn handleAddTags(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const tags = params.get("tags") orelse return missing("tags");
            return self.applyToTorrents(allocator, params, SessionManager.addTorrentTags, .{tags});
        }

        /// Without tags, removes all of them.
        fn handleRemoveTags(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const tags = params.getNonEmpty("tags") orelse
                return self.applyToTorrents(allocator, params, SessionManager.setTorrentTags, .{""});
            return self.applyToTorrents(allocator, params, SessionManager.removeTorrentTags, .{tags});
        }

        fn handleSyncTorrentPeers(self: *Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const hash = params.get("hash");
            const request_rid = parseRid(params);

            const hash_val = hash orelse
                return .{ .body = "{\"rid\":1,\"full_update\":true,\"peers\":{}}" };

            const body = self.peer_sync_state.computeDelta(self.session_manager, allocator, hash_val, request_rid) catch
                return .{ .body = "{\"rid\":1,\"full_update\":true,\"peers\":{}}" };
            return .{ .body = body, .owned_body = body };
        }

        fn handleSyncMaindata(self: *Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const body = self.sync_state.computeDelta(
                self.session_manager,
                allocator,
                parseRid(params),
            ) catch
                return .{ .status = 500, .body = "{\"error\":\"internal\"}" };
            return .{ .body = body, .owned_body = body };
        }

        // ── Ban management handlers ────────────────────────────

        /// POST /api/v2/transfer/banPeers -- qBittorrent-compatible ban endpoint.
        /// peers=ip:port|ip:port|... (pipe-separated)
        fn handleBanPeers(self: *const Self, params: *const Params) server.Response {
            const bl = self.session_manager.ban_list orelse
                return .{ .status = 500, .body = "{\"error\":\"ban list not initialized\"}" };

            const peers_str = params.get("peers") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing peers parameter\"}" };

            // Parse pipe-separated peer list
            var iter = std.mem.splitScalar(u8, peers_str, '|');
            while (iter.next()) |peer_str| {
                const trimmed = std.mem.trim(u8, peer_str, " \t");
                if (trimmed.len == 0) continue;

                const addr = BanList.parseIpPort(trimmed) orelse continue;
                _ = bl.banIp(addr, null, .manual) catch continue;
            }

            // Signal event loop to enforce bans on existing peers
            if (self.session_manager.shared_event_loop) |el| {
                el.ban_list_dirty.store(true, .release);
            }

            // Persist to SQLite (background thread)
            self.session_manager.persistBanList();

            return .{ .body = "" };
        }

        /// POST /api/v2/transfer/unbanPeers -- Varuna extension.
        /// ips=ip|ip|... (pipe-separated)
        fn handleUnbanPeers(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const bl = self.session_manager.ban_list orelse
                return .{ .status = 500, .body = "{\"error\":\"ban list not initialized\"}" };

            const ips_str = params.get("ips") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing ips parameter\"}" };

            var removed: usize = 0;
            var iter = std.mem.splitScalar(u8, ips_str, '|');
            while (iter.next()) |ip_str| {
                const trimmed = std.mem.trim(u8, ip_str, " \t");
                if (trimmed.len == 0) continue;

                if (bl.unbanIpStr(trimmed)) {
                    removed += 1;
                }
            }

            // Persist to SQLite (background thread)
            self.session_manager.persistBanList();

            return json_response.response(allocator, 200, UnbanPeersResponse{ .removed = removed });
        }

        /// GET /api/v2/transfer/bannedPeers -- list all bans.
        fn handleBannedPeers(self: *const Self, allocator: std.mem.Allocator) server.Response {
            const bl = self.session_manager.ban_list orelse
                return json_response.response(allocator, 200, BannedPeersResponse{
                    .individual = &.{},
                    .ranges = &.{},
                    .total_rules = 0,
                });

            const bans = bl.listBans(allocator) catch
                return .{ .status = 500, .body = "{\"error\":\"internal\"}" };
            defer {
                for (bans) |info| {
                    allocator.free(info.ip_str);
                    if (info.reason) |r| allocator.free(r);
                }
                allocator.free(bans);
            }

            const ranges = bl.listRanges(allocator) catch
                return .{ .status = 500, .body = "{\"error\":\"internal\"}" };
            defer {
                for (ranges) |info| {
                    allocator.free(info.start_str);
                    allocator.free(info.end_str);
                }
                allocator.free(ranges);
            }

            const response_bans = allocator.alloc(BannedPeerResponse, bans.len) catch
                return .{ .status = 500, .body = "{\"error\":\"internal\"}" };
            defer allocator.free(response_bans);
            for (bans, 0..) |info, i| {
                response_bans[i] = .{
                    .ip = info.ip_str,
                    .source = banSourceString(info.source),
                    .reason = info.reason,
                    .created_at = info.created_at,
                };
            }

            const response_ranges = allocator.alloc(BannedRangeResponse, ranges.len) catch
                return .{ .status = 500, .body = "{\"error\":\"internal\"}" };
            defer allocator.free(response_ranges);
            for (ranges, 0..) |info, i| {
                response_ranges[i] = .{
                    .start = info.start_str,
                    .end = info.end_str,
                    .source = banSourceString(info.source),
                    .created_at = info.created_at,
                };
            }

            return json_response.response(allocator, 200, BannedPeersResponse{
                .individual = response_bans,
                .ranges = response_ranges,
                .total_rules = bl.ruleCount(),
            });
        }

        /// POST /api/v2/transfer/importBanList -- import an ipfilter file.
        /// Accepts either raw body content or form-encoded with file= parameter.
        fn handleImportBanList(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const bl = self.session_manager.ban_list orelse
                return .{ .status = 500, .body = "{\"error\":\"ban list not initialized\"}" };

            const file_data = params.get("file") orelse
                if (params.files.len > 0) params.files[0] else params.body;

            // Determine format from form-encoded format= parameter
            const format_str = params.get("format") orelse "auto";
            const format: ipfilter_parser.Format = if (std.mem.eql(u8, format_str, "dat"))
                .dat
            else if (std.mem.eql(u8, format_str, "p2p"))
                .p2p
            else if (std.mem.eql(u8, format_str, "cidr"))
                .cidr
            else
                .auto;

            const result = ipfilter_parser.parseFile(bl, file_data, format);

            // Signal event loop to enforce bans
            if (self.session_manager.shared_event_loop) |el| {
                el.ban_list_dirty.store(true, .release);
            }

            // Persist to SQLite
            self.session_manager.persistBanList();

            return json_response.response(allocator, 200, ImportBanListResponse{
                .imported = result.imported,
                .errors = result.errors,
            });
        }

        // ── Queue management endpoints (qBittorrent-compatible) ──

        fn handleQueuePrio(self: *const Self, allocator: std.mem.Allocator, params: *const Params, comptime move: anytype) server.Response {
            _ = requireHashes(params) orelse return missing("hashes");
            if (!self.session_manager.queue_manager.config.enabled) {
                return .{ .status = 409, .body = "{\"error\":\"torrent queueing must be enabled\"}" };
            }
            return self.applyToTorrents(allocator, params, move, .{});
        }

        // ── New API endpoints ───────────────────────────────────

        /// GET /api/v2/app/defaultSavePath -- return the default save path as plain text.
        fn handleDefaultSavePath(self: *const Self) server.Response {
            return .{ .body = self.session_manager.default_save_path, .content_type = "text/plain" };
        }

        /// POST /api/v2/app/shutdown -- initiate graceful daemon shutdown.
        ///
        /// Accepts an optional `timeout` parameter (seconds) from either the
        /// request body (form-encoded) or the query string. When omitted, the
        /// daemon's configured `shutdown_timeout` is used. A timeout of 0 means
        /// immediate shutdown with no drain period.
        ///
        /// Sets the event loop into draining mode and requests shutdown so the
        /// main loop exits after in-flight transfers complete (or the deadline
        /// passes). Returns 200 immediately; the actual exit happens
        /// asynchronously.
        fn handleShutdown(self: *const Self, params: *const Params) server.Response {
            const signal = @import("../io/signal.zig");
            const el = self.session_manager.shared_event_loop orelse {
                // No event loop -- just request shutdown directly
                signal.requestShutdown();
                return .{ .body = "Ok.", .content_type = "text/plain" };
            };

            const timeout_str = params.get("timeout");

            const timeout: u32 = if (timeout_str) |s|
                std.fmt.parseInt(u32, s, 10) catch
                    return .{ .status = 400, .body = "{\"error\":\"invalid timeout\"}" }
            else
                el.shutdown_timeout;

            if (timeout == 0) {
                // Immediate shutdown, no drain
                el.running = false;
                signal.requestShutdown();
            } else {
                el.draining = true;
                el.drain_deadline = Clock.realClock().now() + @as(i64, @intCast(timeout));
                signal.requestShutdown();
            }

            return .{ .body = "Ok.", .content_type = "text/plain" };
        }

        /// POST /api/v2/transfer/toggleSpeedLimitsMode — 501 Not Implemented.
        ///
        /// qBittorrent has an "alternative speed limits" feature: a second set of
        /// upload/download rate caps that can be toggled manually or on a schedule
        /// (e.g. lower limits during business hours). Implementing this requires:
        ///   - A second pair of rate-limit values stored in config and persisted
        ///   - A toggle flag (normal vs alternative) with persistence
        ///   - Optional time-based scheduling (cron-style)
        /// Varuna does not have an alt-speed subsystem. Use `setDownloadLimit` /
        /// `setUploadLimit` directly, or automate via `cron` + `varuna-ctl`.
        fn handleToggleSpeedLimitsMode(_: *const Self) server.Response {
            return .{ .status = 501, .body = "{\"error\":\"intentionally unsupported: alternative speed-limit mode is not supported. Use setDownloadLimit/setUploadLimit directly.\"}" };
        }

        /// GET /api/v2/transfer/downloadLimit -- return global download limit as plain text number.
        fn handleGlobalDlLimit(self: *const Self, allocator: std.mem.Allocator) server.Response {
            const limit: u64 = if (self.session_manager.shared_event_loop) |el| el.getGlobalDlLimit() else 0;
            const body = std.fmt.allocPrint(allocator, "{}", .{limit}) catch
                return .{ .status = 500, .body = "0", .content_type = "text/plain" };
            return .{ .body = body, .owned_body = body, .content_type = "text/plain" };
        }

        /// GET /api/v2/transfer/uploadLimit -- return global upload limit as plain text number.
        fn handleGlobalUlLimit(self: *const Self, allocator: std.mem.Allocator) server.Response {
            const limit: u64 = if (self.session_manager.shared_event_loop) |el| el.getGlobalUlLimit() else 0;
            const body = std.fmt.allocPrint(allocator, "{}", .{limit}) catch
                return .{ .status = 500, .body = "0", .content_type = "text/plain" };
            return .{ .body = body, .owned_body = body, .content_type = "text/plain" };
        }

        /// POST /api/v2/transfer/setDownloadLimit -- set global download speed limit.
        fn handleSetGlobalDlLimit(self: *const Self, params: *const Params) server.Response {
            const limit_str = params.get("limit") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing limit\"}" };
            const limit = std.fmt.parseInt(u64, limit_str, 10) catch
                return .{ .status = 400, .body = "{\"error\":\"invalid limit\"}" };
            self.session_manager.setGlobalDlLimit(limit);
            return .{ .body = "Ok.", .content_type = "text/plain" };
        }

        /// POST /api/v2/transfer/setUploadLimit -- set global upload speed limit.
        fn handleSetGlobalUlLimit(self: *const Self, params: *const Params) server.Response {
            const limit_str = params.get("limit") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing limit\"}" };
            const limit = std.fmt.parseInt(u64, limit_str, 10) catch
                return .{ .status = 400, .body = "{\"error\":\"invalid limit\"}" };
            self.session_manager.setGlobalUlLimit(limit);
            return .{ .body = "Ok.", .content_type = "text/plain" };
        }

        fn handleTorrentsRename(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const hash = params.get("hash") orelse return missing("hash");
            const text = std.mem.trim(u8, params.get("name") orelse return missing("name"), " \t\r\n");
            if (text.len == 0) return .{ .status = 409, .body = "{\"error\":\"name cannot be empty\"}" };

            // A name is one line.
            const name = std.mem.replaceOwned(u8, allocator, text, "\r\n", " ") catch
                return .{ .status = 500, .body = "{\"error\":\"internal\"}" };
            defer allocator.free(name);
            std.mem.replaceScalar(u8, name, '\n', ' ');
            std.mem.replaceScalar(u8, name, '\r', ' ');

            self.session_manager.renameTorrent(hash, name) catch |err| {
                return errorResponse(allocator, torrentErrorStatus(err), err);
            };
            return .{ .body = "Ok.", .content_type = "text/plain" };
        }

        /// POST /api/v2/torrents/setAutoManagement: turning it on is 501.
        ///
        /// qBittorrent's "automatic torrent management" moves completed downloads
        /// to category-specific directories and applies category-level save paths
        /// automatically. Implementing this requires:
        ///   - Per-category save path configuration with persistence
        ///   - A post-completion hook that renames/moves files (io_uring)
        ///   - Updating PieceStore file mappings after the move
        /// Varuna does not have an auto-management layer. Use `setLocation` to
        /// move torrents manually, or automate via `varuna-ctl` scripts.
        fn handleTorrentsSetAutoManagement(params: *const Params) server.Response {
            _ = requireHashes(params) orelse return missing("hashes");
            const enable = params.get("enable") orelse return missing("enable");
            // It is always off, so there is nothing to do.
            if (!parseBoolLoose(enable)) return .{ .body = "{\"status\":\"ok\"}" };
            return .{ .status = 501, .body = "{\"error\":\"not implemented: automatic torrent management is not supported. Use setLocation to move torrents manually.\"}" };
        }

        fn handleTorrentsSetForceStart(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const value = params.get("value") orelse return missing("value");
            return self.applyToTorrents(allocator, params, SessionManager.setForceStart, .{parseBoolLoose(value)});
        }

        /// GET /api/v2/torrents/pieceStates -- return piece states as JSON array.
        fn handleTorrentsPieceStates(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const hash = params.get("hash") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing hash\"}" };

            const states = self.session_manager.getPieceStates(allocator, hash) catch |err| switch (err) {
                error.TorrentNotFound => return .{ .status = 404, .body = "{\"error\":\"torrent not found\"}" },
                error.TorrentNotReady => return .{ .body = "[]" },
                else => return .{ .status = 500, .body = "{\"error\":\"internal\"}" },
            };
            defer allocator.free(states);

            return json_response.response(allocator, 200, states);
        }

        /// GET /api/v2/torrents/pieceHashes -- return piece hashes as JSON array of hex strings.
        fn handleTorrentsPieceHashes(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const hash = params.get("hash") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing hash\"}" };

            const hashes = self.session_manager.getPieceHashes(allocator, hash) catch |err| switch (err) {
                error.TorrentNotFound => return .{ .status = 404, .body = "{\"error\":\"torrent not found\"}" },
                error.TorrentNotReady => return .{ .body = "[]" },
                else => return .{ .status = 500, .body = "{\"error\":\"internal\"}" },
            };
            defer {
                for (hashes) |h| allocator.free(h);
                allocator.free(hashes);
            }

            return json_response.response(allocator, 200, hashes);
        }

        /// GET /api/v2/torrents/pieceAvailability -- return peer availability count per piece.
        fn handleTorrentsPieceAvailability(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const hash = params.get("hash") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing hash\"}" };

            const availability = self.session_manager.getPieceAvailability(allocator, hash) catch |err| switch (err) {
                error.TorrentNotFound => return .{ .status = 404, .body = "{\"error\":\"torrent not found\"}" },
                error.TorrentNotReady => return .{ .status = 409, .body = "{\"error\":\"torrent metadata not ready\"}" },
                else => return .{ .status = 500, .body = "{\"error\":\"internal\"}" },
            };
            defer allocator.free(availability);

            return json_response.response(allocator, 200, availability);
        }

        /// POST /api/v2/torrents/renameFile — 501 Not Implemented.
        ///
        /// Varuna intentionally keeps torrent data paths tied to the torrent's
        /// metainfo/storage manifest. Users who want alternate names or a
        /// friendlier library layout should hard-link completed files into a
        /// separate directory tree instead of renaming Varuna-managed files.
        fn handleTorrentsRenameFile(_: *const Self) server.Response {
            return .{ .status = 501, .body = "{\"error\":\"unsupported: Varuna does not rename files inside a torrent. Keep managed files in place and create hard links to completed files in a separate directory tree for alternate names or organization.\"}" };
        }

        /// POST /api/v2/torrents/renameFolder — 501 Not Implemented.
        ///
        /// Folder renames are the recursive version of the same unsupported
        /// storage remapping. Use hard links in a separate tree for alternate
        /// organization.
        fn handleTorrentsRenameFolder(_: *const Self) server.Response {
            return .{ .status = 501, .body = "{\"error\":\"unsupported: Varuna does not rename folders inside a torrent. Keep managed files in place and create hard links to completed files in a separate directory tree for alternate organization.\"}" };
        }

        /// GET /api/v2/torrents/export -- export .torrent file bytes.
        fn handleTorrentsExport(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const hash = params.get("hash") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing hash\"}" };

            self.session_manager.mutex.lock();
            defer self.session_manager.mutex.unlock();

            const session = self.session_manager.sessions.get(hash) orelse
                return .{ .status = 404, .body = "{\"error\":\"torrent not found\"}" };

            if (session.torrent_bytes.len == 0) {
                return .{ .status = 409, .body = "{\"error\":\"no torrent file available (magnet link)\"}" };
            }

            const body = allocator.dupe(u8, session.torrent_bytes) catch
                return .{ .status = 500, .body = "{\"error\":\"internal\"}" };
            return .{ .body = body, .owned_body = body, .content_type = "application/x-bittorrent" };
        }

        /// POST /api/v2/torrents/addPeers -- peers are `IP:port`, separated by `|`,
        /// or by `,` as older versions of varuna-ctl send them.
        fn handleTorrentsAddPeers(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            return self.addPeers(allocator, params) catch |err| errorResponse(allocator, 500, err);
        }

        fn addPeers(self: *const Self, allocator: std.mem.Allocator, params: *const Params) !server.Response {
            const selection = requireHashes(params) orelse return missing("hashes");
            const text = params.get("peers") orelse return missing("peers");

            var peers: std.ArrayList(net.Address) = .empty;
            defer peers.deinit(allocator);
            var total: usize = 0;
            var iter = std.mem.splitAny(u8, text, "|,");
            while (iter.next()) |peer| {
                total += 1;
                const address = SessionManager.parseIpPort(std.mem.trim(u8, peer, " \t\r\n")) orelse continue;
                try peers.append(allocator, address);
            }
            if (peers.items.len == 0) return .{ .status = 400, .body = "{\"error\":\"no valid peers\"}" };

            const hashes = try self.selectTorrents(allocator, selection);
            defer allocator.free(hashes);
            var results: std.json.ArrayHashMap(struct { added: usize, failed: usize }) = .{};
            defer results.deinit(allocator);
            for (hashes) |*hash| {
                const added = self.session_manager.addManualPeers(hash, peers.items) catch continue;
                try results.map.put(allocator, hash, .{ .added = added, .failed = total - added });
            }
            return json_response.response(allocator, 200, results);
        }
    };
}

pub const ApiHandler = ApiHandlerOf(backend.RealIO);

const BuildInfoResponse = struct {
    qt: []const u8 = "N/A",
    libtorrent: []const u8 = "N/A",
    boost: []const u8 = "N/A",
    openssl: []const u8 = "N/A",
    zlib: []const u8 = "N/A",
    platform: []const u8 = @tagName(@import("builtin").os.tag),
    bitness: u8 = @bitSizeOf(usize),
};

const TransferInfoResponse = struct {
    connection_status: []const u8 = "connected",
    dht_nodes: usize,
    dl_info_speed: u64,
    up_info_speed: u64,
    dl_info_data: u64,
    up_info_data: u64,
    dl_rate_limit: u64,
    up_rate_limit: u64,
    last_external_address_v4: []const u8 = "",
    last_external_address_v6: []const u8 = "",
};

const PreferencesResponse = struct {
    dl_limit: u64,
    up_limit: u64,
    alt_dl_limit: u8 = 0,
    alt_up_limit: u8 = 0,
    save_path: json_response.Text,
    temp_path: []const u8 = "",
    temp_path_enabled: bool = false,
    queueing_enabled: bool,
    max_active_downloads: i32,
    max_active_torrents: i32,
    max_active_uploads: i32,
    max_active_checking_torrents: u8 = 1,
    listen_port: u16,
    random_port: bool = false,
    upnp: bool = false,
    upnp_lease_duration: u8 = 0,
    bittorrent_protocol: u8 = 0,
    utp_tcp_mixed_mode: u8 = 0,
    current_network_interface: []const u8 = "",
    current_interface_address: []const u8 = "",
    announce_ip: []const u8 = "",
    reannounce_when_address_changed: bool = false,
    max_connec: u16 = 500,
    max_connec_per_torrent: u16 = 100,
    max_uploads: i8 = -1,
    max_uploads_per_torrent: i8 = -1,
    enable_multi_connections_from_same_ip: bool = false,
    outgoing_ports_min: u8 = 0,
    outgoing_ports_max: u8 = 0,
    limit_lan_peers: bool = true,
    limit_tcp_overhead: bool = false,
    limit_utp_rate: bool = true,
    peer_tos: u8 = 0,
    socket_backlog_size: u8 = 30,
    send_buffer_watermark: u16 = 500,
    send_buffer_low_watermark: u8 = 10,
    send_buffer_watermark_factor: u8 = 50,
    max_concurrent_http_announces: u8 = 50,
    request_queue_size: u16 = 500,
    stop_tracker_timeout: u8 = 5,
    max_ratio_enabled: bool,
    max_ratio: json_response.Fixed4,
    max_ratio_act: u8,
    max_seeding_time_enabled: bool,
    max_seeding_time: i64,
    auto_tmm_enabled: bool = false,
    save_resume_data_interval: u8 = 60,
    start_paused_enabled: bool = false,
    add_stopped_enabled: bool = false,
    max_inactive_seeding_time_enabled: bool = false,
    max_inactive_seeding_time: i8 = -1,
    torrent_content_layout: []const u8 = "Original",
    dht: bool,
    pex: bool,
    lsd: bool = false,
    encryption: u8,
    anonymous_mode: bool = false,
    enable_utp: bool,
    outgoing_tcp: bool,
    outgoing_utp: bool,
    incoming_tcp: bool,
    incoming_utp: bool,
    transport_disposition: u8,
    piece_cache_enabled: u8,
    web_seed_max_request_bytes: u32,
    ip_filter_enabled: bool = false,
    ip_filter_path: []const u8 = "",
    ip_filter_trackers: bool = false,
    banned_IPs: []const u8,
};

const TorrentFileResponse = struct {
    index: usize,
    id: usize,
    name: json_response.Text,
    size: u64,
    progress: json_response.Fixed4,
    priority: u8,
    availability: json_response.Fixed4,
    is_seed: bool,
    piece_range: [2]u32,
};

const TorrentTrackerResponse = struct {
    url: json_response.Text,
    status: u8,
    tier: i32,
    num_peers: i64,
    num_seeds: i64,
    num_leeches: i64,
    num_downloaded: i64,
    msg: []const u8 = "",

    fn init(tracker: anytype) TorrentTrackerResponse {
        return .{
            .url = json_response.text(tracker.url),
            .status = tracker.status,
            .tier = tracker.tier,
            .num_peers = tracker.num_peers,
            .num_seeds = tracker.num_seeds,
            .num_leeches = tracker.num_leeches,
            .num_downloaded = tracker.num_downloaded,
            .msg = tracker.msg,
        };
    }

    fn peerSource(name: []const u8, enabled: bool, is_private: bool) TorrentTrackerResponse {
        return .{
            .url = json_response.text(name),
            .status = if (enabled and !is_private) 2 else 0,
            .tier = -1,
            .num_peers = 0,
            .num_seeds = 0,
            .num_leeches = 0,
            .num_downloaded = 0,
            .msg = if (is_private) "This torrent is private" else "",
        };
    }
};

const TorrentPropertiesResponse = struct {
    save_path: json_response.Text,
    download_path: []const u8 = "",
    creation_date: i64,
    piece_size: i64,
    comment: json_response.Text,
    created_by: json_response.Text,
    total_size: i64,
    pieces_have: u32,
    pieces_num: i64,
    dl_speed: u64,
    dl_speed_avg: i64,
    up_speed: u64,
    up_speed_avg: i64,
    dl_limit: i64,
    up_limit: i64,
    eta: u64,
    progress: json_response.Fixed4,
    has_metadata: bool,
    private: ?bool,
    hash: []const u8,
    infohash_v1: []const u8,
    infohash_v2: []const u8,
    name: json_response.Text,
    ratio: json_response.Fixed4,
    share_ratio: json_response.Fixed4,
    time_elapsed: i64,
    time_active: i64,
    seeding_time: i64,
    nb_connections: u16,
    nb_connections_limit: u32,
    peers: u32,
    peers_total: u32,
    seeds: u32,
    seeds_total: u32,
    last_seen: i8 = -1,
    reannounce: i64,
    addition_date: i64,
    completion_date: i64,
    total_downloaded: u64,
    total_downloaded_session: u64,
    total_uploaded: u64,
    total_uploaded_session: u64,
    total_wasted: u64,
    availability: json_response.Fixed4,
    popularity: json_response.Fixed4,
    is_private: bool,
    seq_dl: bool,
    super_seeding: u8,
    web_seeds_count: u32,
    partial_seed: bool,
    ratio_limit: json_response.Fixed4,
    seeding_time_limit: i64,
};

const MoveStartedResponse = struct {
    id: session_manager_mod.MoveJobId,
};

const MoveStatusResponse = struct {
    id: session_manager_mod.MoveJobId,
    state: []const u8,
    bytes_copied: u64,
    total_bytes: u64,
    files_done: u32,
    total_files: u32,
    used_rename: bool,
    @"error": json_response.Text,
};

const ConnDiagnosticsResponse = struct {
    connection_attempts: u64,
    connection_failures: u64,
    timeout_failures: u64,
    refused_failures: u64,
    peers_connected: u16,
    peers_half_open: u16,
    dht_enabled: bool,
    dht_bootstrapped: bool,
    dht_bootstrap_pending: bool,
    dht_nodes: usize,
    dht_registered_searches: usize,
    dht_registered_searches_done: usize,
    dht_active_lookups: usize,
    dht_pending_queries: usize,
    dht_send_queue_len: usize,
    dht_peer_result_queue_len: usize,
    utp_send_queue_len: usize,
    utp_send_pending: bool,
    web_seed_idle: usize,
    web_seed_active: usize,
    web_seed_backoff: usize,
    web_seed_disabled: usize,
    web_seed_active_requests: usize,
    web_seed_downloading_slots: usize,
    web_seed_hashing_slots: usize,
    web_seed_bytes_downloaded: u64,
    web_seed_failed_requests: u64,
    dht_search_registered: bool,
    dht_search_done: bool,
    dht_active_lookup_for_hash: bool,
};

const WebSeedResponse = struct {
    url: json_response.Text,
};

const UnbanPeersResponse = struct {
    removed: usize,
};

const ImportBanListResponse = struct {
    imported: usize,
    errors: usize,
};

const BannedPeerResponse = struct {
    ip: []const u8,
    source: []const u8,
    reason: ?[]const u8,
    created_at: i64,
};

const BannedRangeResponse = struct {
    start: []const u8,
    end: []const u8,
    source: []const u8,
    created_at: i64,
};

const BannedPeersResponse = struct {
    individual: []const BannedPeerResponse,
    ranges: []const BannedRangeResponse,
    total_rules: usize,
};

fn banSourceString(source: BanList.BanSource) []const u8 {
    return if (source == .manual) "manual" else "ipfilter";
}

fn serializeTorrentInfo(allocator: std.mem.Allocator, json: *std.ArrayList(u8), stat: TorrentSession.Stats) !void {
    return compat.serializeTorrentJson(allocator, json, stat, true);
}

/// The preferences that a request sets. Clients may send others, which are ignored.
const PreferencesUpdate = struct {
    dl_limit: ?u64 = null,
    up_limit: ?u64 = null,
    max_ratio_enabled: ?bool = null,
    max_ratio: ?f64 = null,
    max_ratio_act: ?u8 = null,
    max_seeding_time_enabled: ?bool = null,
    max_seeding_time: ?i64 = null,
    queueing_enabled: ?bool = null,
    max_active_downloads: ?i32 = null,
    max_active_uploads: ?i32 = null,
    max_active_torrents: ?i32 = null,
    dht: ?bool = null,
    pex: ?bool = null,
    enable_utp: ?bool = null,
    outgoing_tcp: ?bool = null,
    outgoing_utp: ?bool = null,
    incoming_tcp: ?bool = null,
    incoming_utp: ?bool = null,
    transport_disposition: ?u8 = null,
    web_seed_max_request_bytes: ?u32 = null,
    /// Addresses and ranges, one per line.
    banned_IPs: ?[]const u8 = null,

    /// Reads JSON, sent in the field `json` or as the whole body, or form fields.
    /// On failure `problem` names the field.
    fn parse(arena: std.mem.Allocator, params: *const Params, problem: *[]const u8) !PreferencesUpdate {
        const body = std.mem.trim(u8, params.body, " \t\r\n");
        if (params.get("json") orelse if (params_mod.looksLikeJson(body)) body else null) |json| {
            return std.json.parseFromSliceLeaky(PreferencesUpdate, arena, json, .{ .ignore_unknown_fields = true });
        }
        var update: PreferencesUpdate = .{};
        inline for (comptime std.meta.fieldNames(PreferencesUpdate)) |name| {
            if (params.get(name)) |text| {
                problem.* = name;
                const Value = @typeInfo(@FieldType(PreferencesUpdate, name)).optional.child;
                @field(update, name) = switch (Value) {
                    bool => try parseBoolPreference(text),
                    f64 => try std.fmt.parseFloat(f64, text),
                    []const u8 => text,
                    else => try std.fmt.parseInt(Value, text, 10),
                };
            }
        }
        return update;
    }
};

/// Build a `server.Response` carrying a JSON error body.
/// `owned_body` is set so the caller's arena or response-send path can free it.
fn errorResponse(allocator: std.mem.Allocator, status: u16, err: anyerror) server.Response {
    return json_response.errorMessage(allocator, status, @errorName(err));
}

/// Extract a torrent hash from the request body.  Tries `hashes` first (the
/// multi-torrent key used by most qBittorrent endpoints), then falls back to
/// the single-torrent `hash` key.
fn requireHashes(params: *const Params) ?[]const u8 {
    return params.get("hashes") orelse params.get("hash");
}

fn missing(comptime name: []const u8) server.Response {
    return .{ .status = 400, .body = "{\"error\":\"missing " ++ name ++ "\"}" };
}

/// The status for an error about one torrent.
fn torrentErrorStatus(err: anyerror) u16 {
    return switch (err) {
        error.TorrentNotFound => 404,
        error.OutOfMemory => 500,
        else => 409,
    };
}

fn matchesHashSelection(selected_hashes: ?[]const [40]u8, hash: [40]u8) bool {
    const hashes = selected_hashes orelse return true;
    for (hashes) |selected| {
        if (std.mem.eql(u8, selected[0..], hash[0..])) return true;
    }
    return false;
}

/// An unknown filter matches everything, as in qBittorrent.
fn matchesInfoFilter(stat: TorrentSession.Stats, filter: []const u8) bool {
    const Filter = enum {
        all,
        downloading,
        seeding,
        completed,
        stopped,
        paused,
        running,
        resumed,
        active,
        inactive,
        stalled,
        stalled_uploading,
        stalled_downloading,
        checking,
        moving,
        errored,
    };
    const running = stat.state == .downloading or stat.state == .seeding;
    const complete = stat.progress >= 1.0 or stat.state == .seeding;
    const stopped = stat.state == .paused or stat.state == .stopped;
    const failed = stat.state == .@"error";
    const active = stat.state == .metadata_fetching or
        (running and (stat.force_start or stat.download_speed > 0 or stat.upload_speed > 0));
    const state = compat.torrentStateString(stat);
    const stalled_up = std.mem.eql(u8, state, "stalledUP");
    const stalled_down = std.mem.eql(u8, state, "stalledDL");

    return switch (std.meta.stringToEnum(Filter, filter) orelse .all) {
        .all => true,
        .downloading => !complete and !failed,
        .seeding => complete and !stopped and !failed,
        .completed => complete,
        .stopped, .paused => stopped,
        .running, .resumed => !stopped,
        .active => active,
        .inactive => !active,
        .stalled => stalled_up or stalled_down,
        .stalled_uploading => stalled_up,
        .stalled_downloading => stalled_down,
        .checking => stat.state == .checking,
        .moving => stat.moving,
        .errored => failed,
    };
}

/// An empty category means the torrents without one. The same goes for tags.
fn matchesCategory(stat: TorrentSession.Stats, category: ?[]const u8) bool {
    return std.mem.eql(u8, stat.category, category orelse return true);
}

fn matchesTag(stat: TorrentSession.Stats, tag: ?[]const u8) bool {
    const wanted = tag orelse return true;
    if (wanted.len == 0) return stat.tags.len == 0;

    var iter = std.mem.splitScalar(u8, stat.tags, ',');
    while (iter.next()) |raw_tag| {
        const current = std.mem.trim(u8, raw_tag, " ");
        if (std.mem.eql(u8, current, wanted)) return true;
    }
    return false;
}

fn parseOptionalI64(params: *const Params, key: []const u8) ?i64 {
    const value = params.get(key) orelse return null;
    return std.fmt.parseInt(i64, value, 10) catch null;
}

fn parseBoolLoose(value: []const u8) bool {
    return parseBoolPreference(value) catch false;
}

/// null when the value is missing or not a boolean.
fn parseBoolParam(params: *const Params, name: []const u8) ?bool {
    return parseBoolPreference(params.get(name) orelse return null) catch null;
}

/// Bytes per second. qBittorrent and its clients also write "no limit" as -1.
fn parseLimit(text: []const u8) !u64 {
    return @intCast(@max(0, try std.fmt.parseInt(i64, text, 10)));
}

/// `nan` and `inf` are valid floats but not valid JSON.
fn parseRatioLimit(text: []const u8) !f64 {
    const ratio = try std.fmt.parseFloat(f64, text);
    return if (std.math.isFinite(ratio)) ratio else error.InvalidRatio;
}

const PageWindow = struct {
    start: usize,
    end: usize,
};

/// A negative offset counts from the end. An offset outside the list means 0,
/// and a limit of 0 or less means no limit, as in qBittorrent.
fn pagedWindow(len: usize, offset: i64, limit: i64) PageWindow {
    const distance = @abs(offset);
    var start: usize = 0;
    if (offset > 0 and distance < len) start = @intCast(distance);
    if (offset < 0 and distance <= len) start = len - @as(usize, @intCast(distance));
    const count: usize = if (limit > 0) @intCast(@min(@abs(limit), len - start)) else len - start;
    return .{ .start = start, .end = start + count };
}

test "a page stays inside the list" {
    const limits = std.math.maxInt(i64);
    const cases = [_]struct { i64, i64, usize, usize }{
        .{ 0, 0, 0, 5 },
        .{ 1, 2, 1, 3 },
        .{ -2, -1, 3, 5 },
        .{ 5, 1, 0, 1 },
        .{ -6, 9, 0, 5 },
        .{ limits, limits, 0, 5 },
        .{ std.math.minInt(i64), std.math.minInt(i64), 0, 5 },
    };
    for (cases) |case| {
        const offset, const limit, const start, const end = case;
        try std.testing.expectEqual(PageWindow{ .start = start, .end = end }, pagedWindow(5, offset, limit));
    }
    try std.testing.expectEqual(PageWindow{ .start = 0, .end = 0 }, pagedWindow(0, -1, 1));
}

/// Sort by a field of the reply. The hash decides between equal values.
fn sortTorrentStats(items: []TorrentSession.Stats, key: []const u8, reverse: bool) error{InvalidSortKey}!void {
    const field = std.meta.stringToEnum(SortKey, key) orelse
        return if (items.len > 0) error.InvalidSortKey;

    const SortCtx = struct {
        field: SortKey,
        reverse: bool,

        fn lessThan(ctx: @This(), lhs: TorrentSession.Stats, rhs: TorrentSession.Stats) bool {
            var order = compareTorrentStats(ctx.field, lhs, rhs);
            if (order == .eq) order = std.mem.order(u8, &lhs.info_hash_hex, &rhs.info_hash_hex);
            return if (ctx.reverse) order == .gt else order == .lt;
        }
    };
    std.mem.sort(TorrentSession.Stats, items, SortCtx{ .field = field, .reverse = reverse }, SortCtx.lessThan);
}

const SortKey = enum {
    // Text.
    name,
    hash,
    infohash_v1,
    infohash_v2,
    magnet_uri,
    state,
    category,
    tags,
    save_path,
    content_path,
    root_path,
    tracker,
    comment,
    created_by,
    // Numbers.
    size,
    total_size,
    progress,
    dlspeed,
    upspeed,
    priority,
    num_seeds,
    num_complete,
    num_leechs,
    num_incomplete,
    ratio,
    popularity,
    eta,
    seq_dl,
    f_l_piece_prio,
    force_start,
    super_seeding,
    private,
    has_metadata,
    added_on,
    creation_date,
    completion_on,
    trackers_count,
    dl_limit,
    up_limit,
    downloaded,
    downloaded_session,
    uploaded,
    uploaded_session,
    amount_left,
    completed,
    piece_size,
    pieces_num,
    pieces_have,
    connections_count,
    connections_limit,
    total_wasted,
    ratio_limit,
    seeding_time_limit,
    max_ratio,
    max_seeding_time,
    availability,
    last_activity,
    seeding_time,
    time_active,
    reannounce,
    reannounce_in,
    // The same for every torrent in varuna.
    auto_tmm,
    download_path,
    seen_complete,
    inactive_seeding_time_limit,
    max_inactive_seeding_time,
};

fn compareTorrentStats(key: SortKey, lhs: TorrentSession.Stats, rhs: TorrentSession.Stats) std.math.Order {
    if (sortText(key, &lhs)) |text| return std.mem.order(u8, text, sortText(key, &rhs).?);
    return std.math.order(sortNumber(key, &lhs), sortNumber(key, &rhs));
}

fn sortText(key: SortKey, stat: *const TorrentSession.Stats) ?[]const u8 {
    return switch (key) {
        .name => stat.name,
        .hash, .infohash_v1, .magnet_uri => &stat.info_hash_hex,
        .infohash_v2 => if (stat.info_hash_v2) |*hash| hash else "",
        .state => compat.torrentStateString(stat.*),
        .category => stat.category,
        .tags => stat.tags,
        .save_path => stat.save_path,
        .content_path => stat.content_name,
        .root_path => stat.root_name,
        .tracker => if (stat.trackers.len > 0) stat.trackers[0] else "",
        .comment => stat.comment,
        .created_by => stat.created_by,
        else => null,
    };
}

fn sortNumber(key: SortKey, stat: *const TorrentSession.Stats) f64 {
    return switch (key) {
        .size => toF64(compat.wantedSize(stat.*)),
        .total_size => toF64(stat.total_size),
        .progress => stat.progress,
        .dlspeed => toF64(stat.download_speed),
        .upspeed => toF64(stat.upload_speed),
        .priority => toF64(stat.queue_position),
        .num_seeds, .num_complete => toF64(stat.scrape_complete),
        .num_leechs, .connections_count => toF64(stat.peers_connected),
        .num_incomplete => toF64(stat.scrape_incomplete),
        .ratio => stat.ratio,
        .popularity => stat.popularity,
        .eta => toF64(stat.eta orelse compat.unknown_eta),
        .seq_dl => toF64(@intFromBool(stat.sequential_download)),
        .f_l_piece_prio => toF64(@intFromBool(stat.first_last_piece_prio)),
        .force_start => toF64(@intFromBool(stat.force_start)),
        .super_seeding => toF64(@intFromBool(stat.super_seeding)),
        .private => toF64(@intFromBool(stat.is_private)),
        .has_metadata => toF64(@intFromBool(stat.has_metadata)),
        .added_on => toF64(stat.added_on),
        .time_active => -toF64(stat.added_on),
        .creation_date => toF64(stat.creation_date orelse -1),
        .completion_on => toF64(stat.completion_on),
        .trackers_count => toF64(stat.trackers.len),
        .dl_limit => toF64(stat.dl_limit),
        .up_limit => toF64(stat.ul_limit),
        .downloaded, .downloaded_session => toF64(stat.total_downloaded),
        .uploaded, .uploaded_session => toF64(stat.total_uploaded),
        .amount_left => toF64(compat.wantedSize(stat.*) -| stat.bytes_downloaded),
        .completed => toF64(stat.bytes_downloaded),
        .piece_size => toF64(stat.piece_size),
        .pieces_num => toF64(stat.pieces_total),
        .pieces_have => toF64(stat.pieces_have),
        .connections_limit => toF64(stat.connections_limit),
        .total_wasted => toF64(stat.total_wasted),
        .ratio_limit => stat.ratio_limit,
        .seeding_time_limit => toF64(stat.seeding_time_limit),
        .max_ratio => stat.max_ratio,
        .max_seeding_time => toF64(stat.max_seeding_time),
        .availability => stat.availability,
        .last_activity => toF64(stat.last_activity),
        .seeding_time => toF64(stat.seeding_time),
        .reannounce, .reannounce_in => toF64(stat.reannounce_in),
        else => 0,
    };
}

fn toF64(value: anytype) f64 {
    return @floatFromInt(value);
}

fn parseRid(params: *const Params) u64 {
    return std.fmt.parseInt(u64, params.get("rid") orelse return 0, 10) catch 0;
}

fn parseBoolPreference(value: []const u8) error{InvalidBoolean}!bool {
    if (std.ascii.eqlIgnoreCase(value, "true") or std.mem.eql(u8, value, "1")) return true;
    if (std.ascii.eqlIgnoreCase(value, "false") or std.mem.eql(u8, value, "0")) return false;
    return error.InvalidBoolean;
}

fn expectRequireHashes(body: []const u8, expected: []const u8) !void {
    var params = try Params.parse(std.testing.allocator, .{ .method = "POST", .path = "/", .body = body });
    defer params.deinit();
    try std.testing.expectEqualStrings(expected, requireHashes(&params).?);
}

fn expectNoRequireHashes(body: []const u8) !void {
    var params = try Params.parse(std.testing.allocator, .{ .method = "POST", .path = "/", .body = body });
    defer params.deinit();
    try std.testing.expect(requireHashes(&params) == null);
}

test "parseBoolPreference accepts booleans and rejects garbage" {
    try std.testing.expect(try parseBoolPreference("true"));
    try std.testing.expect(!(try parseBoolPreference("0")));
    try std.testing.expectError(error.InvalidBoolean, parseBoolPreference("maybe"));
}

fn expectPreferences(body: []const u8, expected: PreferencesUpdate) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var params = try Params.parse(std.testing.allocator, .{ .method = "POST", .path = "/", .body = body });
    defer params.deinit();
    var problem: []const u8 = "";
    try std.testing.expectEqualDeep(expected, try PreferencesUpdate.parse(arena.allocator(), &params, &problem));
}

test "every preference can be set by JSON and by form" {
    inline for (comptime std.meta.fieldNames(PreferencesUpdate)) |name| {
        const text, const json, const value = switch (@typeInfo(@FieldType(PreferencesUpdate, name)).optional.child) {
            bool => .{ "true", "true", true },
            f64 => .{ "2.5", "2.5", 2.5 },
            []const u8 => .{ "1.2.3.4", "\"1.2.3.4\"", "1.2.3.4" },
            else => .{ "3", "3", 3 },
        };
        var expected: PreferencesUpdate = .{};
        @field(expected, name) = value;
        const object = "{\"" ++ name ++ "\":" ++ json ++ ",\"unknown\":[1]}";
        try expectPreferences(name ++ "=" ++ text ++ "&unknown=1", expected);
        try expectPreferences(object, expected);
        try expectPreferences("json=" ++ object, expected);
    }
}

test "a bad preference is named" {
    var params = try Params.parse(std.testing.allocator, .{ .method = "POST", .path = "/", .body = "dl_limit=1&dht=perhaps" });
    defer params.deinit();
    var problem: []const u8 = "";
    try std.testing.expectError(error.InvalidBoolean, PreferencesUpdate.parse(std.testing.allocator, &params, &problem));
    try std.testing.expectEqualStrings("dht", problem);
}

// ── requireHashes helper tests ──────────────────────────

test "requireHashes returns hashes param" {
    try expectRequireHashes("hashes=abc123&deleteFiles=false", "abc123");
}

test "requireHashes falls back to hash param" {
    try expectRequireHashes("hash=def456", "def456");
}

test "requireHashes prefers hashes over hash" {
    try expectRequireHashes("hashes=first&hash=second", "first");
}

test "requireHashes returns null when neither present" {
    try expectNoRequireHashes("other=value");
}

test "requireHashes returns null for empty body" {
    try expectNoRequireHashes("");
}

// ── errorResponse helper tests ──────────────────────────

test "rpc json body helper serializes structured response bodies" {
    const body = try json_response.alloc(std.testing.allocator, .{
        .status = "ok",
        .message = "file \"ready\"",
    });
    defer std.testing.allocator.free(body);

    try std.testing.expectEqualStrings("{\"status\":\"ok\",\"message\":\"file \\\"ready\\\"\"}", body);
}

test "preferences response serializes structured body with qBittorrent field types" {
    const body = try json_response.alloc(std.testing.allocator, PreferencesResponse{
        .dl_limit = 100,
        .up_limit = 200,
        .save_path = json_response.text("/tmp/varuna \"test\""),
        .listen_port = 6881,
        .queueing_enabled = true,
        .max_active_downloads = 3,
        .max_active_torrents = -1,
        .max_active_uploads = 2,
        .max_ratio_enabled = true,
        .max_ratio = .{ .value = 2.5 },
        .max_ratio_act = 1,
        .max_seeding_time_enabled = false,
        .max_seeding_time = -1,
        .dht = true,
        .pex = false,
        .encryption = 0,
        .enable_utp = true,
        .outgoing_tcp = true,
        .outgoing_utp = true,
        .incoming_tcp = true,
        .incoming_utp = false,
        .transport_disposition = 7,
        .piece_cache_enabled = 1,
        .web_seed_max_request_bytes = 4096,
        .banned_IPs = "192.0.2.1\n198.51.100.0/24",
    });
    defer std.testing.allocator.free(body);

    try std.testing.expect(std.mem.indexOf(u8, body, "\"save_path\":\"/tmp/varuna \\\"test\\\"\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"queueing_enabled\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"max_ratio\":2.5000") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"max_active_torrents\":-1") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"piece_cache_enabled\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"banned_IPs\":\"192.0.2.1\\n198.51.100.0/24\"") != null);
}

test "errorResponse formats error message" {
    const resp = errorResponse(std.testing.allocator, 404, error.TorrentNotFound);
    if (resp.owned_body) |body| {
        defer std.testing.allocator.free(body);
        try std.testing.expectEqualStrings("{\"error\":\"TorrentNotFound\"}", body);
        try std.testing.expectEqual(@as(u16, 404), resp.status);
    }
}

test "errorResponse uses correct status code" {
    const resp = errorResponse(std.testing.allocator, 500, error.OutOfMemory);
    if (resp.owned_body) |body| {
        defer std.testing.allocator.free(body);
        try std.testing.expectEqual(@as(u16, 500), resp.status);
    }
}

// ── serializeTorrentInfo tests ───────────────────────────

test "serializeTorrentInfo produces valid JSON object" {
    const allocator = std.testing.allocator;
    var json = std.ArrayList(u8).empty;
    defer json.deinit(allocator);

    const stat = TorrentSession.Stats{
        .state = .downloading,
        .progress = 0.5,
        .download_speed = 1024000,
        .upload_speed = 512000,
        .pieces_have = 50,
        .pieces_total = 100,
        .total_size = 1048576,
        .bytes_downloaded = 524288,
        .bytes_uploaded = 262144,
        .peers_connected = 5,
        .name = "test_torrent",
        .info_hash_hex = "abcdef0123456789abcdef0123456789abcdef01".*,
        .save_path = "/downloads",
        .content_name = "test_torrent",
        .added_on = 1000000,
        .has_metadata = true,
    };

    try serializeTorrentInfo(allocator, &json, stat);

    const body = json.items;
    // Must start with { and end with }
    try std.testing.expect(body.len > 0);
    try std.testing.expectEqual(@as(u8, '{'), body[0]);
    try std.testing.expectEqual(@as(u8, '}'), body[body.len - 1]);

    // Must contain required qBittorrent fields
    try std.testing.expect(std.mem.indexOf(u8, body, "\"name\":\"test_torrent\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"hash\":\"abcdef0123456789abcdef0123456789abcdef01\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"state\":\"downloading\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"progress\":0.5000") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"dlspeed\":1024000") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"upspeed\":512000") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"total_size\":1048576") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"save_path\":\"/downloads\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"content_path\":\"/downloads/test_torrent\"") != null);
}

test "serializeTorrentInfo gives a completed torrent a seeding state" {
    const allocator = std.testing.allocator;
    var json = std.ArrayList(u8).empty;
    defer json.deinit(allocator);

    const stat = TorrentSession.Stats{
        .state = .downloading,
        .progress = 1.0,
        .name = "completed_torrent",
        .info_hash_hex = "1111111111111111111111111111111111111111".*,
        .save_path = "/data",
    };

    try serializeTorrentInfo(allocator, &json, stat);
    const body = json.items;

    try std.testing.expect(std.mem.indexOf(u8, body, "\"state\":\"stalledUP\"") != null);
    // completion_on should be set (not -1) when progress >= 1.0
    try std.testing.expect(std.mem.indexOf(u8, body, "\"completion_on\":-1") == null);
}

test "serializeTorrentInfo includes seeding-related fields" {
    const allocator = std.testing.allocator;
    var json = std.ArrayList(u8).empty;
    defer json.deinit(allocator);

    const stat = TorrentSession.Stats{
        .state = .seeding,
        .progress = 1.0,
        .sequential_download = true,
        .is_private = true,
        .has_metadata = true,
        .super_seeding = true,
        .name = "private_torrent",
        .info_hash_hex = "2222222222222222222222222222222222222222".*,
        .save_path = "/data",
        .ratio = 2.5,
        .category = "movies",
        .tags = "hd,favorite",
    };

    try serializeTorrentInfo(allocator, &json, stat);
    const body = json.items;

    try std.testing.expect(std.mem.indexOf(u8, body, "\"seq_dl\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"private\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"super_seeding\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"category\":\"movies\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tags\":\"hd,favorite\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"ratio\":2.5000") != null);
}

test "serializeTorrentInfo escapes special characters in name" {
    const allocator = std.testing.allocator;
    var json = std.ArrayList(u8).empty;
    defer json.deinit(allocator);

    const stat = TorrentSession.Stats{
        .state = .downloading,
        .progress = 0.0,
        .name = "file \"with\" quotes",
        .info_hash_hex = "3333333333333333333333333333333333333333".*,
        .save_path = "/path/to/dir",
    };

    try serializeTorrentInfo(allocator, &json, stat);
    const body = json.items;

    // Quotes in name must be escaped for valid JSON
    try std.testing.expect(std.mem.indexOf(u8, body, "\\\"with\\\"") != null);
}

test "serializeTorrentInfo computes amount_left correctly" {
    const allocator = std.testing.allocator;
    var json = std.ArrayList(u8).empty;
    defer json.deinit(allocator);

    const stat = TorrentSession.Stats{
        .state = .downloading,
        .progress = 0.75,
        .total_size = 1000,
        .bytes_downloaded = 750,
        .name = "partial",
        .info_hash_hex = "4444444444444444444444444444444444444444".*,
        .save_path = "/dl",
    };

    try serializeTorrentInfo(allocator, &json, stat);
    const body = json.items;

    // amount_left = total_size - bytes_downloaded = 250
    try std.testing.expect(std.mem.indexOf(u8, body, "\"amount_left\":250") != null);
}

test "serializeTorrentInfo includes v2 info hash when present" {
    const allocator = std.testing.allocator;
    var json = std.ArrayList(u8).empty;
    defer json.deinit(allocator);

    var v2_hash: [32]u8 = undefined;
    for (&v2_hash, 0..) |*b, i| b.* = @intCast(i);

    const stat = TorrentSession.Stats{
        .state = .downloading,
        .progress = 0.0,
        .name = "v2_torrent",
        .info_hash_hex = "5555555555555555555555555555555555555555".*,
        .info_hash_v2 = v2_hash,
        .save_path = "/dl",
    };

    try serializeTorrentInfo(allocator, &json, stat);
    const body = json.items;

    // v2 hash should be the 64-char hex representation
    try std.testing.expect(std.mem.indexOf(u8, body, "\"infohash_v2\":\"000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"infohash_v1\":\"5555555555555555555555555555555555555555\"") != null);

    json.clearRetainingCapacity();
    var pure_v2 = stat;
    pure_v2.info_hash_hex = "000102030405060708090a0b0c0d0e0f10111213".*;
    try serializeTorrentInfo(allocator, &json, pure_v2);
    try std.testing.expect(std.mem.indexOf(u8, json.items, "\"infohash_v1\":\"\"") != null);
}

test "serializeTorrentInfo omits v2 info hash for pure v1 torrent" {
    const allocator = std.testing.allocator;
    var json = std.ArrayList(u8).empty;
    defer json.deinit(allocator);

    const stat = TorrentSession.Stats{
        .state = .downloading,
        .progress = 0.0,
        .name = "v1_torrent",
        .info_hash_hex = "6666666666666666666666666666666666666666".*,
        .info_hash_v2 = null,
        .save_path = "/dl",
    };

    try serializeTorrentInfo(allocator, &json, stat);
    const body = json.items;

    // v2 hash should be empty string for pure v1
    try std.testing.expect(std.mem.indexOf(u8, body, "\"infohash_v2\":\"\"") != null);
}

test "serializeTorrentInfo includes magnet_uri field" {
    const allocator = std.testing.allocator;
    var json = std.ArrayList(u8).empty;
    defer json.deinit(allocator);

    const stat = TorrentSession.Stats{
        .state = .downloading,
        .progress = 0.0,
        .name = "magnet_test",
        .info_hash_hex = "7777777777777777777777777777777777777777".*,
        .save_path = "/dl",
        .trackers = &.{"http://tracker.example.com/announce"},
    };

    try serializeTorrentInfo(allocator, &json, stat);
    const body = json.items;

    // Must contain a magnet URI with the info hash
    try std.testing.expect(std.mem.indexOf(u8, body, "\"magnet_uri\":\"magnet:?xt=urn:btih:7777777777777777777777777777777777777777") != null);
}

test "serializeTorrentInfo includes queue position and share limits" {
    const allocator = std.testing.allocator;
    var json = std.ArrayList(u8).empty;
    defer json.deinit(allocator);

    const stat = TorrentSession.Stats{
        .state = .queued,
        .progress = 0.3,
        .name = "queued_torrent",
        .info_hash_hex = "8888888888888888888888888888888888888888".*,
        .save_path = "/dl",
        .queue_position = 3,
        .ratio_limit = 1.5,
        .seeding_time_limit = 7200,
    };

    try serializeTorrentInfo(allocator, &json, stat);
    const body = json.items;

    try std.testing.expect(std.mem.indexOf(u8, body, "\"priority\":3") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"ratio_limit\":1.5000") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"seeding_time_limit\":7200") != null);
}

test "serializeTorrentInfo handles zero-size torrent" {
    const allocator = std.testing.allocator;
    var json = std.ArrayList(u8).empty;
    defer json.deinit(allocator);

    const stat = TorrentSession.Stats{
        .state = .downloading,
        .progress = 0.0,
        .total_size = 0,
        .has_metadata = true,
        .bytes_downloaded = 0,
        .name = "empty",
        .info_hash_hex = "9999999999999999999999999999999999999999".*,
        .save_path = "/dl",
    };

    try serializeTorrentInfo(allocator, &json, stat);
    const body = json.items;

    // amount_left should be 0 when total_size is 0
    try std.testing.expect(std.mem.indexOf(u8, body, "\"amount_left\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"total_size\":0") != null);
}
