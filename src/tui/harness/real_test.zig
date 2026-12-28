//! zig build test-tui-pty: varuna-tui in a pseudo-terminal, connected to a real
//! daemon that downloads from a second one. Everything is on the loopback
//! interface, with a local tracker and free ports.
//!
//! Arguments: varuna-tui varuna varuna-tools [directory for pictures]
const std = @import("std");
const printReport = @import("logging").report;
const tui = @import("tui");
const Shell = @import("shell");
const pty = @import("pty.zig");

/// The emulator reports every sequence that it does not know.
pub const std_options: std.Options = .{ .log_level = .err };

const linux = std.os.linux;
const Program = pty.Program;

const password = "correct horse&=%";
const evil_name = "evil\x1b[2J\x1b]0;owned\x07\x1b[31m.bin";

pub fn main(init: std.process.Init) !void {
    var shell: Shell = try .init(init.gpa, init.minimal, init.io);
    defer shell.deinit();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var t: Test = .{
        .shell = &shell,
        .gpa = init.gpa,
        .client = try shell.absPath(args[1]),
        .daemon_path = try shell.absPath(args[2]),
        .tools = try shell.absPath(args[3]),
        .pictures = if (args.len > 4) try shell.absPath(args[4]) else null,
        .dir = try shell.createTempDir("varuna-tui-test"),
    };
    t.run() catch |err| {
        printReport("FAILED while: {s}\nfiles are in {s}\n", .{ t.doing, t.dir });
        if (t.p) |p| p.deinit();
        for (&t.processes) |*slot| if (slot.*) |*x| x.stop();
        return err;
    };
    shell.removeTree(t.dir);
    printReport("test-tui-pty: all {d} steps passed\n", .{t.steps});
}

const Daemon = struct { dir: []const u8, data: []const u8, api: u16, peer: u16 };

