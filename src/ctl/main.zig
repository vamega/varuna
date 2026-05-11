const std = @import("std");
const varuna = @import("varuna");
const api_client = @import("api_client.zig");
const cli = @import("cli.zig");

pub fn main(init: std.process.Init.Minimal) !void {
    var gpa_state = std.heap.DebugAllocator(.{}){};
    defer _ = gpa_state.deinit();
    const allocator = gpa_state.allocator();

    var args_arena = std.heap.ArenaAllocator.init(allocator);
    defer args_arena.deinit();
    const args = try allocArgs(args_arena.allocator(), init);

    var stdout_buffer: [8192]u8 = undefined;
    var stdout_writer = @import("fs_compat").File.stdout().writer(&stdout_buffer);
    const stdout = &stdout_writer.interface;

    if (args.len <= 1) {
        const cfg = varuna.config.Config{};
        try printUsage(stdout, cfg.daemon.api_bind, cfg.daemon.api_port);
        try stdout.flush();
        return;
    }

    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            const cfg = varuna.config.Config{};
            try printUsage(stdout, cfg.daemon.api_bind, cfg.daemon.api_port);
            try stdout.flush();
            return;
        }
    }

    var loaded_cfg = try varuna.config.loadDefault(allocator);
    defer loaded_cfg.deinit();
    const cfg = loaded_cfg.value;
    const api_port = cfg.daemon.api_port;
    const api_host = cfg.daemon.api_bind;

    const global = cli.parseGlobalOptions(args, .{
        .username = cfg.daemon.api_username,
        .password = cfg.daemon.api_password,
    }) catch |err| {
        try stdout.print("error: invalid global options ({s})\n", .{@errorName(err)});
        try stdout.flush();
        return;
    };
    const api_username = global.username;
    const api_password = global.password;
    const cmd_start = global.command_index;
    const output_format = global.format;

    if (cmd_start >= args.len) {
        try printUsage(stdout, api_host, api_port);
        try stdout.flush();
        return;
    }

    // Login first to get SID
    const sid = doLogin(allocator, stdout, api_host, api_port, api_username, api_password) catch |err| {
        try stdout.print("error: login failed ({s})\n", .{@errorName(err)});
        try stdout.flush();
        return;
    };
    defer if (sid) |s| allocator.free(s);

    if (sid == null) {
        try stdout.print("error: authentication failed (bad credentials?)\n", .{});
        try stdout.flush();
        return;
    }

    const command = args[cmd_start];
    _ = output_format;

    const diagnostic_request = cli.parseDiagnosticRequest(args, cmd_start) catch |err| {
        try stdout.print("error: invalid diagnostic command ({s})\n", .{@errorName(err)});
        try printDiagnosticUsage(stdout);
        try stdout.flush();
        return;
    };

    if (diagnostic_request) |request| {
        var path_buf = try cli.buildDebugGetPath(allocator, request.view, request.hash, request.rid);
        defer path_buf.deinit(allocator);
        try doGet(allocator, stdout, api_host, api_port, path_buf.items, sid);
    } else if (std.mem.eql(u8, command, "list")) {
        try doGet(allocator, stdout, api_host, api_port, "/api/v2/torrents/info", sid);
    } else if (std.mem.eql(u8, command, "status")) {
        if (cmd_start + 1 >= args.len) {
            try stdout.print("usage: varuna-ctl status <hash>\n", .{});
        } else {
            try doGet(allocator, stdout, api_host, api_port, "/api/v2/torrents/info", sid);
        }
    } else if (std.mem.eql(u8, command, "add")) {
        if (cmd_start + 1 >= args.len) {
            try stdout.print("usage: varuna-ctl add <torrent-file|--magnet URI> [--save-path <dir>]\n", .{});
        } else {
            // Parse flags
            var save_path: ?[]const u8 = null;
            var magnet_uri: ?[]const u8 = null;
            var torrent_file: ?[]const u8 = null;

            var i: usize = cmd_start + 1;
            while (i < args.len) : (i += 1) {
                if (std.mem.eql(u8, args[i], "--save-path") and i + 1 < args.len) {
                    save_path = args[i + 1];
                    i += 1;
                } else if (std.mem.eql(u8, args[i], "--magnet") and i + 1 < args.len) {
                    magnet_uri = args[i + 1];
                    i += 1;
                } else if (std.mem.startsWith(u8, args[i], "magnet:")) {
                    // Direct magnet URI without --magnet flag
                    magnet_uri = args[i];
                } else if (torrent_file == null) {
                    torrent_file = args[i];
                }
            }

            if (magnet_uri) |magnet| {
                // Add via magnet link
                var body_buf = std.ArrayList(u8).empty;
                defer body_buf.deinit(allocator);
                try body_buf.print(allocator, "urls={s}", .{magnet});

                var path = std.ArrayList(u8).empty;
                defer path.deinit(allocator);
                try path.appendSlice(allocator, "/api/v2/torrents/add");
                if (save_path) |sp| {
                    try path.print(allocator, "?savepath={s}", .{sp});
                }
                try doPost(allocator, stdout, api_host, api_port, path.items, body_buf.items, sid);
            } else if (torrent_file) |tf| {
                // Add via .torrent file
                const torrent_bytes = try @import("fs_compat").cwd().readFileAlloc(allocator, tf, 16 * 1024 * 1024);
                defer allocator.free(torrent_bytes);

                var path = std.ArrayList(u8).empty;
                defer path.deinit(allocator);
                try path.appendSlice(allocator, "/api/v2/torrents/add");
                if (save_path) |sp| {
                    try path.print(allocator, "?savepath={s}", .{sp});
                }
                try doPost(allocator, stdout, api_host, api_port, path.items, torrent_bytes, sid);
            } else {
                try stdout.print("usage: varuna-ctl add <torrent-file|--magnet URI> [--save-path <dir>]\n", .{});
            }
        }
    } else if (std.mem.eql(u8, command, "pause")) {
        if (cmd_start + 1 >= args.len) {
            try stdout.print("usage: varuna-ctl pause <hash>\n", .{});
        } else {
            var body = std.ArrayList(u8).empty;
            defer body.deinit(allocator);
            try body.print(allocator, "hashes={s}", .{args[cmd_start + 1]});
            try doPost(allocator, stdout, api_host, api_port, "/api/v2/torrents/pause", body.items, sid);
        }
    } else if (std.mem.eql(u8, command, "resume")) {
        if (cmd_start + 1 >= args.len) {
            try stdout.print("usage: varuna-ctl resume <hash>\n", .{});
        } else {
            var body = std.ArrayList(u8).empty;
            defer body.deinit(allocator);
            try body.print(allocator, "hashes={s}", .{args[cmd_start + 1]});
            try doPost(allocator, stdout, api_host, api_port, "/api/v2/torrents/resume", body.items, sid);
        }
    } else if (std.mem.eql(u8, command, "delete")) {
        if (cmd_start + 1 >= args.len) {
            try stdout.print("usage: varuna-ctl delete <hash> [--delete-files]\n", .{});
        } else {
            // Check for --delete-files flag
            var delete_files = false;
            var i: usize = cmd_start + 2;
            while (i < args.len) : (i += 1) {
                if (std.mem.eql(u8, args[i], "--delete-files")) {
                    delete_files = true;
                }
            }
            var body = std.ArrayList(u8).empty;
            defer body.deinit(allocator);
            try body.print(allocator, "hashes={s}&deleteFiles={s}", .{
                args[cmd_start + 1],
                if (delete_files) @as([]const u8, "true") else @as([]const u8, "false"),
            });
            try doPost(allocator, stdout, api_host, api_port, "/api/v2/torrents/delete", body.items, sid);
        }
    } else if (std.mem.eql(u8, command, "set-pref")) {
        if (cmd_start + 2 >= args.len) {
            try stdout.print("usage: varuna-ctl set-pref <key> <value>\n", .{});
            try stdout.print("  keys: dht, pex, dl_limit, up_limit, max_ratio, ...\n", .{});
        } else {
            const key = args[cmd_start + 1];
            const val = args[cmd_start + 2];
            var body_buf = std.ArrayList(u8).empty;
            defer body_buf.deinit(allocator);
            try body_buf.print(allocator, "{s}={s}", .{ key, val });
            try doPost(allocator, stdout, api_host, api_port, "/api/v2/app/setPreferences", body_buf.items, sid);
        }
    } else if (std.mem.eql(u8, command, "get-pref")) {
        try doGet(allocator, stdout, api_host, api_port, "/api/v2/app/preferences", sid);
    } else if (std.mem.eql(u8, command, "version")) {
        try doGet(allocator, stdout, api_host, api_port, "/api/v2/app/webapiVersion", sid);
    } else if (std.mem.eql(u8, command, "stats")) {
        try doGet(allocator, stdout, api_host, api_port, "/api/v2/transfer/info", sid);
    } else if (std.mem.eql(u8, command, "set-dl-limit")) {
        if (cmd_start + 2 >= args.len) {
            try stdout.print("usage: varuna-ctl set-dl-limit <hash|global> <bytes-per-sec>\n", .{});
        } else {
            const target = args[cmd_start + 1];
            const limit = args[cmd_start + 2];
            if (std.mem.eql(u8, target, "global")) {
                var body_buf = std.ArrayList(u8).empty;
                defer body_buf.deinit(allocator);
                try body_buf.print(allocator, "dl_limit={s}", .{limit});
                try doPost(allocator, stdout, api_host, api_port, "/api/v2/app/setPreferences", body_buf.items, sid);
            } else {
                var body_buf = std.ArrayList(u8).empty;
                defer body_buf.deinit(allocator);
                try body_buf.print(allocator, "hashes={s}&limit={s}", .{ target, limit });
                try doPost(allocator, stdout, api_host, api_port, "/api/v2/torrents/setDownloadLimit", body_buf.items, sid);
            }
        }
    } else if (std.mem.eql(u8, command, "set-ul-limit")) {
        if (cmd_start + 2 >= args.len) {
            try stdout.print("usage: varuna-ctl set-ul-limit <hash|global> <bytes-per-sec>\n", .{});
        } else {
            const target = args[cmd_start + 1];
            const limit = args[cmd_start + 2];
            if (std.mem.eql(u8, target, "global")) {
                var body_buf = std.ArrayList(u8).empty;
                defer body_buf.deinit(allocator);
                try body_buf.print(allocator, "up_limit={s}", .{limit});
                try doPost(allocator, stdout, api_host, api_port, "/api/v2/app/setPreferences", body_buf.items, sid);
            } else {
                var body_buf = std.ArrayList(u8).empty;
                defer body_buf.deinit(allocator);
                try body_buf.print(allocator, "hashes={s}&limit={s}", .{ target, limit });
                try doPost(allocator, stdout, api_host, api_port, "/api/v2/torrents/setUploadLimit", body_buf.items, sid);
            }
        }
    } else if (std.mem.eql(u8, command, "get-dl-limit")) {
        if (cmd_start + 1 >= args.len) {
            try stdout.print("usage: varuna-ctl get-dl-limit <hash|global>\n", .{});
        } else {
            const target = args[cmd_start + 1];
            if (std.mem.eql(u8, target, "global")) {
                try doGet(allocator, stdout, api_host, api_port, "/api/v2/app/preferences", sid);
            } else {
                var body_buf = std.ArrayList(u8).empty;
                defer body_buf.deinit(allocator);
                try body_buf.print(allocator, "hashes={s}", .{target});
                try doPost(allocator, stdout, api_host, api_port, "/api/v2/torrents/downloadLimit", body_buf.items, sid);
            }
        }
    } else if (std.mem.eql(u8, command, "get-ul-limit")) {
        if (cmd_start + 1 >= args.len) {
            try stdout.print("usage: varuna-ctl get-ul-limit <hash|global>\n", .{});
        } else {
            const target = args[cmd_start + 1];
            if (std.mem.eql(u8, target, "global")) {
                try doGet(allocator, stdout, api_host, api_port, "/api/v2/app/preferences", sid);
            } else {
                var body_buf = std.ArrayList(u8).empty;
                defer body_buf.deinit(allocator);
                try body_buf.print(allocator, "hashes={s}", .{target});
                try doPost(allocator, stdout, api_host, api_port, "/api/v2/torrents/uploadLimit", body_buf.items, sid);
            }
        }
    } else if (std.mem.eql(u8, command, "move")) {
        // Routes through the varuna-native async move endpoint.
        // Fire-and-forget: prints the assigned job id; the operator
        // can poll progress via the GET endpoint listed in
        // docs/api-compatibility.md. The qBittorrent-compatible
        // /api/v2/torrents/setLocation path now returns 400 with a
        // pointer to this endpoint.
        if (cmd_start + 2 >= args.len) {
            try stdout.print("usage: varuna-ctl move <hash> <new-path>\n", .{});
        } else {
            var body_buf = std.ArrayList(u8).empty;
            defer body_buf.deinit(allocator);
            try body_buf.print(allocator, "hashes={s}&location={s}", .{ args[cmd_start + 1], args[cmd_start + 2] });
            try doPost(allocator, stdout, api_host, api_port, "/api/v2/varuna/torrents/move", body_buf.items, sid);
        }
    } else if (std.mem.eql(u8, command, "move-status")) {
        if (cmd_start + 1 >= args.len) {
            try stdout.print("usage: varuna-ctl move-status <job-id>\n", .{});
        } else {
            var path_buf = std.ArrayList(u8).empty;
            defer path_buf.deinit(allocator);
            try path_buf.print(allocator, "/api/v2/varuna/torrents/move/{s}", .{args[cmd_start + 1]});
            try doGet(allocator, stdout, api_host, api_port, path_buf.items, sid);
        }
    } else if (std.mem.eql(u8, command, "move-cancel")) {
        if (cmd_start + 1 >= args.len) {
            try stdout.print("usage: varuna-ctl move-cancel <job-id>\n", .{});
        } else {
            var path_buf = std.ArrayList(u8).empty;
            defer path_buf.deinit(allocator);
            try path_buf.print(allocator, "/api/v2/varuna/torrents/move/{s}/cancel", .{args[cmd_start + 1]});
            try doPost(allocator, stdout, api_host, api_port, path_buf.items, "", sid);
        }
    } else if (std.mem.eql(u8, command, "move-commit")) {
        if (cmd_start + 1 >= args.len) {
            try stdout.print("usage: varuna-ctl move-commit <job-id>\n", .{});
        } else {
            var path_buf = std.ArrayList(u8).empty;
            defer path_buf.deinit(allocator);
            try path_buf.print(allocator, "/api/v2/varuna/torrents/move/{s}/commit", .{args[cmd_start + 1]});
            try doPost(allocator, stdout, api_host, api_port, path_buf.items, "", sid);
        }
    } else if (std.mem.eql(u8, command, "add-tracker")) {
        if (cmd_start + 2 >= args.len) {
            try stdout.print("usage: varuna-ctl add-tracker <hash> <url> [<url2> ...]\n", .{});
        } else {
            const hash = args[cmd_start + 1];
            // Collect all URLs after hash, join with %0A (newline-encoded)
            var urls_buf = std.ArrayList(u8).empty;
            defer urls_buf.deinit(allocator);
            var i: usize = cmd_start + 2;
            while (i < args.len) : (i += 1) {
                if (i > cmd_start + 2) try urls_buf.appendSlice(allocator, "%0A");
                try urls_buf.appendSlice(allocator, args[i]);
            }
            var body_buf = std.ArrayList(u8).empty;
            defer body_buf.deinit(allocator);
            try body_buf.print(allocator, "hash={s}&urls={s}", .{ hash, urls_buf.items });
            try doPost(allocator, stdout, api_host, api_port, "/api/v2/torrents/addTrackers", body_buf.items, sid);
        }
    } else if (std.mem.eql(u8, command, "remove-tracker")) {
        if (cmd_start + 2 >= args.len) {
            try stdout.print("usage: varuna-ctl remove-tracker <hash> <url> [<url2> ...]\n", .{});
        } else {
            const hash = args[cmd_start + 1];
            // Collect all URLs after hash, join with | (pipe-separated)
            var urls_buf = std.ArrayList(u8).empty;
            defer urls_buf.deinit(allocator);
            var i: usize = cmd_start + 2;
            while (i < args.len) : (i += 1) {
                if (i > cmd_start + 2) try urls_buf.appendSlice(allocator, "%7C");
                try urls_buf.appendSlice(allocator, args[i]);
            }
            var body_buf = std.ArrayList(u8).empty;
            defer body_buf.deinit(allocator);
            try body_buf.print(allocator, "hash={s}&urls={s}", .{ hash, urls_buf.items });
            try doPost(allocator, stdout, api_host, api_port, "/api/v2/torrents/removeTrackers", body_buf.items, sid);
        }
    } else if (std.mem.eql(u8, command, "edit-tracker")) {
        if (cmd_start + 3 >= args.len) {
            try stdout.print("usage: varuna-ctl edit-tracker <hash> <old-url> <new-url>\n", .{});
        } else {
            var body_buf = std.ArrayList(u8).empty;
            defer body_buf.deinit(allocator);
            try body_buf.print(allocator, "hash={s}&origUrl={s}&newUrl={s}", .{ args[cmd_start + 1], args[cmd_start + 2], args[cmd_start + 3] });
            try doPost(allocator, stdout, api_host, api_port, "/api/v2/torrents/editTracker", body_buf.items, sid);
        }
    } else if (std.mem.eql(u8, command, "ban")) {
        if (cmd_start + 1 >= args.len) {
            try stdout.print("usage: varuna-ctl ban <ip> [--reason <text>]\n", .{});
        } else {
            const ip = args[cmd_start + 1];
            // Parse optional --reason flag (reserved for future use)
            var i: usize = cmd_start + 2;
            while (i < args.len) : (i += 1) {
                if (std.mem.eql(u8, args[i], "--reason") and i + 1 < args.len) {
                    i += 1; // skip the reason value
                }
            }
            var body_buf = std.ArrayList(u8).empty;
            defer body_buf.deinit(allocator);
            try body_buf.print(allocator, "peers={s}:0", .{ip});
            try doPost(allocator, stdout, api_host, api_port, "/api/v2/transfer/banPeers", body_buf.items, sid);
        }
    } else if (std.mem.eql(u8, command, "unban")) {
        if (cmd_start + 1 >= args.len) {
            try stdout.print("usage: varuna-ctl unban <ip>\n", .{});
        } else {
            var body_buf = std.ArrayList(u8).empty;
            defer body_buf.deinit(allocator);
            try body_buf.print(allocator, "ips={s}", .{args[cmd_start + 1]});
            try doPost(allocator, stdout, api_host, api_port, "/api/v2/transfer/unbanPeers", body_buf.items, sid);
        }
    } else if (std.mem.eql(u8, command, "banlist")) {
        // Always outputs JSON from API (--json flag accepted for compatibility)
        try doGet(allocator, stdout, api_host, api_port, "/api/v2/transfer/bannedPeers", sid);
    } else if (std.mem.eql(u8, command, "import-banlist")) {
        if (cmd_start + 1 >= args.len) {
            try stdout.print("usage: varuna-ctl import-banlist <file> [--format auto|dat|p2p|cidr]\n", .{});
        } else {
            const file_path = args[cmd_start + 1];
            var format: []const u8 = "auto";
            var i: usize = cmd_start + 2;
            while (i < args.len) : (i += 1) {
                if (std.mem.eql(u8, args[i], "--format") and i + 1 < args.len) {
                    format = args[i + 1];
                    i += 1;
                }
            }

            // Read the file and POST it
            const file_data = @import("fs_compat").cwd().readFileAlloc(allocator, file_path, 64 * 1024 * 1024) catch |err| {
                try stdout.print("error: could not read file: {s}\n", .{@errorName(err)});
                try stdout.flush();
                return;
            };
            defer allocator.free(file_data);

            // Build body with format parameter followed by file content
            var body_buf = std.ArrayList(u8).empty;
            defer body_buf.deinit(allocator);
            try body_buf.print(allocator, "format={s}&file=", .{format});
            try body_buf.appendSlice(allocator, file_data);
            try doPost(allocator, stdout, api_host, api_port, "/api/v2/transfer/importBanList", body_buf.items, sid);
        }
    } else if (std.mem.eql(u8, command, "queue-top")) {
        if (cmd_start + 1 >= args.len) {
            try stdout.print("usage: varuna-ctl queue-top <hash>\n", .{});
        } else {
            var body_buf = std.ArrayList(u8).empty;
            defer body_buf.deinit(allocator);
            try body_buf.print(allocator, "hashes={s}", .{args[cmd_start + 1]});
            try doPost(allocator, stdout, api_host, api_port, "/api/v2/torrents/topPrio", body_buf.items, sid);
        }
    } else if (std.mem.eql(u8, command, "queue-bottom")) {
        if (cmd_start + 1 >= args.len) {
            try stdout.print("usage: varuna-ctl queue-bottom <hash>\n", .{});
        } else {
            var body_buf = std.ArrayList(u8).empty;
            defer body_buf.deinit(allocator);
            try body_buf.print(allocator, "hashes={s}", .{args[cmd_start + 1]});
            try doPost(allocator, stdout, api_host, api_port, "/api/v2/torrents/bottomPrio", body_buf.items, sid);
        }
    } else if (std.mem.eql(u8, command, "queue-up")) {
        if (cmd_start + 1 >= args.len) {
            try stdout.print("usage: varuna-ctl queue-up <hash>\n", .{});
        } else {
            var body_buf = std.ArrayList(u8).empty;
            defer body_buf.deinit(allocator);
            try body_buf.print(allocator, "hashes={s}", .{args[cmd_start + 1]});
            try doPost(allocator, stdout, api_host, api_port, "/api/v2/torrents/increasePrio", body_buf.items, sid);
        }
    } else if (std.mem.eql(u8, command, "queue-down")) {
        if (cmd_start + 1 >= args.len) {
            try stdout.print("usage: varuna-ctl queue-down <hash>\n", .{});
        } else {
            var body_buf = std.ArrayList(u8).empty;
            defer body_buf.deinit(allocator);
            try body_buf.print(allocator, "hashes={s}", .{args[cmd_start + 1]});
            try doPost(allocator, stdout, api_host, api_port, "/api/v2/torrents/decreasePrio", body_buf.items, sid);
        }
    } else if (std.mem.eql(u8, command, "shutdown")) {
        // Parse optional --timeout flag
        var timeout: ?[]const u8 = null;
        var i: usize = cmd_start + 1;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--timeout") and i + 1 < args.len) {
                timeout = args[i + 1];
                i += 1;
            }
        }
        var body_buf = std.ArrayList(u8).empty;
        defer body_buf.deinit(allocator);
        if (timeout) |t| {
            try body_buf.print(allocator, "timeout={s}", .{t});
        }
        try doPost(allocator, stdout, api_host, api_port, "/api/v2/app/shutdown", body_buf.items, sid);
        try stdout.print("Shutdown initiated\n", .{});
    } else if (std.mem.eql(u8, command, "api")) {
        if (cmd_start + 2 >= args.len) {
            try stdout.print("usage: varuna-ctl api get <path>\n", .{});
            try stdout.print("       varuna-ctl api post <path> [body]\n", .{});
        } else {
            const verb = args[cmd_start + 1];
            const path = args[cmd_start + 2];
            if (std.mem.eql(u8, verb, "get")) {
                try doGet(allocator, stdout, api_host, api_port, path, sid);
            } else if (std.mem.eql(u8, verb, "post")) {
                const body = if (cmd_start + 3 < args.len) args[cmd_start + 3] else "";
                try doPost(allocator, stdout, api_host, api_port, path, body, sid);
            } else {
                try stdout.print("usage: varuna-ctl api get <path>\n", .{});
                try stdout.print("       varuna-ctl api post <path> [body]\n", .{});
            }
        }
    } else {
        try stdout.print("unknown command: {s}\n\n", .{command});
        try printUsage(stdout, api_host, api_port);
    }

    try stdout.flush();
}

