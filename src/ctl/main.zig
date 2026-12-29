const std = @import("std");
const varuna = @import("varuna");
const api_client = @import("api_client.zig");
const cli = @import("cli.zig");
const target = @import("target.zig");
const fs = @import("fs_compat");

const Writer = std.Io.Writer;
const logging = @import("logging");
const log = logging.scoped(.ctl);
pub const std_options: std.Options = .{ .logFn = logging.stdLog };

/// Exit code 0 only if the daemon accepted the request.
pub fn main(init: std.process.Init.Minimal) u8 {
    var gpa_state = std.heap.DebugAllocator(.{}){};
    defer _ = gpa_state.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa_state.allocator());
    defer arena_state.deinit();

    var stdout_buffer: [8192]u8 = undefined;
    var stdout_writer = fs.File.stdout().writer(&stdout_buffer);
    var stderr_buffer: [1024]u8 = undefined;
    var stderr_writer = fs.File.stderr().writer(&stderr_buffer);
    const stderr = &stderr_writer.interface;

    var exit_code = run(arena_state.allocator(), init, &stdout_writer.interface, stderr) catch |err| blk: {
        log.err("command failed", .{ .reason = err });
        break :blk 1;
    };
    stdout_writer.interface.flush() catch {
        exit_code = 1;
    };
    stderr.flush() catch {};
    return exit_code;
}

fn run(arena: std.mem.Allocator, init: std.process.Init.Minimal, stdout: *Writer, stderr: *Writer) !u8 {
    const raw_args = try init.args.toSlice(arena);
    const args = try arena.alloc([]const u8, raw_args.len);
    for (args, raw_args) |*arg, raw| arg.* = raw;

    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V")) {
            try stdout.print("varuna-ctl {s}\n", .{varuna.version.string});
            return 0;
        }
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try printUsage(stdout);
            return 0;
        }
    }

    // Lives as long as the process.
    const config = (try varuna.config.loadDefault(arena)).value;
    logging.configure(try config.logging.options(), null);
    const cfg = config.daemon;
    var options = cli.GlobalOptions{ .username = cfg.api_username, .password = cfg.api_password };
    const command_index = cli.parseGlobalOptions(args, &options) catch |err| {
        log.err("invalid global options", .{ .reason = err });
        return 1;
    };
    if (command_index == args.len) {
        try printUsage(stderr);
        return 1;
    }

    const command = cli.find(args[command_index]) catch {
        log.err("unknown command (see varuna-ctl --help)", .{ .command = args[command_index] });
        return 1;
    };
    const request = cli.buildRequest(arena, command, args[command_index + 1 ..], readFile) catch |err| {
        log.err("invalid arguments", .{ .reason = err, .command = command.name, .usage = command.args });
        return 1;
    };
    const resolved = cli.resolveTarget(options, cfg.apiHost(), cfg.api_port) catch |err| {
        log.err("invalid --url", .{ .reason = target.describe(err), .value = options.url orelse "" });
        return 1;
    };

    var client = api_client.Client{
        .arena = arena,
        .scheme = resolved.scheme,
        .host = resolved.host,
        .port = resolved.port,
        .base_path = resolved.base_path,
        .ca_file = options.ca_file,
    };
    client.login(options.username, options.password) catch |err| {
        log.err("login failed", .{ .reason = reason(err) });
        return 1;
    };
    const reply = client.send(request) catch |err| {
        log.err("request failed", .{ .reason = reason(err) });
        return 1;
    };
    switch (reply) {
        .failed => |response| {
            log.err("HTTP request failed", .{ .status = response.status, .body = response.body });
            return 1;
        },
        .ok => |response| {
            // Older qBittorrent-compatible servers report a no-op add in the body;
            // newer servers use an HTTP conflict and were handled above.
            if (std.mem.eql(u8, response.body, "Fails.")) {
                log.err("the daemon added nothing. Is the torrent there already?", .{});
                return 1;
            }
            if (std.mem.eql(u8, command.name, "add")) {
                if (try printAddReply(arena, stdout, response.body, options.format)) |ok| {
                    if (!ok) return 1;
                } else try printBody(arena, stdout, response.body, options.format);
            } else if (std.mem.eql(u8, command.name, "metrics")) {
                // Preserve Prometheus framing, including the final newline.
                try stdout.writeAll(response.body);
            } else try printBody(arena, stdout, response.body, options.format);
            if (command.done) |text| try stdout.print("{s}\n", .{text});
            return 0;
        },
    }
}

