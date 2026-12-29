const std = @import("std");
const StatusLog = @import("../runtime/status_log.zig");
const server = @import("server.zig");
const metrics = @import("metrics.zig");
const health = @import("health.zig");
const preview_response = @import("preview_response.zig");
const auth = @import("auth.zig");
const params_mod = @import("params.zig");
const Params = params_mod.Params;
const sync_mod = @import("sync.zig");
const json_response = @import("json_body.zig");
const compat = @import("compat.zig");
const session_manager_mod = @import("../daemon/session_manager.zig");
const preferences = @import("../daemon/preferences.zig");
const placement = @import("../daemon/placement_policy.zig");
const TransportDisposition = @import("../config.zig").TransportDisposition;
const TorrentSession = @import("../daemon/torrent_session.zig");
const ShareLimitAction = @import("../share_limit_action.zig").ShareLimitAction;
const BodyStream = @import("body_stream.zig").BodyStream;
const torrent_add = @import("torrent_add.zig");
const torrent_list = @import("torrent_list.zig");
const preference_response = @import("preference_response.zig");
const TorrentTrackerResponse = torrent_list.TorrentTrackerResponse;
const backend = @import("../io/backend.zig");
const tcp_listen_backlog = @import("../io/event_loop.zig").tcp_listen_backlog;
const metainfo_mod = @import("../torrent/metainfo.zig");
const BanList = @import("../net/ban_list.zig").BanList;
const net = @import("net_compat");
const categories_mod = @import("../daemon/categories.zig");
const isValidCategoryName = categories_mod.isValidName;
const CategoryOptions = categories_mod.Options;
const ShareLimitsMode = categories_mod.ShareLimitsMode;
const ipfilter_parser = @import("../net/ipfilter_parser.zig");

