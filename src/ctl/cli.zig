//! Turns a command line into one API request. Pure, so every command can be
//! tested without a daemon.

const std = @import("std");
const printReport = @import("logging").report;
const varuna = @import("varuna");
const net = @import("net_compat");
const api_client = @import("api_client.zig");
const target = @import("target.zig");

const Allocator = std.mem.Allocator;
const Request = api_client.Request;
const Field = api_client.Field;
const http_text = varuna.net.http_text;

pub const Format = enum { json, human };

pub const GlobalOptions = struct {
    username: []const u8,
    password: []const u8,
    format: Format = .json,
    /// Raw `--url` target; `resolveTarget` parses and validates it.
    url: ?[]const u8 = null,
    /// Optional CA bundle for HTTPS, in addition to the default roots.
    ca_file: ?[]const u8 = null,
};

pub const UsageError = error{
    MissingArgument,
    TooManyArguments,
    UnknownOption,
    MissingValue,
    InvalidValue,
    UnknownCommand,
};

pub const ReadFile = *const fn (arena: Allocator, path: []const u8) anyerror![]const u8;

const Option = struct {
    flag: []const u8,
    /// The API parameter. Empty if the command reads the option itself.
    param: []const u8 = "",
    /// Set for a flag that takes no value: what to send when it is given.
    on: ?[]const u8 = null,
    default: ?[]const u8 = null,
};

pub const Command = struct {
    name: []const u8,
    args: []const u8 = "",
    help: []const u8,
    method: Request.Method = .POST,
    /// `{}` stands for the first argument.
    path: []const u8,
    /// API parameter for each argument, in order.
    params: []const []const u8 = &.{},
    /// More arguments are joined to the last one with this separator.
    repeat: ?u8 = null,
    options: []const Option = &.{},
    /// For commands that need more than parameters.
    build: ?*const fn (Input) anyerror!Request = null,
    min_args: ?usize = null,
    /// Printed after a success.
    done: ?[]const u8 = null,
};

const hashes = &[_][]const u8{"hashes"};
const hash_option = &[_][]const u8{"hash"};
const rid = Option{ .flag = "--rid", .param = "rid", .default = "0" };

