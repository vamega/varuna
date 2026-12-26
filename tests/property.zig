//! A small property-test runner. It feeds random command lists to a property and,
//! when one fails, drops commands as long as the rest still fails.
//!
//! The seed is Zig's own test seed, so `zig build test --seed=0x...` repeats a run.

const std = @import("std");
const printReport = @import("logging").report;

const max_commands = 60;

/// `Command` is a struct of enums and integers.
pub fn check(
    comptime Command: type,
    cases: usize,
    property: *const fn ([]const Command) anyerror!void,
) !void {
    for (0..cases) |case| {
        var prng = std.Random.DefaultPrng.init(std.testing.random_seed + case);
        const random = prng.random();
        var buffer: [max_commands]Command = undefined;
        const commands = buffer[0..random.uintAtMost(usize, max_commands)];
        for (commands) |*command| {
            inline for (comptime std.meta.fieldNames(Command)) |name| {
                const T = @TypeOf(@field(command, name));
                @field(command, name) = if (@typeInfo(T) == .@"enum") random.enumValue(T) else random.int(T);
            }
        }
        property(commands) catch |err| {
            const shortest = shrink(Command, commands, property);
            printReport("case {d} fails with {t}. Repeat with: --seed=0x{x}\n", .{
                case, err, std.testing.random_seed,
            });
            for (shortest) |command| printReport("    {any}\n", .{command});
            return err;
        };
    }
}

fn shrink(comptime Command: type, commands: []Command, property: *const fn ([]const Command) anyerror!void) []Command {
    var len = commands.len;
    var i: usize = 0;
    while (i < len) {
        var shorter: [max_commands]Command = undefined;
        @memcpy(shorter[0..i], commands[0..i]);
        @memcpy(shorter[i .. len - 1], commands[i + 1 .. len]);
        if (property(shorter[0 .. len - 1])) |_| {
            i += 1;
        } else |_| {
            len -= 1;
            @memcpy(commands[0..len], shorter[0..len]);
            i = 0;
        }
    }
    return commands[0..len];
}

test "a failing command list shrinks to the commands that matter" {
    const Command = struct { value: u8 };
    var commands = [_]Command{ .{ .value = 3 }, .{ .value = 200 }, .{ .value = 7 }, .{ .value = 100 }, .{ .value = 9 } };
    const shortest = shrink(Command, &commands, struct {
        fn property(list: []const Command) !void {
            var sum: u32 = 0;
            for (list) |command| sum += command.value;
            if (sum >= 300) return error.TooMuch;
        }
    }.property);
    try std.testing.expectEqualSlices(Command, &.{ .{ .value = 200 }, .{ .value = 100 } }, shortest);
}