fn reason(err: anyerror) []const u8 {
    return switch (err) {
        error.TlsCertVerifyFailed => "the daemon's TLS certificate could not be verified",
        error.TlsHandshakeFailed => "the TLS handshake with the daemon failed",
        error.TlsInitFailed, error.TlsSslFailed => "TLS could not be started",
        error.CertificateLoadFailed => "the CA certificate file could not be loaded",
        error.HttpsNotSupported, error.TlsNotAvailable => "this build does not support HTTPS",
        error.TlsReadFailed, error.TlsWriteFailed => "the encrypted connection failed",
        error.AuthenticationFailed => "authentication failed",
        else => @errorName(err),
    };
}

fn readFile(arena: std.mem.Allocator, path: []const u8) anyerror![]const u8 {
    return fs.cwd().readFileAlloc(arena, path, 64 * 1024 * 1024);
}

fn printBody(arena: std.mem.Allocator, stdout: *Writer, body: []const u8, format: cli.Format) !void {
    if (format == .human) {
        // Numbers stay as the daemon wrote them.
        if (std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{ .parse_numbers = false })) |value| {
            try stdout.print("{f}\n", .{std.json.fmt(value, .{ .whitespace = .indent_2 })});
            return;
        } else |_| {}
    }
    try stdout.print("{s}\n", .{body});
}

/// Presents a qBittorrent 5.3.2 `torrents/add` summary. Returns null when the
/// body is not such a summary (a legacy `Ok.` or an empty reply), so the caller
/// prints it as before. `false` means the reply says nothing was added.
fn printAddReply(arena: std.mem.Allocator, stdout: *Writer, body: []const u8, format: cli.Format) !?bool {
    const Summary = struct {
        success_count: i64 = 0,
        failure_count: i64 = 0,
        pending_count: i64 = 0,
        added_torrent_ids: []const []const u8 = &.{},
    };
    const summary = std.json.parseFromSliceLeaky(Summary, arena, body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return null;
    if (format != .human) {
        try stdout.print("{s}\n", .{body});
        return true;
    }
    if (summary.success_count == 0 and summary.pending_count == 0) {
        log.err("the daemon added nothing. Is the torrent there already?", .{});
        return false;
    }
    try stdout.print("Added {d} torrent(s).", .{summary.success_count});
    if (summary.pending_count > 0) try stdout.print(" {d} waiting for a URL.", .{summary.pending_count});
    if (summary.failure_count > 0) try stdout.print(" {d} failed.", .{summary.failure_count});
    try stdout.writeAll("\n");
    return true;
}

fn printUsage(w: *Writer) !void {
    try w.writeAll(
        \\varuna-ctl: control the varuna daemon
        \\
        \\usage: varuna-ctl [options] <command> [arguments]
        \\
        \\options:
        \\  -h, --help             show this help
        \\  -V, --version          print the program version
        \\  --username <user>      API username (default: from the config file)
        \\  --password <pass>      API password (default: from the config file)
        \\  --url <target>         daemon address: host[:port] (HTTP, default 8080),
        \\                         http://host[:port][/prefix], or
        \\                         https://host[:port][/prefix] (default: config file)
        \\  --ca-file <file>       trust certificates signed by the CAs in FILE (PEM)
        \\  --format <json|human>  human indents the JSON (default: json)
        \\
        \\HTTPS verifies the server certificate and host name/IP; SSL_CERT_FILE and
        \\NIX_SSL_CERT_FILE are read too.
        \\
        \\commands:
        \\
    );
    for (cli.commands) |command| {
        try w.print("  {s} {s}\n      {s}\n", .{ command.name, command.args, command.help });
    }
    try w.writeAll("\nExit code 0 means that the daemon accepted the request.\n");
}
