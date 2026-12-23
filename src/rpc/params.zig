//! The parameters of one request.
//!
//! The content type decides how a body is read, and it is read once. Text
//! inside an uploaded file therefore cannot set a parameter.

const std = @import("std");
const http_text = @import("../net/http_text.zig");
const multipart = @import("multipart.zig");
const server = @import("server.zig");

pub const Params = struct {
    allocator: std.mem.Allocator,
    query: FormParams,
    form: FormParams = .{ .allocator = undefined },
    parts: []const multipart.Part = &.{},
    /// The contents of each uploaded file, whatever its field is called. A body
    /// that is not a form at all counts as one file.
    files: []const []const u8 = &.{},
    body: []const u8,

    /// The slices point into `request`, which must outlive the result.
    pub fn parse(
        allocator: std.mem.Allocator,
        request: server.Request,
    ) error{ OutOfMemory, MalformedMultipart }!Params {
        const query_start = std.mem.indexOfScalar(u8, request.path, '?');
        var params: Params = .{
            .allocator = allocator,
            .query = try .parse(allocator, if (query_start) |i| request.path[i + 1 ..] else ""),
            .form = .{ .allocator = allocator },
            .body = request.body,
        };
        errdefer params.deinit();

        switch (Body.kind(request.content_type, request.body)) {
            .none, .json => {},
            .form => params.form = try .parse(allocator, request.body),
            .file => params.files = try allocator.dupe([]const u8, &.{request.body}),
            .multipart => {
                params.parts = multipart.parse(allocator, request.content_type.?, request.body) catch |err|
                    return if (err == error.OutOfMemory) error.OutOfMemory else error.MalformedMultipart;
                var files: std.ArrayList([]const u8) = .empty;
                errdefer files.deinit(allocator);
                for (params.parts) |part| {
                    if (isFile(part)) try files.append(allocator, part.data);
                }
                params.files = try files.toOwnedSlice(allocator);
            },
        }
        return params;
    }

    pub fn deinit(self: *Params) void {
        self.query.deinit();
        self.form.deinit();
        multipart.freeParts(self.allocator, self.parts);
        self.allocator.free(self.files);
    }

    /// Looks in the query string first, then in the body.
    pub fn get(self: *const Params, name: []const u8) ?[]const u8 {
        if (self.query.get(name) orelse self.form.get(name)) |value| return value;
        for (self.parts) |part| {
            if (!isFile(part) and std.mem.eql(u8, part.name, name)) return part.data;
        }
        return null;
    }

    /// For parameters where an empty value means that none was given.
    pub fn getNonEmpty(self: *const Params, name: []const u8) ?[]const u8 {
        const value = self.get(name) orelse return null;
        return if (value.len > 0) value else null;
    }

    fn isFile(part: multipart.Part) bool {
        return part.filename != null or std.mem.eql(u8, part.name, "torrents");
    }
};

const Body = enum {
    none,
    form,
    multipart,
    json,
    file,

    fn kind(content_type: ?[]const u8, body: []const u8) Body {
        if (body.len == 0) return .none;
        if (multipart.isMultipart(content_type)) return .multipart;
        // Tools such as `curl --data-binary` call every body a form, so look at
        // the bytes too. No parameter name starts with `d` and a digit, as a
        // .torrent file does.
        if (body.len >= 2 and body[0] == 'd' and std.ascii.isDigit(body[1])) return .file;
        if (looksLikeJson(body)) return .json;
        const name = content_type orelse return .form;
        const is_form = std.ascii.startsWithIgnoreCase(name, "application/x-www-form-urlencoded") or
            std.ascii.startsWithIgnoreCase(name, "text/plain");
        return if (is_form) .form else .file;
    }
};

pub fn looksLikeJson(body: []const u8) bool {
    return body.len > 0 and (body[0] == '{' or body[0] == '[');
}