pub const commands = [_]Command{
    .{ .name = "metrics", .help = "print aggregate runtime metrics in Prometheus text format", .method = .GET, .path = "/metrics" },
    .{ .name = "list", .help = "list all torrents", .method = .GET, .path = "/api/v2/torrents/info" },
    .{ .name = "add", .args = "<torrent-file|magnet> [--save-path <dir>] [--skip-checking]", .help = "add a torrent (also: --magnet <uri>); --skip-checking seeds complete files at once", .path = "/api/v2/torrents/add", .params = &.{""}, .min_args = 0, .options = &.{ .{ .flag = "--save-path" }, .{ .flag = "--magnet" }, .{ .flag = "--skip-checking", .on = "true" } }, .build = buildAdd },
    .{ .name = "status", .args = "<hash>", .help = "torrent details", .method = .GET, .path = "/api/v2/torrents/info", .params = hashes },
    .{ .name = "pause", .args = "<hash>", .help = "pause torrent", .path = "/api/v2/torrents/pause", .params = hashes },
    .{ .name = "resume", .args = "<hash>", .help = "resume torrent", .path = "/api/v2/torrents/resume", .params = hashes },
    .{ .name = "delete", .args = "<hash> [--delete-files]", .help = "delete torrent (optionally remove data)", .path = "/api/v2/torrents/delete", .params = hashes, .options = &.{.{ .flag = "--delete-files", .param = "deleteFiles", .on = "true", .default = "false" }} },
    .{ .name = "set-dl-limit", .args = "<hash|global> <N>", .help = "set download limit (bytes/sec, 0=off)", .path = "/api/v2/torrents/setDownloadLimit", .params = &.{ "hashes", "limit" }, .build = buildSetLimit("dl_limit") },
    .{ .name = "set-ul-limit", .args = "<hash|global> <N>", .help = "set upload limit (bytes/sec, 0=off)", .path = "/api/v2/torrents/setUploadLimit", .params = &.{ "hashes", "limit" }, .build = buildSetLimit("up_limit") },
    .{ .name = "get-dl-limit", .args = "<hash|global>", .help = "get download limit", .path = "/api/v2/torrents/downloadLimit", .params = hashes, .build = buildGetLimit },
    .{ .name = "get-ul-limit", .args = "<hash|global>", .help = "get upload limit", .path = "/api/v2/torrents/uploadLimit", .params = hashes, .build = buildGetLimit },
    .{ .name = "move", .args = "<hash> <path>", .help = "move torrent data; prints a job id", .path = "/api/v2/varuna/torrents/move", .params = &.{ "hashes", "location" } },
    .{ .name = "move-status", .args = "<job-id>", .help = "progress of a move", .method = .GET, .path = "/api/v2/varuna/torrents/move/{}", .params = &.{""} },
    .{ .name = "move-cancel", .args = "<job-id>", .help = "cancel a move", .path = "/api/v2/varuna/torrents/move/{}/cancel", .params = &.{""} },
    .{ .name = "move-commit", .args = "<job-id>", .help = "use the new path of a finished move", .path = "/api/v2/varuna/torrents/move/{}/commit", .params = &.{""} },
    .{ .name = "peers", .args = "<hash> [--rid N]", .help = "torrent peer delta snapshot", .method = .GET, .path = "/api/v2/sync/torrentPeers", .params = hash_option, .options = &.{rid} },
    .{ .name = "conn-diagnostics", .args = "<hash>", .help = "connection diagnostics", .method = .GET, .path = "/api/v2/torrents/connDiagnostics", .params = hash_option },
    .{ .name = "diagnostics", .args = "<hash>", .help = "alias for conn-diagnostics", .method = .GET, .path = "/api/v2/torrents/connDiagnostics", .params = hash_option },
    .{ .name = "conn-diag", .args = "<hash>", .help = "alias for conn-diagnostics", .method = .GET, .path = "/api/v2/torrents/connDiagnostics", .params = hash_option },
    .{ .name = "trackers", .args = "<hash>", .help = "torrent trackers", .method = .GET, .path = "/api/v2/torrents/trackers", .params = hash_option },
    .{ .name = "properties", .args = "<hash>", .help = "torrent properties", .method = .GET, .path = "/api/v2/torrents/properties", .params = hash_option },
    .{ .name = "maindata", .args = "[--rid N]", .help = "sync maindata snapshot", .method = .GET, .path = "/api/v2/sync/maindata", .options = &.{rid} },
    .{ .name = "add-tracker", .args = "<hash> <url> ...", .help = "add tracker URL(s)", .path = "/api/v2/torrents/addTrackers", .params = &.{ "hash", "urls" }, .repeat = '\n' },
    .{ .name = "remove-tracker", .args = "<hash> <url> ...", .help = "remove tracker URL(s)", .path = "/api/v2/torrents/removeTrackers", .params = &.{ "hash", "urls" }, .repeat = '|' },
    .{ .name = "edit-tracker", .args = "<hash> <old> <new>", .help = "replace a tracker URL", .path = "/api/v2/torrents/editTracker", .params = &.{ "hash", "origUrl", "newUrl" } },
    .{ .name = "ban", .args = "<ip>", .help = "ban a peer IP", .path = "/api/v2/transfer/banPeers", .params = &.{"peers"}, .build = buildIp },
    .{ .name = "unban", .args = "<ip>", .help = "unban a peer IP", .path = "/api/v2/transfer/unbanPeers", .params = &.{"ips"}, .build = buildIp },
    // The reply is always JSON, which is what --json asks for.
    .{ .name = "banlist", .args = "[--json]", .help = "list banned peers", .method = .GET, .path = "/api/v2/transfer/bannedPeers", .options = &.{.{ .flag = "--json", .on = "" }} },
    .{ .name = "import-banlist", .args = "<file> [--format auto|dat|p2p|cidr]", .help = "import ipfilter file", .path = "/api/v2/transfer/importBanList", .params = &.{""}, .options = &.{.{ .flag = "--format", .default = "auto" }}, .build = buildImportBanlist },
    .{ .name = "queue-top", .args = "<hash>", .help = "move torrent to top of queue", .path = "/api/v2/torrents/topPrio", .params = hashes },
    .{ .name = "queue-bottom", .args = "<hash>", .help = "move torrent to bottom of queue", .path = "/api/v2/torrents/bottomPrio", .params = hashes },
    .{ .name = "queue-up", .args = "<hash>", .help = "increase torrent queue priority", .path = "/api/v2/torrents/increasePrio", .params = hashes },
    .{ .name = "queue-down", .args = "<hash>", .help = "decrease torrent queue priority", .path = "/api/v2/torrents/decreasePrio", .params = hashes },
    .{ .name = "set-pref", .args = "<key> <value>", .help = "set a daemon preference (dht, pex, ...)", .path = "/api/v2/app/setPreferences", .params = &.{ "", "" }, .build = buildSetPref },
    .{ .name = "get-pref", .help = "show all daemon preferences", .method = .GET, .path = "/api/v2/app/preferences" },
    .{ .name = "shutdown", .args = "[--timeout <secs>]", .help = "graceful daemon shutdown", .path = "/api/v2/app/shutdown", .options = &.{.{ .flag = "--timeout", .param = "timeout" }}, .done = "Shutdown initiated" },
    .{ .name = "version", .help = "daemon API version", .method = .GET, .path = "/api/v2/app/webapiVersion" },
    .{ .name = "stats", .help = "global transfer stats", .method = .GET, .path = "/api/v2/transfer/info" },
    .{ .name = "api", .args = "get|post <path> [body] [--content-type <type>]", .help = "send any request; a body is a form unless a type is given", .path = "", .params = &.{ "", "", "" }, .min_args = 2, .options = &.{.{ .flag = "--content-type" }}, .build = buildApi },
};

