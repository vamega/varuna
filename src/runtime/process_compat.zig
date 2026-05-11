//! Small compatibility helpers for Zig 0.16 process startup APIs.
//!
//! Zig 0.16 passes argv/environ through `std.process.Init.Minimal` instead of
//! exposing the old global `argsAlloc`/`getEnvMap` helpers. Keep the rest of
//! Varuna's command-line tooling on the existing slice-shaped arguments.

const std = @import("std");
const builtin = @import("builtin");

pub const Args = []const []const u8;
pub const EnvMap = std.process.Environ.Map;

pub const GetEnvVarOwnedError = error{
    OutOfMemory,
    EnvironmentVariableNotFound,
};

pub fn argsAlloc(arena: std.mem.Allocator, init: std.process.Init.Minimal) !Args {
    const raw_args = try init.args.toSlice(arena);
    const args = try arena.alloc([]const u8, raw_args.len);
    for (raw_args, 0..) |arg, i| {
        args[i] = arg;
    }
    return args;
}

pub fn getEnvMap(allocator: std.mem.Allocator, init: std.process.Init.Minimal) !EnvMap {
    return try init.environ.createMap(allocator);
}

pub fn getEnvVarOwned(allocator: std.mem.Allocator, name: []const u8) GetEnvVarOwnedError![]u8 {
    const environ: std.process.Environ = switch (builtin.os.tag) {
        .windows, .wasi => .{ .block = .global },
        else => .{ .block = .{ .slice = std.mem.span(std.c.environ) } },
    };
    return environ.getAlloc(allocator, name) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.EnvironmentVariableMissing => error.EnvironmentVariableNotFound,
        else => error.EnvironmentVariableNotFound,
    };
}