const FormParams = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(Entry) = .empty,

    /// Both are decoded, and owned by the list.
    const Entry = struct { name: []const u8, value: []const u8 };

    fn parse(allocator: std.mem.Allocator, source: []const u8) error{OutOfMemory}!FormParams {
        var params = FormParams{ .allocator = allocator };
        errdefer params.deinit();

        var pairs = std.mem.splitScalar(u8, source, '&');
        while (pairs.next()) |pair| {
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
            try params.entries.ensureUnusedCapacity(allocator, 1);
            const name = try decode(allocator, pair[0..eq]);
            errdefer allocator.free(name);
            const value = try decode(allocator, pair[eq + 1 ..]);
            params.entries.appendAssumeCapacity(.{ .name = name, .value = value });
        }
        return params;
    }

    fn deinit(self: *FormParams) void {
        for (self.entries.items) |entry| {
            self.allocator.free(entry.name);
            self.allocator.free(entry.value);
        }
        self.entries.deinit(self.allocator);
    }

    fn get(self: *const FormParams, name: []const u8) ?[]const u8 {
        for (self.entries.items) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.value;
        }
        return null;
    }

    /// As in qBittorrent, one malformed escape means that none of the escapes
    /// in this name or value is decoded: a category "100%%20" stays as typed.
    fn decode(allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
        if (escapesAreValid(text)) return http_text.percentDecode(allocator, text, .space);
        const out = try allocator.dupe(u8, text);
        std.mem.replaceScalar(u8, out, '+', ' ');
        return out;
    }

    fn escapesAreValid(text: []const u8) bool {
        var rest = text;
        while (std.mem.indexOfScalar(u8, rest, '%')) |i| {
            rest = rest[i + 1 ..];
            if (rest.len < 2 or !std.ascii.isHex(rest[0]) or !std.ascii.isHex(rest[1])) return false;
            rest = rest[2..];
        }
        return true;
    }
};

// ── Tests ─────────────────────────────────────────────────

fn expectParam(body: []const u8, key: []const u8, expected: ?[]const u8) !void {
    var params = try Params.parse(std.testing.allocator, .{ .method = "POST", .path = "/", .body = body });
    defer params.deinit();
    if (expected) |value| {
        try std.testing.expectEqualStrings(value, params.get(key).?);
    } else {
        try std.testing.expect(params.get(key) == null);
    }
}

const boundary_type = "multipart/form-data; boundary=x";

inline fn testPart(comptime header: []const u8, comptime data: []const u8) []const u8 {
    return "--x\r\nContent-Disposition: form-data; " ++ header ++ "\r\n\r\n" ++ data ++ "\r\n";
}

test "text inside an uploaded file sets no parameter" {
    const file = "d7:comment17:&savepath=/evil&x4:infod4:name1:aee";
    for ([_]server.Request{
        .{ .method = "POST", .path = "/", .body = file },
        .{ .method = "POST", .path = "/", .body = file, .content_type = "application/x-www-form-urlencoded" },
        .{ .method = "POST", .path = "/", .body = file, .content_type = "application/x-bittorrent" },
        .{ .method = "POST", .path = "/", .content_type = boundary_type, .body = testPart("name=\"savepath\"; filename=\"a\"", file) ++ "--x--" },
    }) |request| {
        var params = try Params.parse(std.testing.allocator, request);
        defer params.deinit();
        try std.testing.expect(params.get("savepath") == null);
        try std.testing.expectEqual(1, params.files.len);
        try std.testing.expectEqualStrings(file, params.files[0]);
    }
}

test "multipart fields and files are told apart" {
    var params = try Params.parse(std.testing.allocator, .{
        .method = "POST",
        .path = "/add?tags=a%20b",
        .content_type = boundary_type,
        .body = testPart("name=\"savepath\"", "/data") ++
            testPart("name=\"one\"; filename=\"1\"", "first") ++
            testPart("name=\"category\"", "") ++
            testPart("name=\"two\"; filename=\"2\"", "second") ++ "--x--",
    });
    defer params.deinit();
    try std.testing.expectEqualStrings("a b", params.get("tags").?);
    try std.testing.expectEqualStrings("/data", params.get("savepath").?);
    try std.testing.expect(params.getNonEmpty("category") == null);
    try std.testing.expectEqual(2, params.files.len);
    try std.testing.expectEqualStrings("second", params.files[1]);
}

test "a multipart body without parts is malformed" {
    try std.testing.expectError(error.MalformedMultipart, Params.parse(std.testing.allocator, .{
        .method = "POST",
        .path = "/",
        .content_type = boundary_type,
        .body = "nothing",
    }));
}