pub fn find(name: []const u8) UsageError!*const Command {
    for (&commands) |*command| {
        if (std.mem.eql(u8, command.name, name)) return command;
    }
    return error.UnknownCommand;
}

/// Returns how many arguments the options took, including the program name.
pub fn parseGlobalOptions(args: []const []const u8, options: *GlobalOptions) UsageError!usize {
    var i: usize = 1;
    while (i < args.len and std.mem.startsWith(u8, args[i], "--")) : (i += 2) {
        if (i + 1 >= args.len) return error.MissingValue;
        const value = args[i + 1];
        if (std.mem.eql(u8, args[i], "--username")) {
            options.username = value;
        } else if (std.mem.eql(u8, args[i], "--password")) {
            options.password = value;
        } else if (std.mem.eql(u8, args[i], "--format")) {
            options.format = std.meta.stringToEnum(Format, value) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, args[i], "--url")) {
            options.url = value;
        } else if (std.mem.eql(u8, args[i], "--ca-file")) {
            if (value.len == 0) return error.InvalidValue;
            options.ca_file = value;
        } else return error.UnknownOption;
    }
    return i;
}

/// The `--url` target, or the daemon config file's HTTP address.
pub fn resolveTarget(options: GlobalOptions, default_host: []const u8, default_port: u16) target.Error!target.Target {
    if (options.url) |raw| return target.parse(raw);
    return .{ .host = default_host, .port = default_port };
}

