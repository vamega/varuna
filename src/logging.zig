//! Structured diagnostics. A call borrows its fields only for the duration
//! of the call. Only the sink knows how to retain and deliver a complete line.
const std = @import("std");
const builtin = @import("builtin");
const Writer = std.Io.Writer;

pub const Level = enum { debug, info, warn, @"error" };
pub const Format = enum { logfmt, json };
pub const line_size = 4096;

pub const Options = struct {
    level: Level = .info,
    format: Format = .logfmt,
};

pub const Sink = struct {
    context: *anyopaque,
    send: *const fn (*anyopaque, []const u8) void,
};

/// Installed before starting threads, removed after joining them.
var options: Options = .{};
var sink: ?Sink = null;

pub fn configure(opts: Options, output: ?Sink) void {
    options = opts;
    sink = output;
}

pub fn scoped(comptime scope: @EnumLiteral()) type {
    return struct {
        pub fn debug(msg: []const u8, fields: anytype) void {
            emit(.debug, scope, msg, fields);
        }
        pub fn info(msg: []const u8, fields: anytype) void {
            emit(.info, scope, msg, fields);
        }
        pub fn warn(msg: []const u8, fields: anytype) void {
            emit(.warn, scope, msg, fields);
        }
        pub fn err(msg: []const u8, fields: anytype) void {
            emit(.@"error", scope, msg, fields);
        }
    };
}

const simulation = @hasDecl(@import("root"), "varuna_sim");

fn enabled(level: Level) bool {
    if (comptime simulation) return true;
    return @backingInt(level) >= @backingInt(options.level);
}

pub fn nowMs() i64 {
    if (comptime simulation) return @intCast(@import("root").varuna_sim.nowNs() / std.time.ns_per_ms);
    return std.Io.Timestamp.now(std.Io.Threaded.global_single_threaded.io(), .real).toMilliseconds();
}

fn emit(comptime level: Level, comptime scope: @EnumLiteral(), msg: []const u8, fields: anytype) void {
    if (!enabled(level)) return;
    var buf: [line_size]u8 = undefined;
    const line = encode(&buf, options.format, nowMs(), level, @tagName(scope), msg, fields);
    if (comptime simulation or builtin.is_test) {
        // Keep the simulator's per-host history and the Zig test runner's
        // error accounting. Never send simulated events to a real file.
        const logger = std.log.scoped(scope);
        const write = switch (level) {
            .debug => logger.debug,
            .info => logger.info,
            .warn => logger.warn,
            .@"error" => logger.err,
        };
        write("{s}", .{line[0 .. line.len - 1]});
    } else if (sink) |out| {
        out.send(out.context, line);
    } else {
        // Before a backend exists (including a bad config), or a CLI.
        console(line);
    }
}

pub fn console(line: []const u8) void {
    std.Io.File.stderr().writeStreamingAll(std.Io.Threaded.global_single_threaded.io(), line) catch {
        // No other output is available at bootstrap.
        std.process.exit(1);
    };
}

/// Also capture diagnostics from dependencies using Zig's standard logger.
pub fn stdLog(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime fmt: []const u8, args: anytype) void {
    const severity: Level = comptime switch (level) {
        .err => .@"error",
        .warn => .warn,
        .info => .info,
        .debug => .debug,
    };
    if (!enabled(severity)) return;
    var buf: [line_size]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch return emit(severity, scope, "oversized diagnostic", .{ .truncated = true });
    emit(severity, scope, msg, .{});
}

/// Always return one independently parseable record. Roll back the entire
/// overflowing field, leaving room for the truncation marker and terminator.
pub fn encode(buf: *[line_size]u8, format: Format, ms: i64, level: Level, scope: []const u8, msg: []const u8, fields: anytype) []const u8 {
    var w = Writer.fixed(buf[0 .. line_size - 32]);
    var record = Record{ .w = &w, .format = format };
    if (format == .json) w.writeByte('{') catch unreachable;
    record.field("ts_ms", ms) catch unreachable;
    record.field("level", @tagName(level)) catch unreachable;
    record.field("scope", scope) catch return record.finish(true);
    record.field("msg", msg) catch return record.finish(true);
    inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |key| {
        comptime {
            if (key.len == 0 or std.ascii.isDigit(key[0])) @compileError("log fields must be named");
            for (key) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') @compileError("invalid log field: " ++ key);
            for (.{ "ts_ms", "level", "scope", "msg" }) |name| {
                if (std.mem.eql(u8, name, key)) @compileError("reserved log field: " ++ key);
            }
        }
        record.field(key, @field(fields, key)) catch return record.finish(true);
    }
    return record.finish(false);
}