fn allocArgs(allocator: std.mem.Allocator, init: std.process.Init.Minimal) ![]const []const u8 {
    const raw_args = try init.args.toSlice(allocator);
    const args = try allocator.alloc([]const u8, raw_args.len);
    for (raw_args, 0..) |arg, i| {
        args[i] = arg;
    }
    return args;
}

/// Login to the daemon API and return the SID cookie value.
/// Returns null if credentials are rejected, error on connection failure.
fn doLogin(
    allocator: std.mem.Allocator,
    stdout: *std.Io.Writer,
    host: []const u8,
    port: u16,
    username: []const u8,
    password: []const u8,
) !?[]u8 {
    _ = stdout;
    var client = api_client.Client.init(allocator, host, port);
    defer client.deinit();
    if (!try client.login(username, password)) return null;
    return try allocator.dupe(u8, client.sid.?);
}

fn doGet(
    allocator: std.mem.Allocator,
    stdout: *std.Io.Writer,
    host: []const u8,
    port: u16,
    path: []const u8,
    sid: ?[]const u8,
) !void {
    var client = api_client.Client.init(allocator, host, port);
    defer client.deinit();
    if (sid) |s| client.sid = try allocator.dupe(u8, s);

    const response = client.request(.{
        .method = "GET",
        .path = path,
    }) catch |err| {
        try stdout.print("error: request failed ({s})\n", .{@errorName(err)});
        return;
    };
    defer response.deinit(allocator);

    try stdout.print("{s}\n", .{response.body});
}

