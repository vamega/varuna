//! Live runtime health snapshot behind `GET /api/v2/varuna/warnings`. The
//! snapshot describes conditions that are true now; it never copies log
//! history, tracker URLs, queried hostnames or credentials.
const std = @import("std");
const server = @import("server.zig");
const json_response = @import("json_body.zig");
const dns = @import("../io/dns.zig");
const net = @import("net_compat");

const max_warnings = 7;

const WarningRow = struct {
    code: []const u8,
    severity: []const u8,
    message: json_response.Text,
    action: json_response.Text,
};

const DnsRow = struct {
    backend: []const u8,
    binding_enforced: bool,
    bind_device: []const u8,
    bind_address: []const u8,
};

const FilePoolRow = struct {
    open: u64,
    limit: u64,
    waiting: u64,
};

const Body = struct {
    dns: DnsRow,
    file_pool: FilePoolRow,
    warnings: []const WarningRow,
};

pub fn response(allocator: std.mem.Allocator, manager: anytype) server.Response {
    const el = manager.shared_event_loop orelse return .{ .status = 503, .body = "{\"error\":\"runtime unavailable\"}" };

    const source = &el.source;
    const backend = manager.dnsBackend();
    const enforced = dns.bindingEnforced(backend, source);

    var address_buf: [128]u8 = undefined;
    const bind_address = if (source.address) |address|
        formatAddress(&address_buf, address)
    else
        "";

    var messages: [max_warnings][192]u8 = undefined;
    var actions: [max_warnings][192]u8 = undefined;
    var rows: [max_warnings]WarningRow = undefined;
    var count: usize = 0;

    const add = struct {
        fn call(
            list: []WarningRow,
            index: *usize,
            message_storage: [][192]u8,
            action_storage: [][192]u8,
            code: []const u8,
            severity: []const u8,
            comptime message_fmt: []const u8,
            message_args: anytype,
            comptime action_fmt: []const u8,
            action_args: anytype,
        ) void {
            const at = index.*;
            if (at >= list.len) return;
            const message = cut(std.fmt.bufPrint(&message_storage[at], message_fmt, message_args) catch comptime message_fmt);
            const action = cut(std.fmt.bufPrint(&action_storage[at], action_fmt, action_args) catch comptime action_fmt);
            list[at] = .{
                .code = code,
                .severity = severity,
                .message = json_response.text(message),
                .action = json_response.text(action),
            };
            index.* = at + 1;
        }
    }.call;

    if (source.trouble) |trouble| {
        add(&rows, &count, &messages, &actions, "network_binding_unavailable", "critical", "Torrent network binding is unavailable ({s}); peers, trackers, web seeds and DHT cannot connect until it works again.", .{@errorName(trouble)}, "Check network.bind_device and network.bind_address, and whether that interface or address is available.", .{});
    }
    if (!enforced) {
        add(&rows, &count, &messages, &actions, "dns_binding_unenforced", "warning", "The selected DNS backend does not bind hostname lookups to the configured network interface or address.", .{}, "Build with the Linux DNS backend (-Ddns=linux) and use a DNS server reachable through the selected network, or remove the network binding.", .{});
    }
    if (el.api_server) |api| {
        const unavailable = api.unavailableListenerCount();
        if (unavailable > 0) {
            add(&rows, &count, &messages, &actions, "webapi_listener_unavailable", "warning", "{d} configured WebAPI listening address(es) are unavailable; Varuna will retry.", .{unavailable}, "Check daemon.api_bind and daemon.api_device, and whether the interface or address exists.", .{});
        }
    }
    if (el.log_output) |output| {
        if (output.failed) {
            add(&rows, &count, &messages, &actions, "log_outputs_failed", "critical", "All configured log outputs have failed; new log records cannot be delivered.", .{}, "Check the configured console, file and journal destinations, then restore them or restart the daemon.", .{});
        } else if (outputDegraded(output.stats())) {
            add(&rows, &count, &messages, &actions, "log_output_degraded", "warning", "A configured log output is degraded; some log records may be delayed or lost.", .{}, "Check the log destination and GET /api/v2/varuna/log/stats for delivery details.", .{});
        }
    }
    const files = &el.data_files;
    const waiting = files.waitingCount();
    if (files.limit != 0 and waiting > 0) {
        add(&rows, &count, &messages, &actions, "file_pool_pressure", "warning", "The data file handle pool is full; {d} file request(s) are waiting for capacity.", .{waiting}, "Increase storage.file_pool_size or reduce concurrent transfers.", .{});
    }
    const errors = manager.countErrorTorrents();
    const frozen = manager.frozenCount();
    if (frozen > 0) {
        add(&rows, &count, &messages, &actions, "autotmm_placement_frozen", "warning", "Automatic management stopped for {d} torrent(s) because the requested placement was unavailable.", .{frozen}, "Check category paths and shared files, then re-enable automatic management or move the torrent manually.", .{});
    }
    if (errors > 0) {
        add(&rows, &count, &messages, &actions, "torrents_in_error", "warning", "{d} torrent(s) are in the error state.", .{errors}, "Inspect the error message of each torrent in the torrent list.", .{});
    }

    return json_response.response(allocator, 200, Body{
        .dns = .{
            .backend = @tagName(backend),
            .binding_enforced = enforced,
            .bind_device = source.device orelse "",
            .bind_address = bind_address,
        },
        .file_pool = .{
            .open = @intCast(files.count),
            .limit = @intCast(files.limit),
            .waiting = @intCast(waiting),
        },
        .warnings = rows[0..count],
    });
}

fn outputDegraded(stats: @import("../io/log_output.zig").Stats) bool {
    inline for (.{ stats.console, stats.file, stats.journal }) |destination| {
        if (destination) |d| switch (d.state) {
            .healthy => {},
            else => return true,
        };
    }
    return false;
}

/// The configured source address without its placeholder port.
fn formatAddress(buf: []u8, address: net.Address) []const u8 {
    var writer: std.Io.Writer = .fixed(buf);
    writer.print("{f}", .{address}) catch return "";
    const text = writer.buffered();
    if (std.mem.endsWith(u8, text, ":0")) return text[0 .. text.len - 2];
    return text;
}

fn cut(text: []const u8) []const u8 {
    if (text.len == 0) return "";
    var end = text.len;
    while (end > 0 and text[end - 1] & 0xc0 == 0x80) end -= 1;
    if (end > 0 and text[end - 1] >= 0xc0) end -= 1;
    return text[0..end];
}