const Record = struct {
    w: *Writer,
    format: Format,

    fn field(self: Record, comptime key: []const u8, value: anytype) Writer.Error!void {
        const w = self.w;
        const start = w.end;
        errdefer w.end = start;
        if (self.format == .json) {
            if (start > 1) try w.writeByte(',');
            try w.writeAll("\"" ++ key ++ "\":");
        } else {
            if (start != 0) try w.writeByte(' ');
            try w.writeAll(key ++ "=");
        }
        try self.writeValue(value);
    }

    fn writeValue(self: Record, value: anytype) Writer.Error!void {
        switch (@typeInfo(@TypeOf(value))) {
            .int, .comptime_int => try self.w.print("{d}", .{value}),
            .bool => try self.w.writeAll(if (value) "true" else "false"),
            .optional => if (value) |v| try self.writeValue(v) else try self.w.writeAll("null"),
            .error_set => try self.string(@errorName(value)),
            .@"enum", .enum_literal => try self.string(@tagName(value)),
            .array => try self.string(&value),
            .pointer => try self.string(value),
            .@"struct", .@"union" => {
                if (comptime !@hasDecl(@TypeOf(value), "format")) return self.string(@tagName(value));
                var buf: [line_size]u8 = undefined;
                const text = std.fmt.bufPrint(&buf, "{f}", .{value}) catch return error.WriteFailed;
                try self.string(text);
            },
            else => @compileError("unsupported log field: " ++ @typeName(@TypeOf(value))),
        }
    }

    fn string(self: Record, text: []const u8) Writer.Error!void {
        const w = self.w;
        if (self.format == .logfmt and text.len != 0) {
            for (text) |c| {
                if (c <= ' ' or c >= 127 or c == '=' or c == '"' or c == '\\') break;
            } else return w.writeAll(text);
        }
        if (std.unicode.utf8ValidateSlice(text)) return std.json.Stringify.encodeJsonString(text, .{}, w);
        // Unix paths and wire strings may contain arbitrary bytes.
        try w.writeByte('"');
        for (text) |c| {
            if (c >= 128) {
                try w.print("\\u00{x:0>2}", .{c});
            } else try std.json.Stringify.encodeJsonStringChars(&.{c}, .{}, w);
        }
        try w.writeByte('"');
    }

    fn finish(self: Record, truncated: bool) []const u8 {
        const w = self.w;
        w.buffer = w.buffer.ptr[0..line_size];
        if (truncated) self.field("truncated", true) catch unreachable;
        if (self.format == .json) w.writeByte('}') catch unreachable;
        w.writeByte('\n') catch unreachable;
        return w.buffered();
    }
};

test "structured logging preserves types, escapes wire text and marks oversized fields" {
    var buf: [line_size]u8 = undefined;
    const fields = .{ .torrent_id = 12, .good = true, .reason = error.NoSpaceLeft, .name = "a =\"b\\c\n\x1b", .bad = "\xff", .big = @as([line_size]u8, @splat(120)) };
    const json = encode(&buf, .json, 123, .warn, "test", "piece failed", fields);
    try std.testing.expectEqual(1, std.mem.countScalar(u8, json, '\n'));
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqual(12, obj.get("torrent_id").?.integer);
    try std.testing.expect(obj.get("good").?.bool and obj.get("truncated").?.bool);
    try std.testing.expect(!obj.contains("big"));
    try std.testing.expectEqualStrings(fields.name, obj.get("name").?.string);
    try std.testing.expectEqualStrings("NoSpaceLeft", obj.get("reason").?.string);
    try std.testing.expectEqualStrings(
        "ts_ms=123 level=warn scope=test msg=\"piece failed\" torrent_id=12 good=true reason=NoSpaceLeft name=\"a =\\\"b\\\\c\\n\\u001b\" bad=\"\\u00ff\" truncated=true\n",
        encode(&buf, .logfmt, 123, .warn, "test", "piece failed", fields),
    );
}