test "fuzz request parameters" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buffer: [512]u8 = undefined;
            const body = buffer[0..smith.slice(&buffer)];
            const types = [_]?[]const u8{ null, boundary_type, "application/x-bittorrent" };
            for (types) |content_type| {
                var params = Params.parse(std.testing.allocator, .{
                    .method = "POST",
                    .path = body,
                    .body = body,
                    .content_type = content_type,
                }) catch continue;
                defer params.deinit();
                _ = params.get("savepath");
            }
        }
    }.run, .{
        .corpus = @import("../fuzz_corpus.zig").slices(&.{
            "",
            "/add?savepath=%2Fdata&tags=a+b&=&&x",
            "/add?savepath=100%&tags=%4",
            // Uploads, cut off at different places
            testPart("name=\"savepath\"", "/data") ++ testPart("name=\"f\"; filename=\"1\"", "d4:infoe") ++ "--x--",
            testPart("name=\"savepath\"", "/data") ++ "--x",
            testPart("name=\"savepath\"", "/data") ++ "--x\r",
            "--x\r\nContent-Disposition: form-data; name=\"savepath",
            "--x\r\nContent-Disposition: form-data; name=",
            "{\"savepath\":\"/data\"}",
        }),
    });
}

test "form lookup" {
    try expectParam("hashes=abc123&deleteFiles=false", "hashes", "abc123");
    try expectParam("hashes=abc123&deleteFiles=false", "deleteFiles", "false");
    try expectParam("hashes=abc", "missing", null);
}

test "form returns empty string for key with no value" {
    try expectParam("hashes=&deleteFiles=true", "hashes", "");
}

test "form returns first match for duplicate keys" {
    try expectParam("key=first&key=second", "key", "first");
}

test "form handles single param without ampersand" {
    try expectParam("key=val", "key", "val");
}

test "form percent-decodes values" {
    try expectParam("hash=abc%20123%2Fxyz+ok", "hash", "abc 123/xyz ok");
}

test "form decodes names" {
    try expectParam("save%70ath=/a&x+y=1", "savepath", "/a");
    try expectParam("save%70ath=/a&x+y=1", "x y", "1");
    // The parts are split first, so an escape cannot make a new parameter.
    try expectParam("a%3Db=1&c%26d=2", "a", null);
    try expectParam("a%3Db=1&c%26d=2", "a=b", "1");
    try expectParam("a%3Db=1&c%26d=2", "c&d", "2");
}

test "form keeps a value with a malformed escape as qBittorrent does" {
    // Each result was read back from qBittorrent 5.1.4.
    for ([_][2][]const u8{
        .{ "a%zz", "a%zz" },
        .{ "b%4", "b%4" },
        .{ "c%", "c%" },
        .{ "a%zz%41", "a%zz%41" },
        .{ "b%41%", "b%41%" },
        .{ "d%%41", "d%%41" },
        .{ "a+%zz", "a %zz" },
        .{ "k%2541", "k%41" },
        .{ "f+g%2B", "f g+" },
    }) |case| {
        var buf: [32]u8 = undefined;
        const body = try std.fmt.bufPrint(&buf, "x=%zz&v={s}&y=%41", .{case[0]});
        try expectParam(body, "v", case[1]);
        try expectParam(body, "y", "A");
    }
}

test "form returns null for empty body" {
    try expectParam("", "key", null);
}

test "form does not match partial key names" {
    // "hash" should not match "hashes=abc"
    try expectParam("hashes=abc", "hash", null);
}

test "form handles value with equals sign" {
    // "url=http://host?a=b" -- value contains '='
    try expectParam("url=http://host?a=b", "url", "http://host?a=b");
}

test "form handles url-encoded special chars in value" {
    try expectParam("name=hello%20world", "name", "hello world");
}

test "RPC parser repeated lookups ignore decoded delimiter bytes" {
    var params = try FormParams.parse(std.testing.allocator, "a=one%26b%3Devil&b=real");
    defer params.deinit();
    try std.testing.expectEqualStrings("one&b=evil", params.get("a").?);
    try std.testing.expectEqualStrings("real", params.get("b").?);
}