/// `args` follows the command name. An argument that the command does not use
/// is an error.
pub fn buildRequest(arena: Allocator, command: *const Command, args: []const []const u8, readFile: ReadFile) !Request {
    var positional = std.ArrayList([]const u8).empty;
    const options = try arena.alloc(?[]const u8, command.options.len);
    for (options, command.options) |*value, option| value.* = option.default;

    var i: usize = 0;
    args: while (i < args.len) : (i += 1) {
        if (!std.mem.startsWith(u8, args[i], "--")) {
            try positional.append(arena, args[i]);
            continue;
        }
        for (command.options, options) |option, *value| {
            if (!std.mem.eql(u8, args[i], option.flag)) continue;
            value.* = option.on orelse blk: {
                i += 1;
                if (i == args.len) return error.MissingValue;
                break :blk args[i];
            };
            continue :args;
        }
        return error.UnknownOption;
    }

    if (positional.items.len < command.min_args orelse command.params.len) return error.MissingArgument;
    if (positional.items.len > command.params.len) {
        const separator = command.repeat orelse return error.TooManyArguments;
        const last = command.params.len - 1;
        const joined = try std.mem.join(arena, &.{separator}, positional.items[last..]);
        positional.shrinkRetainingCapacity(last);
        try positional.append(arena, joined);
    }

    const input = Input{
        .arena = arena,
        .command = command,
        .args = positional.items,
        .options = options,
        .readFile = readFile,
    };
    return if (command.build) |build| build(input) else input.parameters();
}

const Input = struct {
    arena: Allocator,
    command: *const Command,
    args: []const []const u8,
    /// Parallel to `command.options`.
    options: []const ?[]const u8,
    readFile: ReadFile,

    /// Sends all arguments and options that have a parameter name.
    fn parameters(self: Input) !Request {
        var fields = std.ArrayList(Field).empty;
        for (self.command.params, self.args) |name, value| {
            if (name.len > 0) try fields.append(self.arena, .{ name, value });
        }
        for (self.command.options, self.options) |option, value| {
            if (option.param.len > 0) if (value) |v| try fields.append(self.arena, .{ option.param, v });
        }

        var path = std.Io.Writer.Allocating.init(self.arena);
        if (std.mem.indexOf(u8, self.command.path, "{}")) |at| {
            try path.writer.writeAll(self.command.path[0..at]);
            try http_text.percentEncode(&path.writer, self.args[0]);
            try path.writer.writeAll(self.command.path[at + 2 ..]);
        } else try path.writer.writeAll(self.command.path);

        return request(self.arena, self.command.method, path.written(), fields.items);
    }
};

/// The fields go into the query of a GET and the body of a POST.
fn request(arena: Allocator, method: Request.Method, path: []const u8, fields: []const Field) !Request {
    if (fields.len == 0) return .{ .method = method, .path = path };
    const form = try api_client.formBody(arena, fields);
    return switch (method) {
        .GET => .{ .path = try std.mem.concat(arena, u8, &.{ path, "?", form }) },
        .POST => .{ .method = .POST, .path = path, .body = form, .content_type = api_client.form_type },
    };
}

fn buildAdd(in: Input) !Request {
    const save_path = in.options[0];
    var magnet = in.options[1];
    if (in.args.len == 1) {
        if (magnet != null) return error.TooManyArguments;
        if (std.ascii.startsWithIgnoreCase(in.args[0], "magnet:")) magnet = in.args[0];
    }

    var fields = std.ArrayList(Field).empty;
    if (magnet) |uri| try fields.append(in.arena, .{ "urls", uri });
    if (save_path) |dir| try fields.append(in.arena, .{ "savepath", dir });
    if (in.options[2]) |value| try fields.append(in.arena, .{ "skip_checking", value });
    if (magnet != null) return request(in.arena, .POST, in.command.path, fields.items);

    if (in.args.len == 0) return error.MissingArgument;
    const query = try request(in.arena, .GET, in.command.path, fields.items);
    return .{
        .method = .POST,
        .path = query.path,
        .body = try in.readFile(in.arena, in.args[0]),
        .content_type = "application/x-bittorrent",
    };
}

fn buildSetLimit(comptime preference: []const u8) *const fn (Input) anyerror!Request {
    return struct {
        fn build(in: Input) !Request {
            if (!std.mem.eql(u8, in.args[0], "global")) return in.parameters();
            return request(in.arena, .POST, "/api/v2/app/setPreferences", &.{.{ preference, in.args[1] }});
        }
    }.build;
}

fn buildGetLimit(in: Input) !Request {
    if (!std.mem.eql(u8, in.args[0], "global")) return in.parameters();
    return .{ .path = "/api/v2/app/preferences" };
}

