//! Steady-state polling of a known collection. Keep HTTP connections open,
//! send each client's own last RID, and exclude mutations and JSON checks
//! from the sample. In the three-client case all requests go out before we
//! read the first reply. The time is for the whole group.
const std = @import("std");
const printReport = @import("logging").report;
const Shell = @import("shell.zig");
const Node = @import("Node.zig");
const Client = @import("large_install.zig").Client;
const fs = @import("fs_compat");

const Delta = struct {
    rid: u64,
    full_update: bool,
    torrents: std.json.ArrayHashMap(struct {}),
    torrents_removed: []const []const u8,
    trackers: std.json.ArrayHashMap([]const []const u8),
};

const Case = enum {
    transfer,
    page,
    by_name,
    by_speed,
    missing_category,
    unchanged,
    one_change,
    five_changes,
    three_clients,

    fn path(case: Case, rid: u64, buf: []u8) ![]const u8 {
        return switch (case) {
            .transfer => "/api/v2/transfer/info",
            .page => "/api/v2/torrents/info?limit=50",
            .by_name => "/api/v2/torrents/info?limit=50&sort=name",
            .by_speed => "/api/v2/torrents/info?limit=50&sort=dlspeed",
            .missing_category => "/api/v2/torrents/info?limit=50&category=absent",
            else => try std.fmt.bufPrint(buf, "/api/v2/sync/maindata?rid={d}", .{rid}),
        };
    }
};

/// The main thread's time on a CPU. Unlike /proc/PID/stat this is in ns,
/// so it can distinguish a fraction of a millisecond from a delayed reply.
fn cpuNs(pid: std.os.linux.pid_t) !u64 {
    var buf: [128]u8 = undefined;
    var file = try fs.cwd().openFile(try std.fmt.bufPrint(&buf, "/proc/{d}/schedstat", .{pid}), .{});
    defer file.close();
    const text = buf[0..try file.readAll(&buf)];
    return std.fmt.parseInt(u64, std.mem.sliceTo(text, ' '), 10);
}

pub fn measure(shell: *Shell, node: *const Node, client: *Client, polls: usize, torrents: usize, trackers: usize) !void {
    const gpa = shell.allocator;
    const pid = node.process.?.child.id.?;
    try client.send("GET", "/api/v2/sync/maindata?rid=0", "", "");
    // The POST client reuses its body buffer throughout the measurement.
    const first = try std.json.parseFromSlice(Delta, gpa, client.body.items, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    defer first.deinit();
    const full = first.value;
    if (!full.full_update or full.torrents.map.count() != torrents or full.trackers.map.count() != trackers) return error.UnexpectedFullSync;
    for (full.trackers.map.values()) |users| if (users.len != torrents) return error.IncompleteTracker;
    const keys = full.torrents.map.keys();
    const first_hash = try shell.fmt("hashes={s}", .{keys[0]});
    const five = try std.mem.join(gpa, "|", keys[0..@min(5, torrents)]);
    defer gpa.free(five);
    const five_hashes = try shell.fmt("hashes={s}", .{five});

    const ms = try gpa.alloc(f64, polls);
    defer gpa.free(ms);
    const cpu = try gpa.alloc(f64, polls);
    defer gpa.free(cpu);
    var clients: [3]Client = @splat(.{ .port = client.port, .cookie = client.cookie });
    defer for (&clients) |*c| c.deinit();
    printReport("polls={d} torrents={d} trackers={d} full_bytes={d}\n", .{ polls, torrents, trackers, client.body.items.len });
    var rid: [3]u64 = @splat(full.rid);
    for (std.enums.values(Case)) |case| {
        const count: usize = if (case == .three_clients) clients.len else 1;
        const changed: usize = switch (case) {
            .one_change => 1,
            .five_changes => @min(5, torrents),
            else => 0,
        };
        // Start the concurrent clients at the latest state too.
        @memset(rid[1..], rid[0]);
        const warmups = 3;
        for (0..polls + warmups) |i| {
            if (changed != 0) {
                try client.send("POST", "/api/v2/torrents/toggleSequentialDownload", "application/x-www-form-urlencoded", if (changed == 1) first_hash else five_hashes);
            }
            const cpu_begin = try cpuNs(pid);
            const start = Shell.nowSeconds();
            for (clients[0..count], rid[0..count]) |*c, id| {
                var buf: [128]u8 = undefined;
                try c.request("GET", try case.path(id, &buf), "", "");
            }
            for (clients[0..count]) |*c| try c.receive();
            const elapsed = Shell.nowSeconds() - start;
            const cpu_end = try cpuNs(pid);
            if (i >= warmups) {
                ms[i - warmups] = elapsed * 1000;
                cpu[i - warmups] = @as(f64, @floatFromInt(cpu_end - cpu_begin)) / 1e6;
            }
            for (clients[0..count], rid[0..count]) |*c, *id| {
                try checkResponse(gpa, case, c.body.items, id, torrents, keys[0..changed]);
            }
        }
        std.mem.sort(f64, ms, {}, std.sort.asc(f64));
        std.mem.sort(f64, cpu, {}, std.sort.asc(f64));
        printReport("  {s}: median {d:.3} ms, p95 {d:.3} ms, median CPU {d:.3} ms, {d} bytes/client\n", .{
            @tagName(case), ms[polls / 2], ms[(95 * polls - 1) / 100], cpu[polls / 2], clients[0].body.items.len,
        });
    }
}

fn checkResponse(gpa: std.mem.Allocator, case: Case, bytes: []const u8, rid: *u64, torrents: usize, changed: []const []const u8) !void {
    const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    switch (case) {
        .transfer => {
            const totals = try std.json.parseFromSlice(struct { dl_info_speed: u64, up_info_speed: u64 }, gpa, bytes, opts);
            defer totals.deinit();
            if (totals.value.dl_info_speed != 0 or totals.value.up_info_speed != 0) return error.UnexpectedTransfer;
        },
        .page, .by_name, .by_speed, .missing_category => {
            const page = try std.json.parseFromSlice([]const struct { name: []const u8 }, gpa, bytes, opts);
            defer page.deinit();
            const expected = if (case == .missing_category) 0 else @min(50, torrents);
            if (page.value.len != expected) return error.UnexpectedPage;
        },
        else => {
            const parsed = try std.json.parseFromSlice(Delta, gpa, bytes, opts);
            defer parsed.deinit();
            const delta = parsed.value;
            if (delta.full_update or delta.torrents_removed.len != 0 or delta.torrents.map.count() != changed.len or delta.trackers.map.count() != 0) return error.UnexpectedDelta;
            for (changed) |hash| if (!delta.torrents.map.contains(hash)) return error.MissingChange;
            rid.* = delta.rid;
        },
    }
}

test "polling rejects an empty delta when a change is due and keeps the old RID" {
    const empty = "{\"rid\":11,\"full_update\":false,\"torrents\":{},\"torrents_removed\":[],\"trackers\":{}}";
    var rid: u64 = 10;
    try std.testing.expectError(error.UnexpectedDelta, checkResponse(std.testing.allocator, .one_change, empty, &rid, 513, &.{"a"}));
    try std.testing.expectEqual(10, rid);
    try checkResponse(std.testing.allocator, .unchanged, empty, &rid, 513, &.{});
    try std.testing.expectEqual(11, rid);
}