fn doPost(
    allocator: std.mem.Allocator,
    stdout: *std.Io.Writer,
    host: []const u8,
    port: u16,
    path: []const u8,
    body: []const u8,
    sid: ?[]const u8,
) !void {
    var client = api_client.Client.init(allocator, host, port);
    defer client.deinit();
    if (sid) |s| client.sid = try allocator.dupe(u8, s);

    const response = client.request(.{
        .method = "POST",
        .path = path,
        .body = body,
        .content_type = contentTypeForPostBody(body),
    }) catch |err| {
        try stdout.print("error: request failed ({s})\n", .{@errorName(err)});
        return;
    };
    defer response.deinit(allocator);

    try stdout.print("{s}\n", .{response.body});
}

fn contentTypeForPostBody(body: []const u8) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, body, '=')) |_| return "application/x-www-form-urlencoded";
    return null;
}

fn printUsage(stdout: *std.Io.Writer, host: []const u8, port: u16) !void {
    try stdout.print("varuna-ctl: control the varuna daemon\n\n", .{});
    try stdout.print("options:\n", .{});
    try stdout.print("  --username <user>              API username (default: admin)\n", .{});
    try stdout.print("  --password <pass>              API password (default: adminadmin)\n", .{});
    try stdout.print("  --format <human|json>          output format (default: human)\n", .{});
    try stdout.print("\ncommands:\n", .{});
    try stdout.print("  list                           list all torrents\n", .{});
    try stdout.print("  add <torrent-file>             add torrent\n", .{});
    try stdout.print("  status <hash>                  torrent details\n", .{});
    try stdout.print("  pause <hash>                   pause torrent\n", .{});
    try stdout.print("  resume <hash>                  resume torrent\n", .{});
    try stdout.print("  delete <hash> [--delete-files] delete torrent (optionally remove data)\n", .{});
    try stdout.print("  set-dl-limit <hash|global> <N> set download limit (bytes/sec, 0=off)\n", .{});
    try stdout.print("  set-ul-limit <hash|global> <N> set upload limit (bytes/sec, 0=off)\n", .{});
    try stdout.print("  get-dl-limit <hash|global>     get download limit\n", .{});
    try stdout.print("  get-ul-limit <hash|global>     get upload limit\n", .{});
    try stdout.print("  move <hash> <path>             move torrent data to new path\n", .{});
    try stdout.print("  peers <hash> [--rid N]         torrent peer delta snapshot\n", .{});
    try stdout.print("  conn-diagnostics <hash>        connection diagnostics\n", .{});
    try stdout.print("  diagnostics <hash>             alias for conn-diagnostics\n", .{});
    try stdout.print("  trackers <hash>                torrent trackers\n", .{});
    try stdout.print("  properties <hash>              torrent properties\n", .{});
    try stdout.print("  maindata [--rid N]             sync maindata snapshot\n", .{});
    try stdout.print("  add-tracker <hash> <url> ...    add tracker URL(s)\n", .{});
    try stdout.print("  remove-tracker <hash> <url> ... remove tracker URL(s)\n", .{});
    try stdout.print("  edit-tracker <hash> <old> <new> replace a tracker URL\n", .{});
    try stdout.print("  ban <ip> [--reason <text>]      ban a peer IP\n", .{});
    try stdout.print("  unban <ip>                     unban a peer IP\n", .{});
    try stdout.print("  banlist [--json]               list banned peers\n", .{});
    try stdout.print("  import-banlist <file>           import ipfilter file\n", .{});
    try stdout.print("  queue-top <hash>               move torrent to top of queue\n", .{});
    try stdout.print("  queue-bottom <hash>            move torrent to bottom of queue\n", .{});
    try stdout.print("  queue-up <hash>                increase torrent queue priority\n", .{});
    try stdout.print("  queue-down <hash>              decrease torrent queue priority\n", .{});
    try stdout.print("  set-pref <key> <value>         set a daemon preference (dht, pex, ...)\n", .{});
    try stdout.print("  get-pref                       show all daemon preferences\n", .{});
    try stdout.print("  shutdown [--timeout <secs>]     graceful daemon shutdown\n", .{});
    try stdout.print("  version                        daemon API version\n", .{});
    try stdout.print("  stats                          global transfer stats\n", .{});
    try stdout.print("  api get <path>                 GET an API path\n", .{});
    try stdout.print("  api post <path> [body]         POST an API path\n", .{});
    try stdout.print("\ndaemon: http://{s}:{}\n", .{ host, port });
}

fn printDiagnosticUsage(stdout: *std.Io.Writer) !void {
    try stdout.print("usage: varuna-ctl peers <hash> [--rid N]\n", .{});
    try stdout.print("       varuna-ctl conn-diagnostics <hash>\n", .{});
    try stdout.print("       varuna-ctl diagnostics <hash>\n", .{});
    try stdout.print("       varuna-ctl trackers <hash>\n", .{});
    try stdout.print("       varuna-ctl properties <hash>\n", .{});
    try stdout.print("       varuna-ctl maindata [--rid N]\n", .{});
}