/// The qBittorrent release whose API this follows, as `zig build test-api-compat`
/// checks. Clients choose the names of requests by these. See DECISIONS.md.
const app_version = "v5.3.2";
const webapi_version = "2.16.2";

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
        metrics_token: ?[]const u8 = null,
        started_at: ?metrics.StartTime = null,
        process_memory: ?*@import("../io/process_memory.zig").Sampler(IO) = null,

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
            // The optional scrape credential is valid for this one resource
            // only. This route never parses form fields, bodies or query strings.
            if (std.mem.eql(u8, request_arg.path, "/metrics")) {
                if (!auth.validMetricsToken(self.metrics_token, request_arg.authorization)) {
                    const sid = request_arg.cookie_sid orelse return .{ .status = 403, .body = "Forbidden" };
                    if (!self.session_store.validateSession(sid)) return .{ .status = 403, .body = "Forbidden" };
                }
                if (!std.mem.eql(u8, request_arg.method, "GET")) return .{ .status = 405, .extra_headers = "Allow: GET\r\n" };
                const memory = if (self.process_memory) |sampler| blk: {
                    const el = self.session_manager.shared_event_loop orelse break :blk null;
                    const now = el.clock.monotonicMs();
                    if (!request_arg.retry and !el.draining and sampler.refresh(now)) return .{ .again = true };
                    break :blk sampler.sample(now);
                } else null;
                return metrics.response(allocator, self.session_manager, self.started_at, memory);
            }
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
                // A network update drains I/O completions before committing
                // its changes. Serialize all preference updates outside those
                // callbacks so another update cannot change its inputs.
                if (request.in_io_callback) return .{ .outside_io = true };
                return withCors(self.handleSetPreferences(allocator, params));
            }

            if (std.mem.eql(u8, route_path, "/api/v2/app/defaultSavePath")) {
                return withCors(self.handleDefaultSavePath(allocator));
            }

            if (std.mem.eql(u8, route_path, "/api/v2/app/processInfo")) {
                return withCors(self.handleProcessInfo(allocator));
            }

            if (std.mem.eql(u8, route_path, "/api/v2/app/getFreeSpaceAtPath")) {
                return withCors(self.handleFreeSpaceAtPath(allocator, params));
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
                return withCors(self.handleSetGlobalDlLimit(allocator, params));
            }

            if (std.mem.eql(u8, route_path, "/api/v2/transfer/setUploadLimit") and std.mem.eql(u8, request.method, "POST")) {
                return withCors(self.handleSetGlobalUlLimit(allocator, params));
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

            // After a start the torrents of the last run come back one by one. A
            // change of one that is not here yet would be lost.
            const names_torrents = std.mem.startsWith(u8, route_path, "/api/v2/torrents/") or
                std.mem.startsWith(u8, route_path, "/api/v2/varuna/torrents/");
            if (names_torrents and std.mem.eql(u8, request.method, "POST")) {
                if (requireHashes(params)) |selection| {
                    if (self.session_manager.isRestoring(selection)) return .{ .again = true };
                }
            }

            if (std.mem.eql(u8, route_path, "/api/v2/varuna/torrents/delete/preview")) {
                if (!std.mem.eql(u8, request.method, "POST"))
                    return withCors(.{ .status = 405, .body = "{\"error\":\"method not allowed\"}" });
                const selection = requireHashes(params) orelse return withCors(missing("hashes"));
                if (selection.len == 0) return withCors(missing("hashes"));
                const hashes = self.selectTorrents(allocator, selection) catch
                    return withCors(.{ .status = 500, .body = "{\"error\":\"internal\"}" });
                defer allocator.free(hashes);
                return withCors(preview_response.deleteResponse(allocator, self.session_manager, hashes));
            }

            if (std.mem.eql(u8, route_path, "/api/v2/varuna/torrents/move/preview")) {
                if (!std.mem.eql(u8, request.method, "POST"))
                    return withCors(.{ .status = 405, .body = "{\"error\":\"method not allowed\"}" });
                const selection = requireHashes(params) orelse return withCors(missing("hashes"));
                const hashes = self.selectTorrents(allocator, selection) catch
                    return withCors(.{ .status = 500, .body = "{\"error\":\"internal\"}" });
                defer allocator.free(hashes);
                if (hashes.len != 1) return withCors(.{ .status = 400, .body = "{\"error\":\"exactly one hash is required\"}" });
                const location = std.mem.trim(u8, params.get("location") orelse return withCors(missing("location")), " \t\r\n");
                if (location.len == 0) return withCors(.{ .status = 400, .body = "{\"error\":\"empty location\"}" });
                if (!preferences.validPath(location))
                    return withCors(.{ .status = 400, .body = "{\"error\":\"InvalidSavePath\"}" });
                return withCors(preview_response.moveResponse(allocator, self.session_manager, hashes[0][0..], location));
            }

            if (std.mem.startsWith(u8, route_path, "/api/v2/varuna/torrents/move")) {
                return withCors(self.handleVarunaMove(allocator, request.method, route_path, params));
            }

            if (std.mem.startsWith(u8, route_path, "/api/v2/torrents/")) {
                const action = route_path["/api/v2/torrents/".len..];
                return withCors(self.handleTorrents(allocator, request.method, action, params));
            }

            if (std.mem.eql(u8, route_path, "/api/v2/varuna/warnings")) {
                if (!std.mem.eql(u8, request.method, "GET"))
                    return withCors(.{ .status = 405, .body = "{\"error\":\"method not allowed\"}" });
                return withCors(health.response(allocator, self.session_manager));
            }

            if (std.mem.eql(u8, route_path, "/api/v2/varuna/log/stats")) {
                if (!std.mem.eql(u8, request.method, "GET"))
                    return withCors(.{ .status = 405, .body = "{\"error\":\"method not allowed\"}" });
                if (self.session_manager.shared_event_loop) |el| {
                    if (el.log_output) |out| return withCors(json_response.response(allocator, 200, out.stats()));
                }
                return withCors(.{ .status = 503, .body = "{\"error\":\"logging unavailable\"}" });
            }

            if (std.mem.eql(u8, route_path, "/api/v2/log/main")) {
                return withCors(self.handleMainLog(allocator, params));
            }
            if (std.mem.eql(u8, route_path, "/api/v2/log/peers")) {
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

        fn handleMainLog(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const el = self.session_manager.shared_event_loop orelse return .{ .body = "[]" };
            const history = &el.status_log;
            const last_known_id = std.fmt.parseInt(i32, params.get("last_known_id") orelse "-1", 10) catch -1;
            const levels = std.EnumArray(StatusLog.Level, bool).init(.{
                .normal = parseBoolParam(params, "normal") orelse true,
                .info = parseBoolParam(params, "info") orelse true,
                .warning = parseBoolParam(params, "warning") orelse true,
                .critical = parseBoolParam(params, "critical") orelse true,
            });
            const Row = struct { id: usize, timestamp: i64, type: u8, message: json_response.Text };
            var rows: [StatusLog.capacity]Row = undefined;
            var count: usize = 0;
            for (history.firstId()..history.next_id) |id| {
                if (id <= last_known_id) continue;
                const entry = history.get(id);
                if (!levels.get(entry.level)) continue;
                rows[count] = .{
                    .id = id,
                    .timestamp = entry.timestamp,
                    .type = switch (entry.level) {
                        .normal => 1,
                        .info => 2,
                        .warning => 4,
                        .critical => 8,
                    },
                    .message = json_response.text(entry.message()),
                };
                count += 1;
            }
            return json_response.response(allocator, 200, rows[0..count]);
        }

        fn handleLogin(self: *Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const username = params.get("username") orelse
                return withCors(.{ .status = 400, .body = "missing username" });
            const password = params.get("password") orelse
                return withCors(.{ .status = 400, .body = "missing password" });

            if (!std.mem.eql(u8, username, self.api_username) or !std.mem.eql(u8, password, self.api_password)) {
                return withCors(.{ .status = 401, .body = "Unauthorized", .content_type = "text/plain" });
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
                .status = 204,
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
            const sm = self.session_manager;
            const walk = torrent_list.TransferWalk(SessionManager).create(sm.allocator, sm) catch
                return BodyStream.failure(error.OutOfMemory);
            return BodyStream.respond(sm.allocator, allocator, walk);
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
                return self.handleQueuePrio(allocator, params, .increase);
            }

            if (std.mem.eql(u8, action_name, "decreasePrio")) {
                return self.handleQueuePrio(allocator, params, .decrease);
            }

            if (std.mem.eql(u8, action_name, "topPrio")) {
                return self.handleQueuePrio(allocator, params, .top);
            }

            if (std.mem.eql(u8, action_name, "bottomPrio")) {
                return self.handleQueuePrio(allocator, params, .bottom);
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
                const response = self.applyToTorrents(allocator, params, SessionManager.setTorrentTags, .{tags});
                // qBittorrent 5.3.2 answers a successful change with 204.
                if (response.status == 200) return .{ .status = 204, .content_type = "text/plain" };
                return response;
            }

            if (std.mem.eql(u8, action_name, "setAutoManagement")) {
                const enable = params.get("enable") orelse return missing("enable");
                return self.applyToTorrents(allocator, params, SessionManager.setAutoManagement, .{parseBoolLoose(enable)});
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
        /// status. As in qBittorrent, unknown torrents are skipped. With `all`, so
        /// are those that cannot be loaded; they show why in the list.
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

            const is_all = std.mem.eql(u8, selection, "all");
            var failure: ?anyerror = null;
            for (hashes) |*hash| {
                @call(.auto, method, .{ self.session_manager, @as([]const u8, hash) } ++ args) catch |err| {
                    const reason: anyerror = err;
                    if (reason == error.TorrentNotFound or (is_all and reason == error.TorrentUnloadable)) continue;
                    if (failure == null) failure = reason;
                };
            }
            if (failure) |err| return errorResponse(allocator, if (err == error.OutOfMemory) 500 else if (err == error.PathOutsideAllowedRoots) 403 else 409, err);
            return .{ .body = "{\"status\":\"ok\"}" };
        }

        /// The torrents in a list separated by `|`, or every torrent for `all`
        /// (and qBittorrent's `*`), spelled exactly so. Leaves out text that
        /// cannot be a hash.
        fn selectTorrents(self: *const Self, allocator: std.mem.Allocator, selection: []const u8) ![]const [40]u8 {
            var hashes: std.ArrayList([40]u8) = .empty;
            errdefer hashes.deinit(allocator);

            if (std.mem.eql(u8, selection, "all") or std.mem.eql(u8, selection, "*")) {
                return self.session_manager.listTorrents(allocator);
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
            const sm = self.session_manager;
            const query: torrent_list.Query = .{
                .hashes = params.getNonEmpty("hashes") orelse params.getNonEmpty("hash"),
                .filter = params.get("filter") orelse "all",
                .category = params.get("category"),
                .tag = params.get("tag"),
                .private = parseBoolParam(params, "private"),
                .sort = params.getNonEmpty("sort"),
                .reverse = parseBoolParam(params, "reverse") orelse false,
                .limit = parseOptionalI64(params, "limit") orelse -1,
                .offset = parseOptionalI64(params, "offset") orelse 0,
                .include_trackers = parseBoolParam(params, "includeTrackers") orelse false,
            };

            // A small list fits in the existing request slab, including the
            // walk, per-row scratch, writer growth and final body. The slab
            // lives through the final send. Keep large walks independently
            // allocated so discarded scratch does not accumulate until then.
            const all = query.hashes == null or std.mem.eql(u8, query.hashes.?, "all");
            const small = if (all) sm.count() <= 8 else query.hashes.?.len <= 40;
            const work = if (small and !query.include_trackers) allocator else sm.allocator;
            const walk = torrent_list.ListWalk(SessionManager).create(work, sm, query) catch
                return BodyStream.failure(error.OutOfMemory);
            return BodyStream.respond(work, allocator, walk);
        }

        /// Adds torrents. A request that adds nothing returns qBittorrent's 409.
        /// Options that varuna does not have are ignored; see docs/api-compatibility.md.
        fn handleTorrentsAdd(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const sm = self.session_manager;
            const cookie = params.get("cookie") orelse "";
            if (!torrent_add.validCookie(cookie))
                return errorResponse(allocator, 400, error.InvalidCookie);
            const raw_save = std.mem.trim(u8, params.get("savepath") orelse "", " \t\r\n");
            const raw_download = std.mem.trim(u8, params.get("downloadPath") orelse "", " \t\r\n");
            const explicit = parseBoolParam(params, "autoTMM");
            const automatic = placement.automatic(explicit, sm.auto_tmm_enabled, raw_save, raw_download);
            var scratch = std.heap.ArenaAllocator.init(allocator);
            defer scratch.deinit();
            const arena = scratch.allocator();
            const category = std.mem.trim(u8, params.get("category") orelse "", " \t\r\n");
            const derived = if (explicit orelse sm.auto_tmm_enabled)
                sm.placementPolicy().resolve(arena, category) catch |err| return errorResponse(allocator, 400, err)
            else
                null;
            const save_path = if (derived != null and (automatic or raw_save.len == 0)) derived.?.save_path else std.fs.path.resolve(arena, &.{ sm.default_save_path, raw_save }) catch return .{ .status = 500 };
            if (std.mem.indexOfScalar(u8, save_path, 0) != null)
                return errorResponse(allocator, 400, error.InvalidSavePath);

            const download_path = if (derived != null and (automatic or (raw_download.len == 0 and parseBoolParam(params, "useDownloadPath") == null))) derived.?.download_path else torrent_add.downloadPath(
                arena,
                raw_download,
                parseBoolParam(params, "useDownloadPath"),
                sm.temp_path,
                sm.temp_path_enabled,
                sm.default_save_path,
            ) catch |err| return errorResponse(allocator, if (err == error.OutOfMemory) 500 else 400, err);
            preferences.validateStorage(sm.roots, save_path, download_path) catch |err| return errorResponse(allocator, 403, err);
            if ((download_path.len > 0 or std.fs.path.isAbsolute(save_path)) and !preferences.validPath(save_path))
                return errorResponse(allocator, 400, error.InvalidSavePath);

            const options: session_manager_mod.AddOptions = .{
                .auto_tmm = automatic,
                .category = params.get("category") orelse "",
                .tags = params.get("tags") orelse "",
                .name = std.mem.trim(u8, params.get("rename") orelse "", " \t\r\n"),
                .download_path = download_path,
                .cookie = cookie,
                // `paused` is the name before qBittorrent 5.
                .stopped = parseBoolParam(params, "stopped") orelse parseBoolParam(params, "paused") orelse false,
                .forced = parseBoolParam(params, "forced") orelse false,
                .stop_condition = TorrentSession.StopCondition.parse(params.get("stopCondition") orelse ""),
                // qBittorrent 5.3.2's `seedMode` (2.16.0+) has the same effect
                // as `skip_checking`: assume the files are complete.
                .skip_checking = (parseBoolParam(params, "skip_checking") orelse false) or
                    (parseBoolParam(params, "seedMode") orelse false),
                .sequential_download = parseBoolParam(params, "sequentialDownload") orelse false,
                .first_last_piece_prio = parseBoolParam(params, "firstLastPiecePrio") orelse false,
                .top_of_queue = parseBoolParam(params, "addToTopOfQueue") orelse false,
                .dl_limit = parseLimit(params.get("dlLimit") orelse "") catch 0,
                .ul_limit = parseLimit(params.get("upLimit") orelse "") catch 0,
                .ratio_limit = parseRatioLimit(params.get("ratioLimit") orelse "") catch -2,
                .seeding_time_limit = parseOptionalI64(params, "seedingTimeLimit") orelse -2,
                .inactive_seeding_time_limit = parseOptionalI64(params, "inactiveSeedingTimeLimit") orelse -2,
                .share_limit_action = ShareLimitAction.parse(params.get("shareLimitAction") orelse ""),
            };

            var add_result: torrent_add.AddResult = .{};
            const walk = torrent_add.AddWalk(SessionManager).create(sm.allocator, allocator, sm, params.get("urls") orelse "", params.files, save_path, options, &add_result) catch |err|
                return errorResponse(allocator, if (err == error.UnsupportedTorrentUrl) 409 else 500, err);
            var response = BodyStream.respond(sm.allocator, allocator, walk);
            if (response.stream == null and response.owned_body != null and add_result.finished) {
                // The whole add has finished, so the summary is complete.
                if (add_result.pending > 0) {
                    response.status = 202;
                    response.content_type = "application/json";
                } else if (add_result.success > 0) {
                    response.status = 200;
                    response.content_type = "application/json";
                } else {
                    // qBittorrent returns plain `Conflict`, not JSON, when a
                    // request adds nothing (including all duplicates).
                    allocator.free(response.owned_body.?);
                    response.owned_body = null;
                    response.body = "Conflict";
                    response.status = 409;
                    response.content_type = "text/plain";
                }
            }
            return response;
        }

        fn handleTorrentsDelete(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const delete_files = params.get("deleteFiles") orelse return missing("deleteFiles");
            const selection = requireHashes(params) orelse return missing("hashes");
            const hashes = self.selectTorrents(allocator, selection) catch
                return .{ .status = 500, .body = "{\"error\":\"internal\"}" };
            defer allocator.free(hashes);
            self.session_manager.removeTorrents(hashes, .{
                .delete_files = parseBoolLoose(delete_files),
                .ignore_unloadable = std.mem.eql(u8, selection, "all"),
            }) catch |err| return errorResponse(allocator, if (err == error.OutOfMemory) 500 else 409, err);
            return .{ .body = "{\"status\":\"ok\"}" };
        }

        // ── Speed limit handlers ─────────────────────────────

        fn handlePreferences(self: *const Self, allocator: std.mem.Allocator) server.Response {
            const sm = self.session_manager;
            const el = sm.shared_event_loop;
            const dl_limit: u64 = if (el) |e| e.getGlobalDlLimit() else 0;
            const ul_limit: u64 = if (el) |e| e.getGlobalUlLimit() else 0;
            const address = if (el) |e| e.source.address else null;
            const address_text = if (address) |addr|
                SessionManager.formatPeerIp(allocator, addr) catch |err| return errorResponse(allocator, 500, err)
            else
                "";
            defer if (address != null) allocator.free(address_text);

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
                .save_path = json_response.text(sm.default_save_path),
                .temp_path = json_response.text(sm.temp_path),
                .temp_path_enabled = sm.temp_path_enabled,
                .auto_tmm_enabled = sm.auto_tmm_enabled,
                .torrent_changed_tmm_enabled = sm.torrent_changed_tmm_enabled,
                .category_changed_tmm_enabled = sm.category_changed_tmm_enabled,
                .save_path_changed_tmm_enabled = sm.save_path_changed_tmm_enabled,
                .listen_port = sm.port,
                .current_network_interface = json_response.text(if (el) |e| e.source.device orelse "" else ""),
                .current_interface_address = address_text,
                .max_connec = if (el) |e| reportedConnectionLimit(e.max_connections) else 500,
                .max_connec_per_torrent = if (el) |e| e.max_peers_per_torrent else 100,
                .bittorrent_protocol = if (el) |e| reportedTransport(e.transport_disposition) else 0,
                .queueing_enabled = qcfg.enabled,
                .max_active_downloads = qcfg.max_active_downloads,
                .max_active_torrents = qcfg.max_active_torrents,
                .max_active_uploads = qcfg.max_active_uploads,
                .max_ratio_enabled = sm.max_ratio_enabled,
                .max_ratio = .{ .value = sm.max_ratio },
                .max_ratio_act = sm.max_ratio_act,
                .max_seeding_time_enabled = sm.max_seeding_time_enabled,
                .max_seeding_time = sm.max_seeding_time,
                .max_inactive_seeding_time_enabled = sm.max_inactive_seeding_time_enabled,
                .max_inactive_seeding_time = sm.max_inactive_seeding_time,
                .dht = if (el) |e| if (e.dht_engine) |engine| engine.enabled else false else false,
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

        fn handleSetPreferences(self: *Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const sm = self.session_manager;
            const el = sm.shared_event_loop orelse
                return .{ .status = 500, .body = "{\"error\":\"no event loop\"}" };

            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            var problem: []const u8 = "json";
            const update = parsePreferencesUpdate(arena.allocator(), params, &problem) catch
                return json_response.errorMessage(
                    allocator,
                    400,
                    std.fmt.allocPrint(arena.allocator(), "invalid {s}", .{problem}) catch "invalid preferences",
                );
            const rebind = update.listen_port != null or update.current_network_interface != null;
            sm.validateStoragePreferences(update) catch |err| return errorResponse(allocator, 403, err);
            const affected = sm.preferenceImpact(arena.allocator(), update) catch |err| return errorResponse(allocator, if (err == error.PathOutsideAllowedRoots) 403 else 409, err);
            // Prepare storage paths before attempting the network change.
            const temp_path = update.temp_path orelse sm.temp_path;
            const temp_enabled = update.temp_path_enabled orelse sm.temp_path_enabled;
            if (temp_enabled and temp_path.len == 0)
                return json_response.errorMessage(allocator, 400, "temp_path is required when temp_path_enabled is true");
            if (update.dht == true and el.dht_engine == null)
                return json_response.errorMessage(allocator, 409, "DHT is disabled at startup");

            var saved = clonePreferencePath(sm.allocator, sm.default_save_path, update.save_path) catch |err|
                return errorResponse(allocator, 500, err);
            defer if (saved) |path| sm.allocator.free(path);
            var incomplete = clonePreferencePath(sm.allocator, sm.temp_path, update.temp_path) catch |err|
                return errorResponse(allocator, 500, err);
            defer if (incomplete) |path| sm.allocator.free(path);

            const transport = updatedTransport(el.transport_disposition, update);
            if (rebind) {
                sm.setPeerNetwork(update.listen_port, update.current_network_interface, if (update.changesTransport()) transport else null, update.dht) catch |err|
                    return errorResponse(allocator, switch (err) {
                        error.InvalidListenPort, error.InvalidBindDevice => 400,
                        error.OutOfMemory => 500,
                        else => 409,
                    }, err);
            }
            if (update.banned_IPs) |banned| if (sm.ban_list) |bl| {
                bl.setBannedIpsFromString(banned) catch |err| return errorResponse(allocator, 500, err);
                el.ban_list_dirty.store(true, .release);
            };
            sm.applyStoragePreferences(saved, incomplete, update.temp_path_enabled);
            if (saved != null) self.sync_state.invalidateFreeSpace();
            saved = null;
            incomplete = null;
            sm.applyManagementPreferences(update);
            const freeze = sm.applyPreferenceImpact(affected);
            self.applyPreferences(el, update, transport);
            return preference_response.respondPolicy(sm, allocator, update, freeze, "{\"status\":\"ok\"}", "application/json");
        }

        fn applyPreferences(self: *const Self, el: anytype, update: PreferencesUpdate, transport: TransportDisposition) void {
            const sm = self.session_manager;
            if (update.encryption) |v| el.encryption_mode = switch (v) {
                0 => .preferred,
                1 => .forced,
                2 => .disabled,
                else => unreachable, // Checked before applying the update.
            };
            if (update.max_connec) |v| el.max_connections = if (v < 0) std.math.maxInt(u32) else @intCast(v);
            if (update.dl_limit) |v| el.setGlobalDlLimit(v);
            if (update.up_limit) |v| el.setGlobalUlLimit(v);

            if (update.max_ratio_enabled) |v| sm.max_ratio_enabled = v;
            if (update.max_ratio) |v| sm.max_ratio = v;
            // qBittorrent's codes: 0 stop, 1 remove, 2 super-seeding,
            // 3 remove with content. Out-of-range values read back as 0.
            if (update.max_ratio_act) |v| sm.max_ratio_act = if (v <= 3) v else 0;
            if (update.max_seeding_time_enabled) |v| sm.max_seeding_time_enabled = v;
            if (update.max_seeding_time) |v| sm.max_seeding_time = v;
            if (update.max_inactive_seeding_time_enabled) |v| sm.max_inactive_seeding_time_enabled = v;
            if (update.max_inactive_seeding_time) |v| sm.max_inactive_seeding_time = v;

            const queue = &sm.queue_manager.config;
            if (update.queueing_enabled) |v| sm.setQueueing(v);
            if (update.max_active_downloads) |v| queue.max_active_downloads = v;
            if (update.max_active_uploads) |v| queue.max_active_uploads = v;
            if (update.max_active_torrents) |v| queue.max_active_torrents = v;
            if (update.queueing_enabled != null or update.max_active_downloads != null or
                update.max_active_uploads != null or update.max_active_torrents != null)
            {
                sm.runQueueEnforcement();
            }

            const was_dht_enabled = if (el.dht_engine) |engine| engine.enabled else false;
            if (update.dht) |v| sm.setDhtEnabled(v);
            if (update.pex) |v| el.pex_enabled = v;

            if (update.web_seed_max_request_bytes) |v| el.web_seed_max_request_bytes = v;
            if (el.transport_disposition.toBitfield() != transport.toBitfield() or
                (update.dht orelse was_dht_enabled) != was_dht_enabled)
            {
                el.transport_disposition = transport;
                el.reconcileListeners();
            }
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
            const dht_enabled = if (el) |e| if (e.dht_engine) |engine| engine.enabled else false else false;
            response_trackers[0] = .peerSource("** [DHT] **", dht_enabled, stats.is_private);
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

            // Monotonic active time, excluding stopped time and daemon downtime.
            const time_active: i64 = info.time_active;
            var v1_buffer: [40]u8 = undefined;
            const v2_hex = compat.formatInfoHashV2(info.info_hash_v2);
            const v2_str: []const u8 = if (v2_hex) |*hex| hex else "";
            const completion_date: i64 = if (info.completion_on > 0) info.completion_on else if (info.state == .seeding) info.added_on else -1;
            // qBittorrent divides download bytes by active time minus finished
            // (seeding) time; upload bytes by the whole active time.
            const download_duration: i64 = time_active - info.seeding_time;

            return json_response.response(allocator, 200, TorrentPropertiesResponse{
                .save_path = json_response.text(info.save_path),
                .download_path = json_response.text(info.download_path),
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
                .infohash_v1 = compat.infoHashV1(&info, &v1_buffer),
                .infohash_v2 = v2_str,
                .name = json_response.text(info.name),
                .ratio = .{ .value = info.ratio },
                .share_ratio = .{ .value = info.ratio },
                .time_elapsed = time_active,
                .time_active = time_active,
                .seeding_time = info.seeding_time,
                .nb_connections = info.peers_connected,
                .peers = info.leechers_connected,
                .peers_total = info.scrape_incomplete,
                .seeds = info.seeds_connected,
                .seeds_total = info.scrape_complete,
                .addition_date = info.added_on,
                .completion_date = completion_date,
                .total_downloaded = info.total_downloaded,
                .total_downloaded_session = info.session_downloaded,
                .total_uploaded = info.total_uploaded,
                .total_uploaded_session = info.session_uploaded,
                .total_wasted = info.total_wasted,
                .is_private = info.is_private,
                .seq_dl = info.sequential_download,
                .super_seeding = if (info.super_seeding) 1 else 0,
                .web_seeds_count = info.web_seeds_count,
                .partial_seed = info.partial_seed,
                .ratio_limit = .{ .value = info.ratio_limit },
                .seeding_time_limit = info.seeding_time_limit,
                .inactive_seeding_time_limit = info.inactive_seeding_time_limit,
                .share_limit_action = info.share_limit_action.webapiName(),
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

        /// The selection of a tracker edit: qBittorrent names it `hash` and
        /// accepts `h1|h2`; varuna also takes `hashes`, `all` and `*`.
        fn trackerSelection(params: *const Params) ?[]const u8 {
            return params.get("hash") orelse params.get("hashes");
        }

        fn handleTorrentsAddTrackers(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const selection = trackerSelection(params) orelse
                return .{ .status = 400, .body = "Missing required parameters: hash", .content_type = "text/plain" };
            const urls_str = params.get("urls") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing urls\"}" };

            // Params already decoded the form. Split only on literal newlines
            // so a percent escape inside a URL stays part of the URL.
            var url_list = std.ArrayList([]const u8).empty;
            defer url_list.deinit(allocator);
            var iter = std.mem.splitScalar(u8, urls_str, '\n');
            while (iter.next()) |url| {
                const trimmed = std.mem.trim(u8, url, " \r\t");
                if (trimmed.len > 0) {
                    url_list.append(allocator, trimmed) catch continue;
                }
            }

            // qBittorrent answers 204 even when there is nothing to add.
            if (url_list.items.len == 0) return .{ .status = 204, .content_type = "text/plain" };

            const hashes = self.selectTorrents(allocator, selection) catch
                return .{ .status = 500, .body = "{\"error\":\"internal\"}" };
            defer allocator.free(hashes);

            var failure: ?anyerror = null;
            for (hashes) |*hash| {
                self.session_manager.addTrackers(hash, url_list.items) catch |err| {
                    if (err == error.TorrentNotFound) continue;
                    if (failure == null) failure = err;
                };
            }
            if (failure) |err| return errorResponse(allocator, if (err == error.OutOfMemory) 500 else 409, err);
            return .{ .status = 204, .content_type = "text/plain" };
        }

        fn handleTorrentsRemoveTrackers(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const selection = trackerSelection(params) orelse
                return .{ .status = 400, .body = "Missing required parameters: hash", .content_type = "text/plain" };
            const urls_str = params.get("urls") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing urls\"}" };

            // The pipe separator is already decoded. Keep "%7C" in the URL.
            var url_list = std.ArrayList([]const u8).empty;
            defer url_list.deinit(allocator);
            var iter = std.mem.splitScalar(u8, urls_str, '|');
            while (iter.next()) |url| {
                const trimmed = std.mem.trim(u8, url, " \r\t\n");
                if (trimmed.len > 0) {
                    url_list.append(allocator, trimmed) catch continue;
                }
            }

            if (url_list.items.len == 0) return .{ .status = 204, .content_type = "text/plain" };

            const hashes = self.selectTorrents(allocator, selection) catch
                return .{ .status = 500, .body = "{\"error\":\"internal\"}" };
            defer allocator.free(hashes);

            var failure: ?anyerror = null;
            for (hashes) |*hash| {
                self.session_manager.removeTrackers(hash, url_list.items) catch |err| {
                    if (err == error.TorrentNotFound) continue;
                    if (failure == null) failure = err;
                };
            }
            if (failure) |err| return errorResponse(allocator, if (err == error.OutOfMemory) 500 else 409, err);
            return .{ .status = 204, .content_type = "text/plain" };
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
            return .{ .status = 204, .content_type = "text/plain" };
        }

        /// Starts to move the files and returns, as qBittorrent does. The state is
        /// `moving` until the new path is in use. The varuna endpoint below also
        /// gives progress and can cancel.
        fn handleTorrentsSetLocation(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const location = std.mem.trim(u8, params.get("location") orelse return missing("location"), " \t\r\n");
            if (location.len == 0) return .{ .status = 400, .body = "{\"error\":\"empty location\"}" };
            self.session_manager.roots.validate(location) catch |err| return errorResponse(allocator, 403, err);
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
                    error.PathOutsideAllowedRoots => errorResponse(allocator, 403, err),
                    error.TorrentNotFound => .{ .status = 404, .body = "{\"error\":\"torrent not found\"}" },
                    error.TorrentBusy => .{ .status = 409, .body = "{\"error\":\"torrent already has a pending move\"}" },
                    error.TorrentUnloadable => errorResponse(allocator, 409, err),
                    error.SharedMoveSource, error.SharedMoveDestination, error.TorrentOwnershipUnknown => errorResponse(allocator, 409, err),
                    error.MoveUnfinished => .{ .status = 409, .body = "{\"error\":\"the last move left files in two folders. Resume the torrent to finish it, or move the torrent to one of the two\"}" },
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
                    error.FilesMissing => errorResponse(allocator, 409, err),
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
            const inactive_time_text = params.get("inactiveSeedingTimeLimit") orelse return missing("inactiveSeedingTimeLimit");
            const inactive_time_limit = std.fmt.parseInt(i64, inactive_time_text, 10) catch
                return .{ .status = 400, .body = "{\"error\":\"invalid inactiveSeedingTimeLimit\"}" };
            const share_limit_action: ?ShareLimitAction = if (params.get("shareLimitAction")) |text|
                ShareLimitAction.parse(text)
            else
                null;
            return self.applyToTorrents(
                allocator,
                params,
                SessionManager.setShareLimits,
                .{ ratio_limit, seeding_time_limit, inactive_time_limit, share_limit_action },
            );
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

        /// Parse the category options that qBittorrent 5.3.2 documents
        /// (`download_path`, share-limit fields). `savePath` stays separate
        /// because create defaults it to "" while edit must preserve it.
        fn parseCategoryOptions(params: *const Params) !CategoryOptions {
            var options: CategoryOptions = .{};
            if (params.get("downloadPathEnabled")) |value| {
                options.download_path = if (value.len == 0) .inherit else if (try parseBoolPreference(value))
                    .{ .enabled = params.get("downloadPath") orelse "" }
                else
                    .disabled;
            } else if (params.get("download_path")) |path| {
                options.download_path = if (path.len == 0) .inherit else .{ .enabled = path };
            }
            if (params.get("ratioLimit") orelse params.get("ratio_limit")) |text| options.ratio_limit = parseRatioLimit(text) catch null;
            options.seeding_time_limit = parseOptionalI64(params, "seedingTimeLimit") orelse parseOptionalI64(params, "seeding_time_limit");
            options.inactive_seeding_time_limit = parseOptionalI64(params, "inactiveSeedingTimeLimit") orelse parseOptionalI64(params, "inactive_seeding_time_limit");
            if (params.get("shareLimitAction") orelse params.get("share_limit_action")) |text| options.share_limit_action = ShareLimitAction.parse(text);
            if (params.get("shareLimitsMode")) |text| {
                const mode = ShareLimitsMode.parse(text);
                if (mode == .alternate or !std.mem.eql(u8, mode.webapiName(), text)) return error.InvalidShareLimitsMode;
                options.share_limits_mode = mode;
            } else if (params.get("share_limits_mode")) |text| options.share_limits_mode = ShareLimitsMode.parse(text);
            return options;
        }

        fn handleCreateCategory(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const name = params.get("category") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing category\"}" };
            if (name.len == 0) return .{ .status = 400, .body = "{\"error\":\"empty category\"}" };
            if (!isValidCategoryName(name)) return .{ .status = 409, .body = "{\"error\":\"invalid category name\"}" };

            var options = parseCategoryOptions(params) catch |err| return errorResponse(allocator, 400, err);
            const save_path = params.get("savePath") orelse "";
            options.save_path = save_path;

            self.session_manager.mutex.lock();
            defer self.session_manager.mutex.unlock();

            self.session_manager.changeCategoryLocked(name, options, .create) catch |err| {
                return errorResponse(allocator, if (err == error.PathOutsideAllowedRoots) 403 else 409, err);
            };

            // qBittorrent 5.3.2 answers with 200 and an empty text body.
            return .{ .body = "", .content_type = "text/plain" };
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
                self.session_manager.changeCategoryLocked(name, .{}, .remove) catch |err|
                    return .{ .status = if (err == error.PathOutsideAllowedRoots) 403 else 409, .body = "{\"error\":\"cannot remove category\"}" };
            }

            return .{ .body = "{\"status\":\"ok\"}" };
        }

        fn handleEditCategory(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const name = params.get("category") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing category\"}" };
            if (name.len == 0) return .{ .status = 400, .body = "{\"error\":\"empty category\"}" };
            if (!isValidCategoryName(name)) return .{ .status = 409, .body = "{\"error\":\"invalid category name\"}" };

            // `savePath` is optional in qBittorrent 5.3.2; when it is left out
            // the existing path is kept.
            var options = parseCategoryOptions(params) catch |err| return errorResponse(allocator, 400, err);
            options.save_path = params.get("savePath");

            self.session_manager.mutex.lock();
            defer self.session_manager.mutex.unlock();

            self.session_manager.changeCategoryLocked(name, options, .edit) catch |err| {
                return errorResponse(allocator, if (err == error.CategoryNotFound) 404 else if (err == error.PathOutsideAllowedRoots) 403 else 409, err);
            };

            // qBittorrent 5.3.2 answers with 200 and an empty text body.
            return .{ .body = "", .content_type = "text/plain" };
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
                self.session_manager.saveShared(.{ .tag_saved = tag });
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

                self.session_manager.saveShared(.{ .tag_removed = tag });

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
            const walk = sync_mod.SyncWalk(SessionManager).create(&self.sync_state, self.session_manager, parseRid(params)) catch
                return BodyStream.failure(error.OutOfMemory);
            return BodyStream.respond(self.sync_state.allocator, allocator, walk);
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

            return .{ .body = "", .content_type = "text/plain" };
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

        fn handleQueuePrio(self: *const Self, allocator: std.mem.Allocator, params: *const Params, change: SessionManager.PriorityChange) server.Response {
            const selection = requireHashes(params) orelse return missing("hashes");
            if (!self.session_manager.queue_manager.config.enabled) {
                return .{ .status = 409, .body = "{\"error\":\"torrent queueing must be enabled\"}" };
            }
            const hashes = self.selectTorrents(allocator, selection) catch
                return .{ .status = 500, .body = "{\"error\":\"internal\"}" };
            defer allocator.free(hashes);
            self.session_manager.reorderTorrents(hashes, change) catch |err|
                return errorResponse(allocator, if (err == error.OutOfMemory) 500 else 409, err);
            return .{ .body = "{\"status\":\"ok\"}" };
        }

        // ── New API endpoints ───────────────────────────────────

        /// GET /api/v2/app/defaultSavePath -- return the default save path as plain text.
        fn handleDefaultSavePath(self: *const Self, allocator: std.mem.Allocator) server.Response {
            // A slow client may still be receiving this reply when the next
            // setPreferences request replaces the daemon's copy of the path.
            const body = allocator.dupe(u8, self.session_manager.default_save_path) catch |err|
                return errorResponse(allocator, 500, err);
            return .{ .body = body, .owned_body = body, .content_type = "text/plain" };
        }

        /// GET /api/v2/app/processInfo -- qBittorrent reports the daemon start
        /// time as `{"launch_time": <unix seconds>}`.
        fn handleProcessInfo(self: *const Self, allocator: std.mem.Allocator) server.Response {
            const launch_time = if (self.started_at) |start|
                start.unix_seconds
            else
                @import("../runtime/clock.zig").Clock.realClock().now();
            return json_response.response(allocator, 200, .{ .launch_time = launch_time });
        }

        /// GET /api/v2/app/getFreeSpaceAtPath?path=... -- plain decimal bytes.
        /// An empty or relative path, or one whose filesystem cannot be read,
        /// is -1, as in qBittorrent 5.3.2.
        fn handleFreeSpaceAtPath(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const path = params.get("path") orelse
                return .{ .status = 400, .body = "Missing required parameters: path", .content_type = "text/plain" };
            const disk_space = @import("../storage/disk_space.zig");
            const free: i64 = if (path.len > 0)
                if (disk_space.availableWithin(self.session_manager.roots, path)) |bytes| std.math.cast(i64, bytes) orelse -1 else -1
            else
                -1;
            const body = std.fmt.allocPrint(allocator, "{d}", .{free}) catch |err|
                return errorResponse(allocator, 500, err);
            return .{ .body = body, .owned_body = body, .content_type = "text/plain" };
        }

        /// POST /api/v2/app/shutdown -- initiate graceful daemon shutdown.
        ///
        /// Accepts an optional `timeout` parameter (seconds) from either the
        /// request body (form-encoded) or the query string. When omitted, the
        /// daemon's configured `shutdown_timeout` is used. This is the total
        /// shutdown budget, including final cleanup. A timeout of 0 skips
        /// draining and allows one second for the reply and safe teardown.
        /// If already draining, 0 forces an immediate exit and may cut off
        /// the reply.
        ///
        /// Sets the event loop into draining mode and requests shutdown so the
        /// main loop exits after in-flight transfers complete (or their drain
        /// budget passes). Returns 200 immediately; the actual exit happens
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
                el.startDraining(0);
            } else {
                el.startDraining(timeout);
                // The event loop requests the shutdown when the drain ends.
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
        fn handleSetGlobalDlLimit(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const limit_str = params.get("limit") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing limit\"}" };
            const limit = std.fmt.parseInt(u64, limit_str, 10) catch
                return .{ .status = 400, .body = "{\"error\":\"invalid limit\"}" };
            self.session_manager.setGlobalDlLimit(limit);
            return preference_response.respond(self.session_manager, allocator, .{ .dl_limit = limit }, "Ok.", "text/plain");
        }

        /// POST /api/v2/transfer/setUploadLimit -- set global upload speed limit.
        fn handleSetGlobalUlLimit(self: *const Self, allocator: std.mem.Allocator, params: *const Params) server.Response {
            const limit_str = params.get("limit") orelse
                return .{ .status = 400, .body = "{\"error\":\"missing limit\"}" };
            const limit = std.fmt.parseInt(u64, limit_str, 10) catch
                return .{ .status = 400, .body = "{\"error\":\"invalid limit\"}" };
            self.session_manager.setGlobalUlLimit(limit);
            return preference_response.respond(self.session_manager, allocator, .{ .up_limit = limit }, "Ok.", "text/plain");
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

            const hashes = self.session_manager.copyPieceHashes(allocator, hash) catch |err| switch (err) {
                error.TorrentNotFound => return .{ .status = 404, .body = "{\"error\":\"torrent not found\"}" },
                error.TorrentNotReady => return .{ .body = "[]" },
                else => return .{ .status = 500, .body = "{\"error\":\"internal\"}" },
            };
            defer allocator.free(hashes);
            if (hashes.len == 0) return .{ .body = "[]" };
            const body = encodePieceHashes(allocator, hashes) catch
                return .{ .status = 500, .body = "{\"error\":\"internal\"}" };
            return .{ .body = body, .owned_body = body };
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

const PreferencesResponse = struct {
    dl_limit: u64,
    up_limit: u64,
    alt_dl_limit: u8 = 0,
    alt_up_limit: u8 = 0,
    save_path: json_response.Text,
    temp_path: json_response.Text = .{ .value = "" },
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
    current_network_interface: json_response.Text = .{ .value = "" },
    current_interface_address: []const u8 = "",
    announce_ip: []const u8 = "",
    reannounce_when_address_changed: bool = false,
    max_connec: i64 = 500,
    max_connec_per_torrent: u32 = 100,
    max_uploads: i8 = -1,
    max_uploads_per_torrent: i8 = -1,
    enable_multi_connections_from_same_ip: bool = false,
    outgoing_ports_min: u8 = 0,
    outgoing_ports_max: u8 = 0,
    limit_lan_peers: bool = true,
    limit_tcp_overhead: bool = false,
    limit_utp_rate: bool = true,
    peer_tos: u8 = 0,
    socket_backlog_size: u8 = tcp_listen_backlog,
    send_buffer_watermark: u16 = 500,
    send_buffer_low_watermark: u8 = 10,
    send_buffer_watermark_factor: u8 = 50,
    max_concurrent_http_announces: u8 = 50,
    request_queue_size: u16 = 1500,
    stop_tracker_timeout: u8 = 5,
    max_ratio_enabled: bool,
    max_ratio: json_response.Fixed4,
    max_ratio_act: u8,
    max_seeding_time_enabled: bool,
    max_seeding_time: i64,
    auto_tmm_enabled: bool = false,
    torrent_changed_tmm_enabled: bool = true,
    save_path_changed_tmm_enabled: bool = false,
    category_changed_tmm_enabled: bool = false,
    save_resume_data_interval: u8 = 60,
    start_paused_enabled: bool = false,
    add_stopped_enabled: bool = false,
    max_inactive_seeding_time_enabled: bool = false,
    max_inactive_seeding_time: i64 = -1,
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

const TorrentPropertiesResponse = struct {
    save_path: json_response.Text,
    download_path: json_response.Text = .{ .value = "" },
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
    inactive_seeding_time_limit: i64 = -2,
    share_limit_action: []const u8,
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
const PreferencesUpdate = preferences.Update;

/// Reads JSON, sent in the field `json` or as the whole body, or form fields.
/// On failure `problem` names the field.
fn parsePreferencesUpdate(arena: std.mem.Allocator, params: *const Params, problem: *[]const u8) !PreferencesUpdate {
    var update = try parsePreferenceFields(arena, params, problem);
    // Floats accepted by the parser may be impossible to write back as JSON.
    if (update.max_ratio) |ratio| if (!std.math.isFinite(ratio)) {
        problem.* = "max_ratio";
        return error.InvalidRatio;
    };
    if (update.encryption) |mode| if (mode > 2) {
        problem.* = "encryption";
        return error.InvalidEncryptionMode;
    };
    if (update.max_connec) |limit| {
        if (limit >= std.math.maxInt(u32)) {
            problem.* = "max_connec";
            return error.InvalidConnectionLimit;
        }
        // qBittorrent's unrestricted value is -1, also exposed on readback.
        if (limit <= 0) update.max_connec = -1;
    }
    inline for (.{ "save_path", "temp_path" }) |name| {
        if (@field(update, name)) |path| {
            const absent_temp_path = comptime std.mem.eql(u8, name, "temp_path");
            if (!preferences.validPath(path) and !(absent_temp_path and path.len == 0)) {
                problem.* = name;
                return error.InvalidPath;
            }
        }
    }
    return update;
}

fn parsePreferenceFields(arena: std.mem.Allocator, params: *const Params, problem: *[]const u8) !PreferencesUpdate {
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

fn clonePreferencePath(allocator: std.mem.Allocator, existing: []const u8, updated: ?[]const u8) !?[]u8 {
    const path = updated orelse return null;
    return if (std.mem.eql(u8, existing, path)) null else try allocator.dupe(u8, path);
}

fn reportedConnectionLimit(value: u32) i64 {
    return if (value == std.math.maxInt(u32)) -1 else value;
}

fn reportedTransport(transport: TransportDisposition) u8 {
    const tcp = transport.incoming_tcp or transport.outgoing_tcp;
    const utp = transport.toEnableUtp();
    // qBittorrent has no value for disabled transports or for direction.
    if (tcp == utp) return 0;
    return if (tcp) 1 else 2;
}

fn updatedTransport(current: TransportDisposition, update: PreferencesUpdate) TransportDisposition {
    if (update.transport_disposition) |bits| return .fromBitfield(bits);
    if (update.outgoing_tcp == null and update.outgoing_utp == null and
        update.incoming_tcp == null and update.incoming_utp == null)
    {
        return if (update.enable_utp) |enabled| .fromEnableUtp(enabled) else current;
    }
    return .{
        .outgoing_tcp = update.outgoing_tcp orelse current.outgoing_tcp,
        .outgoing_utp = update.outgoing_utp orelse current.outgoing_utp,
        .incoming_tcp = update.incoming_tcp orelse current.incoming_tcp,
        .incoming_utp = update.incoming_utp orelse current.incoming_utp,
    };
}

test "a ratio that JSON cannot hold is refused" {
    for ([_][]const u8{
        "max_ratio=nan",                      "max_ratio=inf", "max_ratio=-inf", "max_ratio=1e999",
        "json=%7B%22max_ratio%22%3A1e999%7D",
    }) |body| {
        var params = try Params.parse(std.testing.allocator, .{ .method = "POST", .path = "/", .body = body });
        defer params.deinit();
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var problem: []const u8 = "json";
        try std.testing.expectError(error.InvalidRatio, parsePreferencesUpdate(arena.allocator(), &params, &problem));
        try std.testing.expectEqualStrings("max_ratio", problem);
    }
}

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
    try std.testing.expectEqualDeep(expected, try parsePreferencesUpdate(arena.allocator(), &params, &problem));
}

test "every preference can be set by JSON and by form" {
    inline for (comptime std.meta.fieldNames(PreferencesUpdate)) |name| {
        const text, const json, const value = switch (@typeInfo(@FieldType(PreferencesUpdate, name)).optional.child) {
            bool => .{ "true", "true", true },
            f64 => .{ "2.5", "2.5", 2.5 },
            []const u8 => .{ "/tmp/example", "\"/tmp/example\"", "/tmp/example" },
            else => .{ "1", "1", 1 },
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
    try std.testing.expectError(error.InvalidBoolean, parsePreferencesUpdate(std.testing.allocator, &params, &problem));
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
    const v2_topic = "xt=urn:btmh:1220000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f&";
    try std.testing.expect(std.mem.indexOf(u8, json.items, "magnet:?" ++ v2_topic) != null);

    // A hybrid torrent whose link had only the v2 hash.
    json.clearRetainingCapacity();
    pure_v2.info_hash_v1 = @splat(0x55);
    try serializeTorrentInfo(allocator, &json, pure_v2);
    try std.testing.expect(std.mem.indexOf(u8, json.items, "\"hash\":\"000102030405060708090a0b0c0d0e0f10111213\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json.items, "\"infohash_v1\":\"5555555555555555555555555555555555555555\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json.items, "magnet:?xt=urn:btih:5555555555555555555555555555555555555555&" ++ v2_topic) != null);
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

/// Each hash is 40 lowercase hex characters, two quotes and a separator.
fn encodePieceHashes(allocator: std.mem.Allocator, hashes: []const u8) ![]u8 {
    std.debug.assert(hashes.len > 0 and hashes.len % 20 == 0);
    const len = try std.math.mul(usize, hashes.len / 20, 43);
    const body = try allocator.alloc(u8, try std.math.add(usize, len, 1));
    for (0..hashes.len / 20) |i| {
        const part = body[43 * i ..][0..43];
        part[0] = if (i == 0) '[' else ',';
        part[1] = '"';
        part[2..42].* = std.fmt.bytesToHex(hashes[i * 20 ..][0..20].*, .lower);
        part[42] = '"';
    }
    body[len] = ']';
    return body;
}

test "pieceHashes uses a single exact size response for multiple hashes" {
    var storage: [87]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    const first: [20]u8 = @splat(0);
    const second: [20]u8 = @splat(0xab);
    const body = try encodePieceHashes(fixed.allocator(), &(first ++ second));
    try std.testing.expectEqualStrings("[\"" ++ "0000000000000000000000000000000000000000" ++ "\",\"" ++ "abababababababababababababababababababab" ++ "\"]", body);
}
