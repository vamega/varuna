const std = @import("std");
const fs = @import("fs_compat");
const CountingAllocator = @import("counting_allocator.zig").CountingAllocator;
const workloads = @import("workloads.zig");

var stdout_buffer: [4096]u8 = undefined;

pub fn main(init: std.process.Init.Minimal) !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer {
        const status = gpa.deinit();
        if (status != .ok) std.debug.panic("leaked memory in varuna-perf", .{});
    }

    var args_arena = std.heap.ArenaAllocator.init(gpa.allocator());
    defer args_arena.deinit();
    const args = try allocArgs(args_arena.allocator(), init);

    var config = workloads.Config{};
    var scenario: ?workloads.Scenario = null;

    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "list")) {
            try printScenarioList();
            return;
        }
        if (std.mem.startsWith(u8, arg, "--iterations=")) {
            config.iterations = try std.fmt.parseUnsigned(usize, arg["--iterations=".len..], 10);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--scale=")) {
            config.scale = try std.fmt.parseUnsigned(usize, arg["--scale=".len..], 10);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--peers=")) {
            config.peers = try std.fmt.parseUnsigned(usize, arg["--peers=".len..], 10);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--torrents=")) {
            config.torrents = try std.fmt.parseUnsigned(usize, arg["--torrents=".len..], 10);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--trackers=")) {
            config.trackers = try std.fmt.parseUnsigned(u8, arg["--trackers=".len..], 10);
            if (config.trackers > workloads.max_shared_trackers) return error.InvalidArgument;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--clients=")) {
            config.clients = try std.fmt.parseUnsigned(usize, arg["--clients=".len..], 10);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--body-bytes=")) {
            config.body_bytes = try std.fmt.parseUnsigned(usize, arg["--body-bytes=".len..], 10);
            continue;
        }
        scenario = workloads.Scenario.parse(arg) orelse {
            @import("logging").scoped(.perf).err("unknown scenario", .{ .scenario = arg });
            try printScenarioList();
            return error.InvalidArgument;
        };
    }

    if (scenario == null) {
        try printScenarioList();
        return;
    }

    var counting = CountingAllocator.init(gpa.allocator());
    const result = try workloads.run(scenario.?, &counting, config);
    try printResult(result);
}

fn allocArgs(allocator: std.mem.Allocator, init: std.process.Init.Minimal) ![]const []const u8 {
    const raw_args = try init.args.toSlice(allocator);
    const args = try allocator.alloc([]const u8, raw_args.len);
    for (raw_args, 0..) |arg, i| {
        args[i] = arg;
    }
    return args;
}

fn printScenarioList() !void {
    var writer = fs.File.stdout().writer(&stdout_buffer);
    const stdout = &writer.interface;
    try stdout.print("scenarios:\n", .{});
    inline for (@typeInfo(workloads.Scenario).@"enum".field_names) |field_name| {
        try stdout.print("  {s}\n", .{field_name});
    }
    try stdout.flush();
}

fn printResult(result: workloads.Result) !void {
    var writer = fs.File.stdout().writer(&stdout_buffer);
    const stdout = &writer.interface;
    try stdout.print(
        "scenario={s} iterations={} elapsed_ns={} checksum={} alloc_calls={} resize_calls={} remap_calls={} free_calls={} failed_allocs={} failed_resizes={} failed_remaps={} bytes_allocated={} bytes_freed={} live_bytes={} peak_live_bytes={}\n",
        .{
            result.scenario,
            result.iterations,
            result.elapsed_ns,
            result.checksum,
            result.allocator.alloc_calls,
            result.allocator.resize_calls,
            result.allocator.remap_calls,
            result.allocator.free_calls,
            result.allocator.failed_allocs,
            result.allocator.failed_resizes,
            result.allocator.failed_remaps,
            result.allocator.bytes_allocated,
            result.allocator.bytes_freed,
            result.allocator.live_bytes,
            result.allocator.peak_live_bytes,
        },
    );
    try stdout.flush();
}