const Test = struct {
    shell: *Shell,
    gpa: std.mem.Allocator,
    client: []const u8,
    daemon_path: []const u8,
    tools: []const u8,
    pictures: ?[]const u8,
    dir: []const u8,
    /// Tracker, seeding daemon, downloading daemon, HTTPS proxy.
    processes: [4]?Shell.ManagedProcess = @splat(null),
    p: ?*Program = null,
    doing: []const u8 = "",
    steps: usize = 0,

    fn step(self: *Test, what: []const u8) void {
        self.doing = what;
        self.steps += 1;
        printReport("[tui] {s}\n", .{what});
    }

    fn run(self: *Test) !void {
        const sh = self.shell;
        self.step("--version prints the version without needing a terminal");
        for ([_][]const u8{ "--version", "-V" }) |flag| {
            const result = try sh.execCapture(&.{ self.client, flag }, .{});
            defer result.deinit(self.gpa);
            if (!std.mem.eql(u8, result.stdout, "varuna-tui 0.1.0\n")) {
                printReport("expected varuna-tui 0.1.0, got: {s}\n", .{result.stdout});
                return error.UnexpectedVersionOutput;
            }
        }
        const content = try sh.path(&.{ self.dir, "content" });
        const album = try sh.path(&.{ content, "album" });
        try sh.makePath(album);
        const plain = try sh.path(&.{ content, "big file 日本語.bin" });
        try self.payload(plain, 24 << 20);
        try self.payload(try sh.path(&.{ content, evil_name }), 100_000);
        try self.payload(try sh.path(&.{ album, "one.flac" }), 300_000);
        try self.payload(try sh.path(&.{ album, "two.flac" }), 200_000);
        const shared_source = try sh.path(&.{ content, "shared.bin" });
        try self.payload(shared_source, 128 << 10);

        const tracker_port = try sh.portOrFree(null);
        const seeder: Daemon = .{ .dir = try sh.path(&.{ self.dir, "seed" }), .data = content, .api = try sh.portOrFree(null), .peer = try sh.portOrFree(null) };
        const daemon: Daemon = .{ .dir = try sh.path(&.{ self.dir, "main" }), .data = try sh.path(&.{ self.dir, "downloads" }), .api = try sh.portOrFree(null), .peer = try sh.portOrFree(null) };

        const names = [_][]const u8{ plain, try sh.path(&.{ content, evil_name }), album };
        const files = [_][]const u8{ "plain.torrent", "evil.torrent", "album.torrent" };
        var torrents: [3][]const u8 = undefined;
        var whitelist: std.ArrayList(u8) = .empty;
        defer whitelist.deinit(self.gpa);
        for (names, files, &torrents) |source, file, *path| {
            path.* = try sh.path(&.{ self.dir, file });
            const hash = try self.createTorrent(source, tracker_port, path.*, null);
            try whitelist.print(self.gpa, "{s}\n", .{hash[0..]});
        }
        const shared_a = try sh.path(&.{ self.dir, "shared-a.torrent" });
        const shared_b = try sh.path(&.{ self.dir, "shared-b.torrent" });
        const shared_hash_a = try self.createTorrent(shared_source, tracker_port, shared_a, 16 * 1024);
        const shared_hash_b = try self.createTorrent(shared_source, tracker_port, shared_b, 32 * 1024);
        try whitelist.print(self.gpa, "{s}\n{s}\n", .{ shared_hash_a[0..], shared_hash_b[0..] });
        const shared_hashes = [_][40]u8{ shared_hash_a, shared_hash_b };

        try self.withoutDaemon(daemon);
        try self.startTracker(tracker_port, whitelist.items);
        try self.startDaemon(1, seeder);
        for (torrents) |path| try self.seed(seeder, path);
        try self.seed(seeder, shared_a);
        try self.seed(seeder, shared_b);
        try self.waitForSeeds(seeder, whitelist.items);
        try self.startDaemon(2, daemon);
        try self.signIn();
        try self.preferences();
        try self.download(torrents[0], daemon, plain);
        try self.manage_torrent(torrents[0], daemon, plain, whitelist.items[0..40]);
        try self.actions();
        try self.details(torrents[2], daemon, content, tracker_port);
        try self.hostileName(torrents[1]);
        try self.arrived(daemon, content, evil_name);
        try self.queue_and_seeding();
        try self.sizes();
        try self.remove(torrents[0], daemon);
        try self.slowDaemon();
        try self.https(daemon);
        try self.restart(daemon);
        try self.warningsAndCrossSeedPreview(daemon, shared_source, shared_a, shared_b, &shared_hashes);
        try self.endings(daemon);
        for (&self.processes) |*slot| if (slot.*) |*x| x.stop();
    }

    // ── The world around the client ───────────────────────

    fn payload(self: *Test, path: []const u8, size: usize) !void {
        const bytes = try self.gpa.alloc(u8, size);
        defer self.gpa.free(bytes);
        var random: std.Random.DefaultPrng = .init(size);
        random.random().bytes(bytes);
        try self.shell.writeFile(path, bytes);
    }

    fn startTracker(self: *Test, port: u16, whitelist: []const u8) !void {
        const sh = self.shell;
        const dir = try sh.path(&.{ self.dir, "tracker" });
        try sh.makePath(dir);
        const list = try sh.path(&.{ dir, "whitelist.txt" });
        const config = try sh.path(&.{ dir, "opentracker.conf" });
        try sh.writeFile(list, whitelist);
        try sh.writeFile(config, try sh.fmt("listen.tcp_udp 127.0.0.1:{d}\naccess.whitelist {s}\n", .{ port, list }));
        self.processes[0] = try sh.spawnLogged(&.{ "opentracker", "-f", config }, .{
            .cwd = dir,
            .stdout_log = try sh.path(&.{ dir, "out.log" }),
            .stderr_log = try sh.path(&.{ dir, "err.log" }),
        });
        try sh.waitForService(&self.processes[0].?, port, 10_000);
    }

    fn startDaemon(self: *Test, slot: usize, d: Daemon) !void {
        const sh = self.shell;
        try sh.makePath(d.dir);
        try sh.makePath(d.data);
        try sh.writeFile(try sh.path(&.{ d.dir, "varuna.toml" }), try sh.fmt(
            \\[daemon]
            \\api_port = {d}
            \\api_bind = "127.0.0.1"
            \\api_username = "admin"
            \\api_password = "{s}"
            \\
            \\[storage]
            \\data_dir = "{s}"
            \\resume_db = "{s}/resume.db"
            \\
            \\[network]
            \\port_min = {d}
            \\port_max = {d}
            \\dht = false
            \\pex = false
            \\
        , .{ d.api, password, d.data, d.dir, d.peer, d.peer }));
        self.processes[slot] = try sh.spawnLogged(&.{self.daemon_path}, .{
            .cwd = d.dir,
            // The daemon keeps its DHT table under HOME.
            .home = d.dir,
            .stdout_log = try sh.path(&.{ d.dir, "out.log" }),
            .stderr_log = try sh.path(&.{ d.dir, "err.log" }),
        });
        try sh.waitForService(&self.processes[slot].?, d.api, 20_000);
    }

    fn createTorrent(self: *Test, source: []const u8, tracker_port: u16, output: []const u8, piece_length: ?u64) ![40]u8 {
        const sh = self.shell;
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.gpa);
        try argv.appendSlice(self.gpa, &.{
            self.tools,
            "create",
            "-a",
            try sh.fmt("http://127.0.0.1:{d}/announce", .{tracker_port}),
        });
        if (piece_length) |len| try argv.appendSlice(self.gpa, &.{ "-l", try sh.fmt("{d}", .{len}) });
        try argv.appendSlice(self.gpa, &.{ "-o", output, source });
        try sh.exec(argv.items, .{});
        const info = try sh.execCapture(&.{ self.tools, "inspect", output }, .{});
        defer info.deinit(self.gpa);
        const at = std.mem.indexOf(u8, info.stdout, "info_hash=") orelse return error.NoInfoHash;
        return info.stdout[at + 10 ..][0..40].*;
    }

    /// Adds a torrent to the seeding daemon with curl, so that a fault of the
    /// client cannot hide here.
    fn seed(self: *Test, d: Daemon, torrent: []const u8) !void {
        const sh = self.shell;
        const base = try sh.fmt("http://127.0.0.1:{d}/api/v2", .{d.api});
        const jar = try sh.path(&.{ self.dir, "cookies" });
        try sh.exec(&.{ "curl", "-sf", "-c", jar, try sh.fmt("{s}/auth/login", .{base}), "--data-urlencode", "username=admin", "--data-urlencode", "password=" ++ password }, .{});
        try sh.exec(&.{ "curl", "-sf", "-b", jar, try sh.fmt("{s}/torrents/add", .{base}), "-F", try sh.fmt("torrents=@{s}", .{torrent}) }, .{});
    }

    fn waitForSeeds(self: *Test, d: Daemon, hashes: []const u8) !void {
        const sh = self.shell;
        const base = try sh.fmt("http://127.0.0.1:{d}/api/v2", .{d.api});
        const jar = try sh.path(&.{ self.dir, "cookies" });
        // The daemon reads files that exist already only when it is told to.
        const list = try std.mem.replaceOwned(u8, sh.arena.allocator(), std.mem.trimEnd(u8, hashes, "\n"), "\n", "|");
        try sh.exec(&.{ "curl", "-sf", "-b", jar, try sh.fmt("{s}/torrents/recheck", .{base}), "--data-urlencode", try sh.fmt("hashes={s}", .{list}) }, .{});
        const Torrent = struct { progress: f64 };
        for (0..300) |_| {
            const r = try sh.execCapture(&.{ "curl", "-sf", "-b", jar, try sh.fmt("{s}/torrents/info", .{base}) }, .{});
            defer r.deinit(self.gpa);
            const all = try std.json.parseFromSlice([]const Torrent, self.gpa, r.stdout, .{ .ignore_unknown_fields = true });
            defer all.deinit();
            for (all.value) |t| {
                if (t.progress < 1) break;
            } else return;
            try sh.io.sleep(.fromMilliseconds(200), .awake);
        }
        return error.NoSeeds;
    }

    fn client_(self: *Test, d: Daemon, with_password: bool) !*Program {
        const p = try self.spawnClient(try self.shell.fmt("127.0.0.1:{d}", .{d.api}), null, with_password);
        self.p = p;
        return p;
    }

    fn spawnClient(self: *Test, target: []const u8, ca_file: ?[]const u8, with_password: bool) !*Program {
        const sh = self.shell;
        var argv_buf: [4][]const u8 = undefined;
        var n: usize = 0;
        argv_buf[n] = self.client;
        n += 1;
        argv_buf[n] = target;
        n += 1;
        if (ca_file) |ca| {
            argv_buf[n] = "--ca-file";
            argv_buf[n + 1] = ca;
            n += 2;
        }
        return Program.start(self.gpa, sh.io, .{
            .argv = argv_buf[0..n],
            .env = &.{
                "TERM=xterm-256color",               "COLORTERM=truecolor",
                try sh.fmt("HOME={s}", .{self.dir}), if (with_password) "VARUNA_PASSWORD=" ++ password else "UNUSED=",
            },
        });
    }

    /// The program writes no text that a stranger chose into the title, and so
    /// on. Only what the emulator shows may contain the harmless rest.
    fn picture(self: *Test, name: []const u8) !void {
        const dir = self.pictures orelse return;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const g = try self.p.?.screen(arena.allocator());
        var out: std.Io.Writer.Allocating = .init(arena.allocator());
        try g.writeSvg(&out.writer);
        try self.shell.makePath(dir);
        try self.shell.writeFile(try self.shell.path(&.{ dir, try self.shell.fmt("{s}.svg", .{name}) }), out.written());
    }

    // ── What a user does ──────────────────────────────────

    fn withoutDaemon(self: *Test, d: Daemon) !void {
        self.step("without a daemon the client starts, says why, and reacts to keys");
        const p = try self.client_(d, false);
        try p.run("wait:\"offline: connection refused\" ? wait:\"change the pane\" esc gone:\"change the pane\"");
    }

    fn signIn(self: *Test) !void {
        const p = self.p.?;
        self.step("when the daemon appears, the client connects and asks for a login");
        try p.run("wait:\"Sign in\"");
        self.step("a wrong password");
        try p.run("\"nonsense\" enter wait:\"Wrong user name or password\"");
        self.step("the right password");
        try p.run("ctrl-u");
        try p.send(password);
        try p.run("enter wait:\"online\" wait:\"No torrents\"");
    }

    fn preferences(self: *Test) !void {
        const p = self.p.?;
        self.step("read and apply server preferences, then verify the effective value");
        try p.run("P wait:\"Server preferences\" wait:\"Default save path\" ] ] ] wait:\"Maximum ratio\"");
        try p.run("j enter ctrl-u \"12.75\" enter wait:\"1 unsaved change\" w wait:\"Preferences applied.\" wait:\"12.75\" esc");
        try p.run("P wait:\"Default save path\" ] ] ] wait:\"12.75\" esc");
    }

    fn download(self: *Test, torrent: []const u8, d: Daemon, original: []const u8) !void {
        const p = self.p.?;
        self.step("add a torrent file and download it from the other daemon");
        try p.run("a");
        try p.send(torrent);
        try p.run("enter wait:\"Added\" wait:\"big file 日本語.bin\"");
        try p.waitFor("100%", true, 60_000);
        try p.run("wait:\"Seeding\"");
        try self.shell.exec(&.{ "cmp", original, try self.shell.path(&.{ d.data, "big file 日本語.bin" }) }, .{});
        self.step("add a torrent that the daemon has already");
        try p.run("a");
        try p.send(torrent);
        try p.run("enter wait:\"Not done\"");
        self.step("add a file that does not exist");
        try p.run("a \"~/missing.torrent\" enter wait:\"cannot read\"");
    }

    fn manage_torrent(self: *Test, torrent: []const u8, d: Daemon, original: []const u8, hash: []const u8) !void {
        const p = self.p.?;
        const sh = self.shell;
        self.step("rename the torrent and keep its original filename");
        try p.run("x n ctrl-u \"Renamed & 日本語\" enter wait:\"Torrent renamed\" wait:\"Renamed & 日本語\"");
        try sh.exec(&.{ "cmp", original, try sh.path(&.{ d.data, "big file 日本語.bin" }) }, .{});
        try p.run("x n ctrl-u \"big file 日本語.bin\" enter wait:\"big file 日本語.bin\"");

        self.step("export the original metainfo without overwriting a local file");
        const exported = try sh.path(&.{ self.dir, "export & copy.torrent" });
        try sh.writeFile(exported, "keep this");
        try p.run("x e ctrl-u");
        try p.send(exported);
        try p.run("enter wait:\"destination already exists\"");
        const sentinel = try sh.path(&.{ self.dir, "expected.txt" });
        try sh.writeFile(sentinel, "keep this");
        try sh.exec(&.{ "cmp", sentinel, exported }, .{});
        try p.run("x e ctrl-u \"~/exported.torrent\" enter wait:\"Saved .torrent\"");
        try sh.exec(&.{ "cmp", torrent, try sh.path(&.{ self.dir, "exported.torrent" }) }, .{});

        self.step("send the daemon's magnet link to the terminal clipboard");
        const from = p.raw.items.len;
        try p.run("x y wait:\"Magnet link sent to clipboard\"");
        const output = p.raw.items[from..];
        const prefix = "\x1b]52;c;";
        const start = (std.mem.indexOf(u8, output, prefix) orelse return error.NoClipboardWrite) + prefix.len;
        const end = std.mem.indexOf(u8, output[start..], "\x1b\\") orelse return error.UnterminatedClipboardWrite;
        const encoded = output[start..][0..end];
        const decoder = std.base64.standard.Decoder;
        const uri = try self.gpa.alloc(u8, try decoder.calcSizeForSlice(encoded));
        defer self.gpa.free(uri);
        try decoder.decode(uri, encoded);
        if (!std.mem.startsWith(u8, uri, try sh.fmt("magnet:?xt=urn:btih:{s}&", .{hash}))) return error.WrongMagnetLink;
        if (std.mem.indexOf(u8, uri, "&tr=") == null) return error.MagnetLinkHasNoTracker;

        self.step("move torrent data to a new server directory and back");
        const dest = try sh.path(&.{ self.dir, "new downloads" });
        const path = try sh.path(&.{ d.data, "big file 日本語.bin" });
        try p.run("resize:200x44 x m ctrl-u");
        try p.send(dest);
        try p.run("enter wait:\"Move requested\"");
        try p.waitFor(dest, true, 30_000);
        try sh.exec(&.{ "cmp", original, try sh.path(&.{ dest, "big file 日本語.bin" }) }, .{});
        if (sh.fileExists(path)) return error.OriginalDataDidNotMove;
        try p.run("x m ctrl-u");
        try p.send(d.data);
        try p.run("enter wait:\"Move requested\"");
        try p.waitFor(d.data, true, 30_000);
        try sh.exec(&.{ "cmp", original, path }, .{});
        try p.run("resize:120x36");
    }

    /// Every torrent finds its peers, not only the first one.
    fn arrived(self: *Test, d: Daemon, content: []const u8, name: []const u8) !void {
        const sh = self.shell;
        self.step("a torrent that was added later is downloaded too");
        const deadline = std.Io.Timestamp.now(sh.io, .awake).toMilliseconds() + 30_000;
        while (true) {
            if (sh.exec(&.{ "cmp", try sh.path(&.{ content, name }), try sh.path(&.{ d.data, name }) }, .{})) |_| return else |err| {
                if (std.Io.Timestamp.now(sh.io, .awake).toMilliseconds() > deadline) return err;
            }
            _ = try self.p.?.pump(500);
        }
    }

    fn actions(self: *Test) !void {
        const p = self.p.?;
        self.step("pause and resume");
        try p.run("space wait:\"Paused: big\" wait:\"Finished  ━\" space wait:\"Resumed: big\" wait:\"Seeding\"");
        self.step("new category and new tag");
        try p.run("c n \"isos & más\" enter wait:\"CATEGORIES\" wait:\"isos & más\"");
        try p.run("t \"later\" enter wait:\"TAGS\" wait:\"later\"");
        self.step("limits of the torrent and of the daemon");
        try p.run("b ctrl-u \"2048\" tab ctrl-u \"512\" enter wait:\"limit 2.0 MiB/s\" wait:\"limit 512 KiB/s\"");
        try p.run("B ctrl-u \"4096\" tab enter wait:\"of 4.0 MiB/s\"");
        self.step("recheck and reannounce");
        try p.run("r wait:\"compare it with the hashes\" enter wait:\"Rechecking: big\" wait:\"100%\"");
        try p.run("R wait:\"Asked trackers\"");
    }

    fn details(self: *Test, torrent: []const u8, d: Daemon, content: []const u8, tracker_port: u16) !void {
        const p = self.p.?;
        self.step("files, their priority, trackers and peers");
        try p.run("a");
        try p.send(torrent);
        try p.run("enter wait:\"album\" / \"album\" wait:\"1 of 2\" enter ] wait:\"one.flac\" wait:\"two.flac\"");
        // Each key depends on the priority that the client knows, so wait until
        // the list shows it. The other file stays "normal".
        try p.run("3 j space wait:\"File priority: skip\" wait:\"skip  \" space wait:\"File priority: normal\" gone:\"skip  \" + wait:\"high\"");
        try self.arrived(d, content, "album/one.flac");
        try self.arrived(d, content, "album/two.flac");
        try p.run("] wait:\"/announce\" wait:\"working\"");
        try self.picture("trackers");
        try self.tracker_management(tracker_port);
        // The seeder may still be connected, so there is a list or none.
        try p.run("] gone:\"/announce\" gone:\"Loading\"");
        try p.run("[ [ [ 2 esc wait:\"Torrents · 2\"");
    }

    fn tracker_management(self: *Test, port: u16) !void {
        const sh = self.shell;
        const p = self.p.?;
        self.step("add, edit and remove a tracker in the Trackers tab");
        try p.run("resize:200x44 3 a wait:\"Add tracker\"");
        try p.send(try sh.fmt("http://127.0.0.1:{d}/tui-add?key=a%0Ab&x=y", .{port}));
        try p.run("enter wait:\"Tracker added.\" wait:\"/tui-add?key=a%0Ab&x=y\" G e wait:\"Edit tracker\" ctrl-u");
        try p.send(try sh.fmt("http://127.0.0.1:{d}/tui-edit?key=c%7Cd&x=y", .{port}));
        try p.run("enter wait:\"Tracker updated.\" wait:\"/tui-edit?key=c%7Cd&x=y\" gone:\"/tui-add\"");
        try p.run("G delete wait:\"Remove tracker\" enter wait:\"Tracker removed.\" gone:\"/tui-edit\" wait:\"/announce\" resize:120x36");
    }

    fn hostileName(self: *Test, torrent: []const u8) !void {
        const p = self.p.?;
        self.step("a name with escape sequences does not reach the terminal");
        try p.run("a");
        try p.send(torrent);
        try p.run("enter wait:\"Added\" wait:\"evil�[2J�]0;owned��[31m.bin\"");
        try p.run("G g j j k d wait:\"Remove a torrent\" esc");
        try self.picture("real");
        for ([_][]const u8{ "\x1b]0;owned", "evil\x1b", "\x1b[2J\x1b]0" }) |bad| {
            if (std.mem.indexOf(u8, p.raw.items, bad) != null) return error.EscapeSequenceReachedTheTerminal;
        }
    }

    fn queue_and_seeding(self: *Test) !void {
        const p = self.p.?;
        self.step("reorder a torrent in all four directions");
        try p.run("/ \"big file\" wait:\"1 of 3\" enter");
        try p.run("P wait:\"Default save path\" ] ] enter w wait:\"Preferences applied.\" esc");
        try p.run("Q wait:\"Queue position 1\" b wait:\"Queue order updated.\"");
        try p.run("Q wait:\"Queue position 3\" t wait:\"Queue order updated.\"");
        try p.run("Q wait:\"Queue position 1\" d wait:\"Queue order updated.\"");
        try p.run("Q wait:\"Queue position 2\" u wait:\"Queue order updated.\"");
        try p.run("Q wait:\"Queue position 1\"");

        self.step("force start and restore normal start");
        try p.run("f wait:\"Force start requested.\" Q wait:\"Force start on\"");
        try p.run("n wait:\"Normal start requested.\" Q wait:\"Force start off\"");

        self.step("enable and disable super-seeding");
        try p.run("s wait:\"Super-seeding enabled.\" Q wait:\"Disable super-seeding\"");
        try p.run("s wait:\"Super-seeding disabled.\" Q wait:\"Enable super-seeding\"");

        self.step("set both share limits and verify the daemon reports them");
        try p.run("l ctrl-u \"100.5\" tab ctrl-u \"600\" enter wait:\"Share limits updated.\"");
        try p.run("Q wait:\"Ratio limit 100.5\" wait:\"Seeding time 600 min\" esc");
        try p.run("P wait:\"Default save path\" ] ] enter w wait:\"Preferences applied.\" esc esc");
    }

    fn sizes(self: *Test) !void {
        const p = self.p.?;
        self.step("small and large windows");
        try p.run("resize:60x12 wait:\"2 Torrents\" gone:\"1 Filters\" 1 wait:\"1 Filters\" 2");
        try p.run("resize:12x3 wait:\"Window too\" resize:1x1 resize:200x60 wait:\"1 Filters\" wait:\"Ratio\" resize:120x36 wait:\"1 Filters\"");
    }

    fn remove(self: *Test, torrent: []const u8, d: Daemon) !void {
        const p = self.p.?;
        const sh = self.shell;
        const big = try sh.path(&.{ d.data, "big file 日本語.bin" });
        self.step("remove a torrent and keep its files");
        try p.run("/ \"big file\" wait:\"1 of 3\" enter d wait:\"No data will be deleted\" enter wait:\"Removed, files kept\" wait:\"0 of 2\" esc");
        if (!sh.fileExists(big)) return error.FileIsGone;
        self.step("remove a torrent and delete its files");
        try p.run("a");
        try p.send(torrent);
        try p.run("enter / \"big file\" wait:\"1 of 3\" enter d j wait:\"WILL BE DELETED\" enter wait:\"Removed with its data\" wait:\"0 of 2\" esc");
        const deadline = std.Io.Timestamp.now(sh.io, .awake).toMilliseconds() + 10_000;
        while (sh.fileExists(big)) {
            if (std.Io.Timestamp.now(sh.io, .awake).toMilliseconds() > deadline) return error.FileIsStillThere;
            _ = try p.pump(50);
        }
    }

    fn slowDaemon(self: *Test) !void {
        const p = self.p.?;
        self.step("a daemon that does not answer does not stop the client");
        const pid = self.processes[2].?.child.id.?;
        _ = linux.kill(pid, .STOP);
        defer _ = linux.kill(pid, .CONT);
        try p.run("wait:\"waiting for an answer\" ? wait:\"change the pane\" esc / \"zzz\" wait:\"Nothing matches\" esc");
        _ = linux.kill(pid, .CONT);
        try p.run("wait:\"online\"");
    }

    fn https(self: *Test, d: Daemon) !void {
        const sh = self.shell;
        const port = try sh.portOrFree(null);
        const dir = try sh.path(&.{ self.dir, "https" });
        try sh.makePath(dir);
        const request_log = try sh.path(&.{ dir, "requests.log" });
        try sh.writeFile(request_log, "");
        self.processes[3] = try sh.spawnLogged(&.{
            "python3",
            try sh.absPath("scripts/tui_https_proxy.py"),
            "--port",
            try sh.fmt("{d}", .{port}),
            "--bind",
            "127.0.0.1",
            "--bind",
            "127.0.0.2",
            "--backend",
            try sh.fmt("127.0.0.1:{d}", .{d.api}),
            "--prefix",
            "/varuna",
            "--cert",
            try sh.absPath("testdata/tls/test-leaf.pem"),
            "--key",
            try sh.absPath("testdata/tls/test-leaf-key.pem"),
            "--request-log",
            request_log,
        }, .{
            .stdout_log = try sh.path(&.{ dir, "proxy.out" }),
            .stderr_log = try sh.path(&.{ dir, "proxy.err" }),
        });
        try sh.waitForService(&self.processes[3].?, port, 10_000);
        const ca = try sh.absPath("testdata/tls/test-ca.pem");
        const target = try sh.fmt("https://127.0.0.1:{d}/varuna", .{port});

        self.step("connect over HTTPS through a path-prefixed reverse proxy");
        {
            const p = try self.spawnClient(target, ca, true);
            defer p.deinit();
            try p.run(try sh.fmt(
                "wait:\"● online\" wait:\"https://127.0.0.1:{d}/varuna\" wait:\"album\"",
                .{port},
            ));
            self.step("pause and resume a torrent over HTTPS");
            try p.run("/ \"album\" enter space wait:\"Paused: album\" wait:\"Finished  ━\" space wait:\"Resumed: album\"");
            try expectEnd(p, "q", null);
        }

        // Everything after this point must fail before an HTTP request is sent.
        try sh.writeFile(request_log, "");
        self.step("an untrusted HTTPS certificate is refused before login");
        {
            const p = try self.spawnClient(target, null, true);
            defer p.deinit();
            try p.run("wait:\"the daemon's TLS certificate could not be verified\"");
            try expectEnd(p, "q", null);
        }
        self.step("a certificate for another address is refused");
        {
            const wrong = try sh.fmt("https://127.0.0.2:{d}/varuna", .{port});
            const p = try self.spawnClient(wrong, ca, true);
            defer p.deinit();
            try p.run("wait:\"the daemon's TLS certificate could not be verified\"");
            try expectEnd(p, "q", null);
        }
        self.step("a missing CA bundle file is reported clearly");
        {
            const missing = try sh.absPath("testdata/tls/missing-ca.pem");
            const p = try self.spawnClient(target, missing, true);
            defer p.deinit();
            try p.run("wait:\"the CA certificate file could not be loaded\"");
            try expectEnd(p, "q", null);
        }

        self.processes[3].?.stop();
        self.processes[3] = null;
        const log = try std.Io.Dir.cwd().readFileAlloc(sh.io, request_log, self.gpa, .limited(1 << 20));
        defer self.gpa.free(log);
        if (log.len != 0) {
            printReport("refused HTTPS clients reached the proxy:\n{s}\n", .{log});
            return error.RequestAfterRefusedTls;
        }
    }

    fn restart(self: *Test, d: Daemon) !void {
        const p = self.p.?;
        self.step("the daemon stops and starts again; the client signs in by itself");
        self.processes[2].?.stop();
        try p.run("wait:\"offline\" wait:\"evil\"");
        try self.startDaemon(2, d);
        // The daemon does not load its torrents again, so wait for the category.
        try p.run("wait:\"● online\" wait:\"isos & más\" gone:\"Sign in\"");
    }

    fn warningsAndCrossSeedPreview(
        self: *Test,
        d: Daemon,
        shared_source: []const u8,
        shared_a: []const u8,
        shared_b: []const u8,
        hashes: *const [2][40]u8,
    ) !void {
        const sh = self.shell;
        const p = self.p.?;
        self.step("active warnings overlay works against a healthy daemon");
        try p.run("W wait:\"Warnings and runtime health\" wait:\"No active warnings.\" wait:\"DNS:\" wait:\"File pool:\" esc");

        self.step("add two cross-seeded torrents that share one file and preview deleting one");
        const jar = try sh.path(&.{ self.dir, try sh.fmt("cookies-{d}", .{d.api}) });
        const base = try sh.fmt("http://127.0.0.1:{d}/api/v2", .{d.api});
        try sh.exec(&.{ "curl", "-sf", "-c", jar, try sh.fmt("{s}/auth/login", .{base}), "--data-urlencode", "username=admin", "--data-urlencode", "password=" ++ password }, .{});
        const target = try sh.path(&.{ d.data, "shared.bin" });
        try sh.exec(&.{ "cp", shared_source, target }, .{});
        for ([_][]const u8{ shared_a, shared_b }) |torrent| {
            try sh.exec(&.{ "curl", "-sf", "-b", jar, try sh.fmt("{s}/torrents/add", .{base}), "-F", try sh.fmt("torrents=@{s}", .{torrent}) }, .{});
        }
        const joined = try sh.fmt("{s}|{s}", .{ hashes.*[0], hashes.*[1] });
        try sh.exec(&.{ "curl", "-sf", "-b", jar, try sh.fmt("{s}/torrents/recheck", .{base}), "--data-urlencode", try sh.fmt("hashes={s}", .{joined}) }, .{});
        try self.renameViaCurl(d, jar, hashes.*[0], "Shared A");
        try self.renameViaCurl(d, jar, hashes.*[1], "Shared B");
        try self.waitForProgress(d, jar, hashes);

        try p.run("ctrl-r / \"Shared\" wait:\"Shared A\" wait:\"Shared B\" enter");
        try p.run("wait:\"Shared A\" d j wait:\"Will delete 0 exclusive files\" wait:\"will keep 1 shared\" wait:\"used by: Shared B\"");
        try self.picture("preview");
        try p.run("enter wait:\"Removed with its data\"");
        if (!sh.fileExists(target)) return error.SharedFileWasDeleted;
        try p.run("ctrl-r wait:\"Shared B\" esc");
    }

    fn renameViaCurl(self: *Test, d: Daemon, jar: []const u8, hash: [40]u8, name: []const u8) !void {
        const sh = self.shell;
        const base = try sh.fmt("http://127.0.0.1:{d}/api/v2", .{d.api});
        try sh.exec(&.{ "curl", "-sf", "-b", jar, try sh.fmt("{s}/torrents/rename", .{base}), "--data-urlencode", try sh.fmt("hash={s}", .{hash[0..]}), "--data-urlencode", try sh.fmt("name={s}", .{name}) }, .{});
    }

    fn waitForProgress(self: *Test, d: Daemon, jar: []const u8, hashes: *const [2][40]u8) !void {
        const sh = self.shell;
        const base = try sh.fmt("http://127.0.0.1:{d}/api/v2", .{d.api});
        const Row = struct { hash: []const u8, progress: f64 = 0 };
        for (0..300) |_| {
            const r = try sh.execCapture(&.{ "curl", "-sf", "-b", jar, try sh.fmt("{s}/torrents/info", .{base}) }, .{});
            defer r.deinit(self.gpa);
            const all = try std.json.parseFromSlice([]const Row, self.gpa, r.stdout, .{ .ignore_unknown_fields = true });
            defer all.deinit();
            var ready: usize = 0;
            for (all.value) |row| {
                for (hashes.*) |hash| {
                    if (std.ascii.eqlIgnoreCase(row.hash, hash[0..]) and row.progress >= 1) ready += 1;
                }
            }
            if (ready == hashes.*.len) return;
            try sh.io.sleep(.fromMilliseconds(200), .awake);
        }
        return error.CrossSeedNotReady;
    }

    fn endings(self: *Test, d: Daemon) !void {
        self.step("q ends the program and gives the terminal back");
        try expectEnd(self.p.?, "q", null);
        self.p.?.deinit();
        self.p = null;

        for ([_]linux.SIG{ .TERM, .HUP, .INT, .SEGV, .ABRT }) |signal| {
            self.step(try self.shell.fmt("the terminal is back after SIG{t}", .{signal}));
            const p = try self.client_(d, true);
            try p.run("wait:\"● online\"");
            try expectEnd(p, "", signal);
            p.deinit();
            self.p = null;
        }
    }

    fn expectEnd(p: *Program, keys: []const u8, signal: ?linux.SIG) !void {
        if (keys.len > 0) p.send(keys) catch |err| if (err != error.ProgramEnded) return err;
        if (signal) |s| p.kill(s);
        const status = try p.waitEnd(60_000);
        const expected: ?linux.SIG = if (signal == .SEGV) .ABRT else signal;
        const right = if (expected) |s| linux.W.IFSIGNALED(status) and linux.W.TERMSIG(status) == s else linux.W.IFEXITED(status) and linux.W.EXITSTATUS(status) == 0;
        if (!right) {
            printReport("wait status is 0x{x}\n", .{status});
            return error.UnexpectedEnd;
        }
        if (!try p.isRestored()) return error.TerminalNotRestored;
    }
};
