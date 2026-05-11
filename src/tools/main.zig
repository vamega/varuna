const std = @import("std");
const varuna = @import("varuna");
const process_compat = @import("process_compat");

pub fn main(init: std.process.Init.Minimal) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .{};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var args_arena = std.heap.ArenaAllocator.init(allocator);
    defer args_arena.deinit();
    const args = try process_compat.argsAlloc(args_arena.allocator(), init);

    var stdout_buffer: [1024]u8 = undefined;
    var stdout_writer = @import("fs_compat").File.stdout().writer(&stdout_buffer);
    const stdout = &stdout_writer.interface;

    try varuna.app.run(allocator, args, stdout);
    try stdout.flush();
}
