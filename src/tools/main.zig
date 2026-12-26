const std = @import("std");
const varuna = @import("varuna");

const fs = @import("fs_compat");
const logging = @import("logging");
pub const std_options: std.Options = .{ .logFn = logging.stdLog };

pub fn main(init: std.process.Init.Minimal) u8 {
    run(init) catch |err| {
        logging.scoped(.tools).err("command failed", .{ .reason = err });
        return 1;
    };
    return 0;
}

fn run(init: std.process.Init.Minimal) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .{};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var args_arena = std.heap.ArenaAllocator.init(allocator);
    defer args_arena.deinit();
    const args = try allocArgs(args_arena.allocator(), init);

    var stdout_buffer: [1024]u8 = undefined;
    var stdout_writer = fs.File.stdout().writer(&stdout_buffer);
    const stdout = &stdout_writer.interface;

    try varuna.app.run(allocator, args, stdout);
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
