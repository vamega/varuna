//! Structured diagnostics. A call borrows its fields only for the duration
//! of the call. Only the sink knows how to retain and deliver the encoded records.
const std = @import("std");
const builtin = @import("builtin");
const Writer = std.Io.Writer;

pub const Level = enum { debug, info, warn, @"error" };
pub const Format = enum { logfmt, json };
pub const Journal = enum { off, native, json, logfmt };
pub const line_size = 4096;

pub const Options = struct {
    level: Level = .info,
    format: Format = .logfmt,
    journal: Journal = .off,
};

/// Both slices are borrowed until send returns. A disabled output gets
/// an empty slice. Newlines inside a journal field are length-framed.
pub const Encoded = struct {
    line: []const u8 = "",
    datagram: []const u8 = "",
};

pub const Sink = struct {
    context: *anyopaque,
    send: *const fn (*anyopaque, Level, Encoded) void,
    lines: bool = true,
    journal: Journal = .off,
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
    if (comptime simulation) return level != .debug or @import("root").varuna_sim.verbose();
    return @backingInt(level) >= @backingInt(options.level);
}

pub fn nowMs() i64 {
    if (comptime simulation) return @intCast(@import("root").varuna_sim.nowNs() / std.time.ns_per_ms);
    return std.Io.Timestamp.now(std.Io.Threaded.global_single_threaded.io(), .real).toMilliseconds();
}

fn emit(comptime level: Level, comptime scope: @EnumLiteral(), msg: []const u8, fields: anytype) void {
    if (!enabled(level)) return;
    var buf: [line_size]u8 = undefined;
    const ms = nowMs();
    const line = if (sink == null or sink.?.lines) encode(&buf, options.format, ms, level, @tagName(scope), msg, fields) else "";
    if (sink) |out| {
        if (out.journal == .off) return out.send(out.context, level, .{ .line = line });
        var packet: [line_size]u8 = undefined;
        const datagram = encodeJournal(&packet, out.journal, ms, level, @tagName(scope), msg, fields);
        return out.send(out.context, level, .{ .line = line, .datagram = datagram });
    }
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
    return encodeFields(buf, format, ms, level, scope, msg, fields);
}

/// https://systemd.io/JOURNAL_NATIVE_PROTOCOL/
/// One entry per datagram. MESSAGE in string mode shares the line encoder,
/// including field rollback, with room reserved for the journal envelope.
pub fn encodeJournal(buf: *[line_size]u8, mode: Journal, ms: i64, level: Level, scope: []const u8, msg: []const u8, fields: anytype) []const u8 {
    var w = Writer.fixed(buf);
    const priority: u8 = switch (level) {
        .debug => '7',
        .info => '6',
        .warn => '4',
        .@"error" => '3',
    };
    w.writeAll("SYSLOG_IDENTIFIER=varuna\nPRIORITY=") catch unreachable;
    w.writeByte(priority) catch unreachable;
    w.writeByte('\n') catch unreachable;
    const format: ?Format = switch (mode) {
        .off => unreachable,
        .native => null,
        .json => .json,
        .logfmt => .logfmt,
    };
    if (format != null) w.writeAll("MESSAGE=") catch unreachable;
    const body = encodeFields(buf[w.end..], format, ms, level, scope, msg, fields);
    return buf[0 .. w.end + body.len];
}

fn encodeFields(buf: []u8, format: ?Format, ms: i64, level: Level, scope: []const u8, msg: []const u8, fields: anytype) []const u8 {
    var w = Writer.fixed(buf);
    var record = Record{ .w = &w, .format = format };
    if (format == .json) w.writeByte('{') catch unreachable;
    record.field("ts_ms", ms) catch unreachable;
    record.field("level", @tagName(level)) catch unreachable;
    record.field("scope", scope) catch return record.finish(true);
    record.field("msg", msg) catch {
        record.field("msg", "oversized diagnostic") catch {};
        return record.finish(true);
    };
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
    format: ?Format,

    fn field(self: Record, comptime key: []const u8, value: anytype) Writer.Error!void {
        const w = self.w;
        const start = w.end;
        errdefer w.end = start;
        if (self.format == null) {
            const name = comptime journalName(key);
            try w.writeAll(name);
            try w.writeByte('=');
        } else if (self.format == .json) {
            if (start > 1) try w.writeByte(',');
            try w.writeAll("\"" ++ key ++ "\":");
        } else {
            if (start != 0) try w.writeByte(' ');
            try w.writeAll(key ++ "=");
        }
        try self.writeValue(value);
        if (self.format == null) try w.writeByte('\n');
        // Leave space for a truncation marker and the record terminator.
        if (w.end > w.buffer.len - 32) return error.WriteFailed;
    }

    fn journalName(comptime key: []const u8) []const u8 {
        if (std.mem.eql(u8, key, "msg")) return "MESSAGE";
        var name = ("VARUNA_" ++ key).*;
        if (name.len > 64) @compileError("journal field exceeds 64 bytes: " ++ key);
        for (&name) |*c| c.* = std.ascii.toUpper(c.*);
        const result = name;
        return &result;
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
        if (self.format == null) {
            // Replace '=' with a newline and the byte count. Untrusted
            // multiline values must never inject another PRIORITY or field.
            if (std.mem.indexOfAny(u8, text, "\n\x00") != null) {
                w.buffer[w.end - 1] = '\n';
                try w.writeInt(u64, text.len, .little);
            }
            return w.writeAll(text);
        }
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
        if (self.format == null) {
            if (truncated) w.writeAll("VARUNA_TRUNCATED=true\n") catch unreachable;
            return w.buffered();
        }
        if (truncated) w.writeAll(if (self.format == .json) ",\"truncated\":true" else " truncated=true") catch unreachable;
        if (self.format == .json) w.writeByte('}') catch unreachable;
        w.writeByte('\n') catch unreachable;
        return w.buffered();
    }
};

/// Multi-line test reports, command help and machine protocols (for
/// example the simulator's RUN lines) retain their specified text format.
/// If invoked inside a running daemon, never bypass its structured sink.
pub fn report(comptime fmt: []const u8, args: anytype) void {
    if (sink != null) return stdLog(.info, .report, fmt, args);
    var buf: [1024]u8 = undefined;
    const locked = std.debug.lockStderr(&buf);
    defer std.debug.unlockStderr();
    const w = &locked.file_writer.interface;
    w.print(fmt, args) catch std.process.exit(1);
    w.flush() catch std.process.exit(1);
}