/// The API skips an address that it cannot read and still answers 200.
fn buildIp(in: Input) !Request {
    _ = net.Address.parseIp(in.args[0], 0) catch return error.InvalidValue;
    return in.parameters();
}

fn buildImportBanlist(in: Input) !Request {
    // The API reads an unknown format as "auto".
    const format = in.options[0].?;
    if (std.meta.stringToEnum(enum { auto, dat, p2p, cidr }, format) == null) return error.InvalidValue;
    return request(in.arena, .POST, in.command.path, &.{
        .{ "format", format },
        .{ "file", try in.readFile(in.arena, in.args[0]) },
    });
}

fn buildSetPref(in: Input) !Request {
    return request(in.arena, .POST, in.command.path, &.{.{ in.args[0], in.args[1] }});
}

fn buildApi(in: Input) !Request {
    const content_type = in.options[0];
    const body = if (in.args.len == 3) in.args[2] else "";
    if (std.mem.eql(u8, in.args[0], "get")) {
        if (in.args.len == 3 or content_type != null) return error.TooManyArguments;
        return .{ .path = in.args[1] };
    }
    if (!std.mem.eql(u8, in.args[0], "post")) return error.InvalidValue;
    return .{
        .method = .POST,
        .path = in.args[1],
        .body = body,
        .content_type = content_type orelse if (body.len > 0) api_client.form_type else null,
    };
}

const testing = std.testing;

fn testFile(_: Allocator, path: []const u8) anyerror![]const u8 {
    return if (std.mem.eql(u8, path, "file")) "AT&T:1.0.0.0-1.0.0.255\n" else error.FileNotFound;
}

fn testBuild(arena: Allocator, line: []const u8) !Request {
    var args = std.ArrayList([]const u8).empty;
    var it = std.mem.splitScalar(u8, line, ' ');
    while (it.next()) |arg| try args.append(arena, arg);
    return buildRequest(arena, try find(args.items[0]), args.items[1..], testFile);
}

test "each command builds its request" {
    const Case = struct { []const u8, Request.Method, []const u8, []const u8 };
    const cases = [_]Case{
        .{ "metrics", .GET, "/metrics", "" },
        .{ "list", .GET, "/api/v2/torrents/info", "" },
        .{ "status a&b", .GET, "/api/v2/torrents/info?hashes=a%26b", "" },
        .{ "add magnet:?xt=urn:btih:aa&dn=N&tr=http%3A%2F%2Ft", .POST, "/api/v2/torrents/add", "urls=magnet%3A%3Fxt%3Durn%3Abtih%3Aaa%26dn%3DN%26tr%3Dhttp%253A%252F%252Ft" },
        .{ "add --save-path /a+b&c --magnet magnet:?x", .POST, "/api/v2/torrents/add", "urls=magnet%3A%3Fx&savepath=%2Fa%2Bb%26c" },
        .{ "add file --save-path /a+b&c", .POST, "/api/v2/torrents/add?savepath=%2Fa%2Bb%26c", "AT&T:1.0.0.0-1.0.0.255\n" },
        .{ "add --skip-checking file --save-path /a", .POST, "/api/v2/torrents/add?savepath=%2Fa&skip_checking=true", "AT&T:1.0.0.0-1.0.0.255\n" },
        .{ "add file", .POST, "/api/v2/torrents/add", "AT&T:1.0.0.0-1.0.0.255\n" },
        .{ "delete aa", .POST, "/api/v2/torrents/delete", "hashes=aa&deleteFiles=false" },
        .{ "delete --delete-files aa", .POST, "/api/v2/torrents/delete", "hashes=aa&deleteFiles=true" },
        .{ "set-dl-limit global 5", .POST, "/api/v2/app/setPreferences", "dl_limit=5" },
        .{ "set-ul-limit aa 5", .POST, "/api/v2/torrents/setUploadLimit", "hashes=aa&limit=5" },
        .{ "get-ul-limit global", .GET, "/api/v2/app/preferences", "" },
        .{ "get-dl-limit aa", .POST, "/api/v2/torrents/downloadLimit", "hashes=aa" },
        .{ "move-cancel 7/8", .POST, "/api/v2/varuna/torrents/move/7%2F8/cancel", "" },
        .{ "peers aa", .GET, "/api/v2/sync/torrentPeers?hash=aa&rid=0", "" },
        .{ "maindata --rid 12", .GET, "/api/v2/sync/maindata?rid=12", "" },
        .{ "add-tracker aa http://t/?a&b http://u", .POST, "/api/v2/torrents/addTrackers", "hash=aa&urls=http%3A%2F%2Ft%2F%3Fa%26b%0Ahttp%3A%2F%2Fu" },
        .{ "remove-tracker aa u v w", .POST, "/api/v2/torrents/removeTrackers", "hash=aa&urls=u%7Cv%7Cw" },
        .{ "ban ::9", .POST, "/api/v2/transfer/banPeers", "peers=%3A%3A9" },
        .{ "banlist --json", .GET, "/api/v2/transfer/bannedPeers", "" },
        .{ "import-banlist file --format p2p", .POST, "/api/v2/transfer/importBanList", "format=p2p&file=AT%26T%3A1.0.0.0-1.0.0.255%0A" },
        .{ "set-pref a=b -1", .POST, "/api/v2/app/setPreferences", "a%3Db=-1" },
        .{ "shutdown", .POST, "/api/v2/app/shutdown", "" },
        .{ "shutdown --timeout 3", .POST, "/api/v2/app/shutdown", "timeout=3" },
        .{ "api post /x a=1&b=2", .POST, "/x", "a=1&b=2" },
        .{ "api get /x?y", .GET, "/x?y", "" },
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    for (cases) |case| {
        errdefer printReport("command: {s}\n", .{case[0]});
        const built = try testBuild(arena_state.allocator(), case[0]);
        try testing.expectEqual(case[1], built.method);
        try testing.expectEqualStrings(case[2], built.path);
        try testing.expectEqualStrings(case[3], built.body);
    }

    const json = try testBuild(arena_state.allocator(), "api post /x {\"a=\":1} --content-type application/json");
    try testing.expectEqualStrings("application/json", json.content_type.?);
    const file = try testBuild(arena_state.allocator(), "add file");
    try testing.expectEqualStrings("application/x-bittorrent", file.content_type.?);
}

test "no command ignores an argument" {
    const cases = [_]struct { anyerror, []const u8 }{
        .{ error.UnknownCommand, "nonsense" },
        .{ error.TooManyArguments, "list aa" },
        .{ error.UnknownOption, "list --rid 1" },
        .{ error.MissingArgument, "status" },
        .{ error.TooManyArguments, "status a b" },
        .{ error.MissingArgument, "add" },
        .{ error.MissingArgument, "add --save-path /x" },
        .{ error.TooManyArguments, "add file file" },
        .{ error.TooManyArguments, "add file --magnet magnet:?x" },
        .{ error.FileNotFound, "add missing" },
        .{ error.MissingValue, "maindata --rid" },
        .{ error.UnknownOption, "ban 1.2.3.4 --reason x" },
        .{ error.InvalidValue, "ban 1.2.3" },
        .{ error.InvalidValue, "import-banlist file --format xml" },
        .{ error.TooManyArguments, "api get /x body" },
        .{ error.InvalidValue, "api put /x" },
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    for (cases) |case| {
        errdefer printReport("command: {s}\n", .{case[1]});
        try testing.expectError(case[0], testBuild(arena_state.allocator(), case[1]));
    }
}

test "parseGlobalOptions stops at the command" {
    var options = GlobalOptions{ .username = "admin", .password = "adminadmin" };
    const args = [_][]const u8{ "varuna-ctl", "--format", "human", "--username", "alice", "list", "--rid" };
    try testing.expectEqual(5, try parseGlobalOptions(&args, &options));
    try testing.expectEqual(Format.human, options.format);
    try testing.expectEqualStrings("alice", options.username);
    try testing.expectEqualStrings("adminadmin", options.password);

    try testing.expectError(error.InvalidValue, parseGlobalOptions(&.{ "", "--format", "xml" }, &options));
    try testing.expectError(error.MissingValue, parseGlobalOptions(&.{ "", "--password" }, &options));
    try testing.expectError(error.UnknownOption, parseGlobalOptions(&.{ "", "--user", "x" }, &options));
}

test "parseGlobalOptions parses --url and --ca-file" {
    var options = GlobalOptions{ .username = "admin", .password = "adminadmin" };
    const args = [_][]const u8{
        "varuna-ctl", "--url", "https://box.example:8443/varuna", "--ca-file", "proxy-ca.pem", "list",
    };
    try testing.expectEqual(5, try parseGlobalOptions(&args, &options));
    try testing.expectEqualStrings("https://box.example:8443/varuna", options.url.?);
    try testing.expectEqualStrings("proxy-ca.pem", options.ca_file.?);

    try testing.expectError(error.MissingValue, parseGlobalOptions(&.{ "", "--url" }, &options));
    try testing.expectError(error.MissingValue, parseGlobalOptions(&.{ "", "--ca-file" }, &options));
    try testing.expectError(error.InvalidValue, parseGlobalOptions(&.{ "", "--ca-file", "" }, &options));
}

test "resolveTarget uses --url or the config file address" {
    const fallback_options = GlobalOptions{ .username = "u", .password = "p" };
    const fallback = try resolveTarget(fallback_options, "127.0.0.1", 8080);
    try testing.expectEqual(target.Scheme.http, fallback.scheme);
    try testing.expectEqualStrings("127.0.0.1", fallback.host);
    try testing.expectEqual(@as(u16, 8080), fallback.port);
    try testing.expectEqualStrings("", fallback.base_path);

    const https_options = GlobalOptions{ .username = "u", .password = "p", .url = "https://box.example:8443/varuna/" };
    const https = try resolveTarget(https_options, "ignored", 1);
    try testing.expectEqual(target.Scheme.https, https.scheme);
    try testing.expectEqualStrings("box.example", https.host);
    try testing.expectEqual(@as(u16, 8443), https.port);
    try testing.expectEqualStrings("/varuna", https.base_path);

    const http_options = GlobalOptions{ .username = "u", .password = "p", .url = "http://box.example/prefix" };
    const http = try resolveTarget(http_options, "ignored", 1);
    try testing.expectEqual(target.Scheme.http, http.scheme);
    try testing.expectEqual(@as(u16, 80), http.port);
    try testing.expectEqualStrings("/prefix", http.base_path);

    const ipv6_options = GlobalOptions{ .username = "u", .password = "p", .url = "https://[::1]:8443/varuna" };
    const ipv6 = try resolveTarget(ipv6_options, "ignored", 1);
    try testing.expectEqual(target.Scheme.https, ipv6.scheme);
    try testing.expectEqualStrings("::1", ipv6.host);
    try testing.expectEqual(@as(u16, 8443), ipv6.port);
    try testing.expectEqualStrings("/varuna", ipv6.base_path);

    const bad_options = [_]GlobalOptions{
        .{ .username = "u", .password = "p", .url = "" },
        .{ .username = "u", .password = "p", .url = "ftp://box.example" },
        .{ .username = "u", .password = "p", .url = "http://user:pass@box.example" },
        .{ .username = "u", .password = "p", .url = "https://box.example/varuna?x=1" },
        .{ .username = "u", .password = "p", .url = "https://box.example:99999" },
        .{ .username = "u", .password = "p", .url = "http://[::1" },
    };
    const expected = [_]target.Error{
        error.EmptyTarget,
        error.UnsupportedScheme,
        error.UserInfoNotAllowed,
        error.QueryOrFragmentNotAllowed,
        error.InvalidPort,
        error.InvalidHost,
    };
    for (bad_options, expected) |options, err| {
        try testing.expectError(err, resolveTarget(options, "ignored", 1));
    }
}
