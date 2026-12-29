const std = @import("std");
const printReport = @import("logging").report;
const logging = @import("logging");
const toml = @import("toml");
const preferences = @import("daemon/preferences.zig");
const mse = @import("crypto/mse.zig");
const dns_mod = @import("io/dns.zig");
const dht_engine = @import("dht/dht.zig");

const fs = @import("fs_compat");
const posix = @import("posix_compat");
pub const RuntimeIoBackend = enum {
    auto,
    io_uring,
    epoll_posix,
    epoll_mmap,
    kqueue_posix,
    kqueue_mmap,
};

pub fn parseRuntimeIoBackend(value: []const u8) !RuntimeIoBackend {
    if (std.mem.eql(u8, value, "auto")) return .auto;
    if (std.mem.eql(u8, value, "io_uring") or std.mem.eql(u8, value, "io-uring")) return .io_uring;
    if (std.mem.eql(u8, value, "epoll_posix") or std.mem.eql(u8, value, "epoll-posix") or std.mem.eql(u8, value, "epoll+posix")) return .epoll_posix;
    if (std.mem.eql(u8, value, "epoll_mmap") or std.mem.eql(u8, value, "epoll-mmap") or std.mem.eql(u8, value, "epoll+mmap")) return .epoll_mmap;
    if (std.mem.eql(u8, value, "kqueue_posix") or std.mem.eql(u8, value, "kqueue-posix") or std.mem.eql(u8, value, "kqueue+posix")) return .kqueue_posix;
    if (std.mem.eql(u8, value, "kqueue_mmap") or std.mem.eql(u8, value, "kqueue-mmap") or std.mem.eql(u8, value, "kqueue+mmap")) return .kqueue_mmap;
    return error.InvalidIoBackend;
}

pub fn runtimeIoBackendName(value: RuntimeIoBackend) []const u8 {
    return switch (value) {
        .auto => "auto",
        .io_uring => "io_uring",
        .epoll_posix => "epoll_posix",
        .epoll_mmap => "epoll_mmap",
        .kqueue_posix => "kqueue_posix",
        .kqueue_mmap => "kqueue_mmap",
    };
}

pub fn parseByteSizeToml(value: toml.Value) !u64 {
    return switch (value) {
        .integer => |x| blk: {
            if (x < 0) return error.InvalidByteSize;
            break :blk @intCast(x);
        },
        .string => |s| parseByteSizeString(s),
        else => error.InvalidByteSize,
    };
}

pub fn parseByteSizeString(value: []const u8) !u64 {
    if (value.len == 0) return error.InvalidByteSize;

    var digit_end: usize = 0;
    while (digit_end < value.len and std.ascii.isDigit(value[digit_end])) {
        digit_end += 1;
    }
    if (digit_end == 0) return error.InvalidByteSize;
    if (digit_end < value.len and (value[digit_end] == '.' or value[digit_end] == '-')) return error.InvalidByteSize;

    const number = std.fmt.parseInt(u64, value[0..digit_end], 10) catch |err| switch (err) {
        error.Overflow => return error.Overflow,
        else => return error.InvalidByteSize,
    };
    const suffix = value[digit_end..];
    const multiplier = byteSizeMultiplier(suffix) orelse return error.InvalidByteSize;
    return std.math.mul(u64, number, multiplier) catch error.Overflow;
}

fn byteSizeMultiplier(suffix: []const u8) ?u64 {
    if (suffix.len == 0) return 1;
    if (std.mem.eql(u8, suffix, "K") or std.mem.eql(u8, suffix, "KB") or std.mem.eql(u8, suffix, "KiB")) return 1024;
    if (std.mem.eql(u8, suffix, "M") or std.mem.eql(u8, suffix, "MB") or std.mem.eql(u8, suffix, "MiB")) return 1024 * 1024;
    if (std.mem.eql(u8, suffix, "G") or std.mem.eql(u8, suffix, "GB") or std.mem.eql(u8, suffix, "GiB")) return 1024 * 1024 * 1024;
    if (std.mem.eql(u8, suffix, "T") or std.mem.eql(u8, suffix, "TB") or std.mem.eql(u8, suffix, "TiB")) return 1024 * 1024 * 1024 * 1024;
    if (std.mem.eql(u8, suffix, "E") or std.mem.eql(u8, suffix, "EB") or std.mem.eql(u8, suffix, "EiB")) return 1024 * 1024 * 1024 * 1024 * 1024 * 1024;
    return null;
}

/// Fine-grained transport control inspired by uTorrent's `bt.transp_disposition`.
/// Each bit controls a specific transport direction:
///   bit 0 (1): allow outgoing TCP connections
///   bit 1 (2): allow outgoing uTP connections
///   bit 2 (4): allow incoming TCP connections
///   bit 3 (8): allow incoming uTP connections
pub const TransportDisposition = packed struct(u8) {
    outgoing_tcp: bool = true,
    outgoing_utp: bool = true,
    incoming_tcp: bool = true,
    incoming_utp: bool = true,
    _padding: u4 = 0,

    /// All transports enabled (default). Equivalent to bitfield value 15.
    pub const tcp_and_utp: TransportDisposition = .{};

    /// TCP only: no uTP in any direction. Equivalent to bitfield value 5.
    pub const tcp_only: TransportDisposition = .{
        .outgoing_tcp = true,
        .outgoing_utp = false,
        .incoming_tcp = true,
        .incoming_utp = false,
    };

    /// uTP only: no TCP in any direction. Equivalent to bitfield value 10.
    pub const utp_only: TransportDisposition = .{
        .outgoing_tcp = false,
        .outgoing_utp = true,
        .incoming_tcp = false,
        .incoming_utp = true,
    };

    /// True when at least one outbound transport is enabled.
    pub fn canConnectOutbound(self: TransportDisposition) bool {
        return self.outgoing_tcp or self.outgoing_utp;
    }

    /// True when at least one inbound transport is enabled.
    pub fn canAcceptInbound(self: TransportDisposition) bool {
        return self.incoming_tcp or self.incoming_utp;
    }

    /// Convert to the uTorrent-compatible integer representation.
    pub fn toBitfield(self: TransportDisposition) u8 {
        return @bitCast(self);
    }

    /// Parse from a uTorrent-compatible integer representation.
    pub fn fromBitfield(value: u8) TransportDisposition {
        var disp: TransportDisposition = @bitCast(value);
        disp._padding = 0;
        return disp;
    }

    /// Construct from the legacy `enable_utp` boolean.
    /// true  -> tcp_and_utp (all enabled)
    /// false -> tcp_only (TCP only)
    pub fn fromEnableUtp(enable_utp: bool) TransportDisposition {
        return if (enable_utp) tcp_and_utp else tcp_only;
    }

    /// Return the legacy `enable_utp` equivalent: true if any uTP direction is enabled.
    pub fn toEnableUtp(self: TransportDisposition) bool {
        return self.outgoing_utp or self.incoming_utp;
    }

    /// Parse a human-readable transport preset name from TOML config.
    /// Accepts: "all", "tcp_and_utp", "tcp_only", "utp_only".
    pub fn parsePreset(value: []const u8) !TransportDisposition {
        if (std.mem.eql(u8, value, "all")) return tcp_and_utp;
        if (std.mem.eql(u8, value, "tcp_and_utp")) return tcp_and_utp;
        if (std.mem.eql(u8, value, "tcp_only")) return tcp_only;
        if (std.mem.eql(u8, value, "utp_only")) return utp_only;
        return error.InvalidTransportPreset;
    }

    /// Parse a single transport flag name. Returns the corresponding
    /// disposition with only that flag enabled (all others false).
    pub fn parseFlag(value: []const u8) !TransportDisposition {
        if (std.mem.eql(u8, value, "tcp_inbound")) return .{
            .outgoing_tcp = false,
            .outgoing_utp = false,
            .incoming_tcp = true,
            .incoming_utp = false,
        };
        if (std.mem.eql(u8, value, "tcp_outbound")) return .{
            .outgoing_tcp = true,
            .outgoing_utp = false,
            .incoming_tcp = false,
            .incoming_utp = false,
        };
        if (std.mem.eql(u8, value, "utp_inbound")) return .{
            .outgoing_tcp = false,
            .outgoing_utp = false,
            .incoming_tcp = false,
            .incoming_utp = true,
        };
        if (std.mem.eql(u8, value, "utp_outbound")) return .{
            .outgoing_tcp = false,
            .outgoing_utp = true,
            .incoming_tcp = false,
            .incoming_utp = false,
        };
        return error.InvalidTransportFlag;
    }

    /// Build a TransportDisposition from a list of individual flag names.
    /// Starts with all flags disabled, enables each named flag.
    /// Valid flag names: "tcp_inbound", "tcp_outbound", "utp_inbound", "utp_outbound".
    pub fn parseFlags(values: []const []const u8) !TransportDisposition {
        var result: TransportDisposition = .{
            .outgoing_tcp = false,
            .outgoing_utp = false,
            .incoming_tcp = false,
            .incoming_utp = false,
        };
        for (values) |flag| {
            const single = try parseFlag(flag);
            result.outgoing_tcp = result.outgoing_tcp or single.outgoing_tcp;
            result.outgoing_utp = result.outgoing_utp or single.outgoing_utp;
            result.incoming_tcp = result.incoming_tcp or single.incoming_tcp;
            result.incoming_utp = result.incoming_utp or single.incoming_utp;
        }
        return result;
    }
};

pub const Config = struct {
    daemon: Daemon = .{},
    logging: Logging = .{},
    storage: Storage = .{},
    network: Network = .{},
    performance: Performance = .{},

    pub const Logging = struct {
        level: []const u8 = "info",
        format: []const u8 = "logfmt",
        console: bool = true,
        file: ?[]const u8 = null,
        journal: []const u8 = "off",
        journal_socket: []const u8 = "/run/systemd/journal/socket",

        pub fn options(self: Logging) !logging.Options {
            const journal = std.meta.stringToEnum(logging.Journal, self.journal) orelse return error.InvalidLogJournal;
            if (!self.console and self.file == null and journal == .off) return error.NoLogSink;
            if (journal != .off) {
                if (@import("builtin").os.tag != .linux) return error.JournalRequiresLinux;
                const path = self.journal_socket;
                if (path.len == 0 or path[0] != '/' or path.len >= @sizeOf(@FieldType(posix.sockaddr.un, "path")) or
                    std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidJournalSocket;
            }
            if (self.file) |path| {
                if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidLogPath;
            }
            return .{
                .journal = journal,
                .level = std.meta.stringToEnum(logging.Level, self.level) orelse return error.InvalidLogLevel,
                .format = std.meta.stringToEnum(logging.Format, self.format) orelse return error.InvalidLogFormat,
            };
        }

        pub fn tomlIntoStruct(ctx: anytype, table: *toml.Table) !Logging {
            var result: Logging = .{};
            try setFields(Logging, &result, ctx.alloc, table);
            return result;
        }
    };

    pub const Daemon = struct {
        api_port: u16 = 8080,
        /// The addresses where the WebAPI listens. Without this and `api_device`:
        /// 127.0.0.1. The file may have one string instead of a list.
        api_bind: ?[]const []const u8 = null,
        /// The WebAPI only takes connections that come in over these interfaces.
        api_device: ?[]const []const u8 = null,
        api_username: []const u8 = "admin",
        api_password: []const u8 = "adminadmin",
        /// Optional read-only bearer credential for GET /metrics.
        metrics_token: ?[]const u8 = null,
        /// Runtime IO backend: "auto", "io_uring", "epoll_posix",
        /// "epoll_mmap", "kqueue_posix", or "kqueue_mmap".
        io_backend: []const u8 = "auto",
        /// Enable torrent queueing. When false, all torrents are active.
        queueing_enabled: bool = false,
        /// Max torrents actively downloading. -1 = unlimited.
        max_active_downloads: i32 = 5,
        /// Max torrents actively seeding. -1 = unlimited.
        max_active_uploads: i32 = 5,
        /// Overall max active torrents (downloading + seeding). -1 = unlimited.
        max_active_torrents: i32 = -1,
        /// Enable global share ratio limit enforcement.
        max_ratio_enabled: bool = false,
        /// Target share ratio (e.g. 2.0 = upload 2x download). -1 = disabled.
        max_ratio: f64 = -1.0,
        /// Action when ratio limit reached: 0 = pause, 1 = remove torrent.
        max_ratio_act: u8 = 0,
        /// Enable global seeding time limit enforcement.
        max_seeding_time_enabled: bool = false,
        /// Maximum minutes to seed after completion. -1 = disabled.
        max_seeding_time: i64 = -1,
        /// Enable global inactive seeding time limit enforcement.
        max_inactive_seeding_time_enabled: bool = false,
        /// Maximum minutes to seed without uploading payload. -1 = disabled.
        max_inactive_seeding_time: i64 = -1,
        /// Total shutdown budget in seconds after SIGTERM/SIGINT or a WebAPI
        /// shutdown request. Part of it is reserved for final cleanup.
        /// 0 = skip draining, with a one-second cleanup ceiling.
        shutdown_timeout: u32 = 10,
        _configured_preferences: preferences.Fields = .empty,

        pub fn tomlIntoStruct(ctx: anytype, table: *toml.Table) !Daemon {
            var result = Daemon{};
            inline for (comptime std.enums.values(preferences.Field)) |field| {
                if (@hasField(Daemon, @tagName(field))) {
                    if (table.contains(@tagName(field))) result._configured_preferences.insert(field);
                }
            }
            try setFields(Daemon, &result, ctx.alloc, table);
            return result;
        }

        /// The address where a client on this machine finds the WebAPI. With
        /// only `api_device` that is right if the loopback interface is in it.
        pub fn apiHost(self: *const Daemon) []const u8 {
            const addresses = self.api_bind orelse return "127.0.0.1";
            for (addresses) |address| {
                if (std.mem.eql(u8, address, "0.0.0.0")) return "127.0.0.1";
                if (std.mem.eql(u8, address, "::")) return "::1";
                if (std.mem.startsWith(u8, address, "127.") or std.mem.eql(u8, address, "::1")) return address;
            }
            return if (addresses.len > 0) addresses[0] else "127.0.0.1";
        }
    };

    pub const Storage = struct {
        resume_db: ?[]const u8 = null,
        /// Administrator only. LoadedConfig's TOML arena owns the list and names.
        allowed_roots: []const []const u8 = &.{},
        data_dir: ?[]const u8 = null,
        /// Linux data handles. Zero chooses up to 512 based on RLIMIT_NOFILE.
        file_pool_size: u32 = 0,
        temp_path: []const u8 = "",
        temp_path_enabled: bool = false,
        _configured_preferences: preferences.Fields = .empty,

        pub fn tomlIntoStruct(ctx: anytype, table: *toml.Table) !Storage {
            var result = Storage{};
            inline for (.{ .{ "download_dir", "data_dir" }, .{ "temp_dir", "temp_path" } }) |pair| {
                if (table.fetchRemove(pair[0])) |entry| {
                    if (table.contains(pair[1])) return error.DuplicateStoragePath;
                    ctx.alloc.free(entry.key);
                    try table.put(try ctx.alloc.dupe(u8, pair[1]), entry.value);
                }
            }
            if (table.contains("data_dir")) result._configured_preferences.insert(.save_path);
            if (table.contains("temp_path")) result._configured_preferences.insert(.temp_path);
            if (table.contains("temp_path_enabled")) result._configured_preferences.insert(.temp_path_enabled);
            try setFields(Storage, &result, ctx.alloc, table);
            return result;
        }
    };

    pub const Network = struct {
        /// Runtime policy for hostname lookups in the Linux daemon.
        dns: dns_mod.Mode = dns_mod.default_mode,
        /// Proxy for outbound torrent traffic, with a numeric IP and explicit port.
        proxy: ?[]const u8 = null,
        proxy_username: ?[]const u8 = null,
        proxy_password: ?[]const u8 = null,
        proxy_tls_name: ?[]const u8 = null,

        /// Peer listen port. TOML also accepts the shorter spelling `port`.
        port_min: u16 = 6881,
        port_max: u16 = 6889,
        max_peers: u32 = 50,
        /// Global maximum number of connections across all torrents. Those that get
        /// the metadata of magnet links count too, but each magnet link may always
        /// have one of them, or it would wait without end in a full daemon. At most
        /// 16 magnet links look for metadata at a time.
        max_connections: u32 = 500,
        /// Maximum number of peers per individual torrent.
        max_peers_per_torrent: u32 = 100,
        /// Maximum number of simultaneous outbound connections (SYN queue
        /// protection). Here too, each magnet link may always have one.
        max_half_open: u32 = 50,
        /// TCP peer connect timeout in milliseconds. Applies to outbound
        /// BitTorrent TCP peers. Default: 3 seconds.
        peer_connect_timeout_ms: u32 = 3000,
        /// Global download speed limit in bytes/sec. 0 = unlimited.
        dl_limit: u64 = 0,
        /// Global upload speed limit in bytes/sec. 0 = unlimited.
        ul_limit: u64 = 0,
        /// Network interface for torrent traffic (e.g. "wg0"). The WebAPI
        /// uses its own settings. Before Linux 5.7 it needs CAP_NET_RAW.
        ///
        /// Torrent sockets wait for this device. Linux scopes native DNS
        /// requests to the link and binds fallback sockets to the device.
        /// The local resolver controls forwarding. See docs/bind-settings.md.
        bind_device: ?[]const u8 = null,
        /// Local IP address of all sockets except the one of the WebAPI (e.g.
        /// "10.0.0.1"). Peers, trackers, web seeds and DHT nodes of the other
        /// family (IPv6 for this example) are not contacted. The rest is as
        /// for `bind_device`.
        bind_address: ?[]const u8 = null,
        /// MSE encryption mode: "forced", "preferred", "enabled", "disabled".
        /// forced   = only encrypted connections (RC4)
        /// preferred = prefer encryption, allow plaintext fallback
        /// enabled  = allow both encryption and plaintext
        /// disabled = no MSE, plaintext only (default)
        encryption: []const u8 = "preferred",
        /// Masquerade as a different client for peer ID generation.
        /// Format: "ClientName X.Y.Z" e.g. "qBittorrent 5.1.4", "rTorrent 0.16".
        /// Supported: qBittorrent, rTorrent, uTorrent, Deluge, Transmission.
        /// When null (default), uses Varuna's own peer ID prefix (-VR0100-).
        masquerade_as: ?[]const u8 = null,
        /// Disable tracker announces and scrapes, and rely on DHT/PEX for peer discovery.
        /// Useful for testing DHT peer discovery or for privacy-conscious operation.
        /// Private torrents (private=1 flag) always use the tracker regardless of this setting.
        disable_trackers: bool = false,
        /// Default periodic tracker announce interval in seconds. Used until a
        /// tracker returns an interval, and as the fallback for HTTP trackers
        /// that omit the field. Default: 30 minutes.
        default_announce_interval: u32 = 1800,
        /// Minimum periodic tracker announce interval in seconds. Tracker
        /// responses below this value are clamped. Default: 5 minutes.
        min_announce_interval: u32 = 300,
        /// Maximum bytes to request in a single web seed HTTP Range request.
        /// Larger values batch more pieces per request, reducing HTTP overhead.
        /// Default: 16 MB.
        web_seed_max_request_bytes: u32 = 16 * 1024 * 1024,
        /// Enable DHT (BEP 5) for distributed peer discovery.
        dht: bool = true,
        /// The most packets per second that the DHT searches for all torrents
        /// send together, from 1 to 2000. Varuna searches each torrent every 15
        /// minutes, and one without peers to download from every 5 minutes. It
        /// sends only what that needs: up to 20 packets per second for some 360
        /// torrents, and 200 for some 3,600. With more torrents each has to wait
        /// longer for its turn. Other clients find a torrent on the DHT for about
        /// 30 minutes after its turn, so 200 is enough to keep some 8,000 there.
        /// A hybrid torrent counts as two, a private one not at all.
        ///
        /// The packets go to thousands of different addresses, 200 per second to
        /// some 6,000 in 30 seconds. A NAT router keeps each in a table, and one
        /// with a small table may then drop other connections. If the network gets
        /// slow or unreliable with many torrents, lower this. Each packet per
        /// second also takes up to 65 KB of memory for the searches that run.
        /// `dht = false` turns the DHT off.
        dht_max_packets_per_second: u32 = dht_engine.default_max_packets_per_second,
        /// Enable PEX (BEP 11) for peer exchange between connected peers.
        pex: bool = true,
        /// Legacy toggle for uTP (BEP 29) transport for peer connections.
        /// Kept for backwards compatibility with existing config files.
        /// When `transport` is also set, `transport` takes precedence.
        /// true  -> "tcp_and_utp" (both TCP and uTP enabled in all directions)
        /// false -> "tcp_only"    (TCP only, no uTP)
        enable_utp: bool = true,
        /// Fine-grained transport control. Accepts either a preset string
        /// ("all", "tcp_and_utp", "tcp_only", "utp_only") or a list of
        /// individual flags (["tcp_inbound", "tcp_outbound", "utp_inbound",
        /// "utp_outbound"]). Takes precedence over `enable_utp` when set.
        /// Default null means fall through to `enable_utp`.
        transport: ?TransportDisposition = null,
        /// Initial uTP packet pool budget. TOML accepts integer bytes or
        /// strings with binary suffixes such as "8MiB".
        utp_packet_pool_initial_bytes: u64 = (@import("net/utp_settings.zig").UtpSettings{}).packet_pool_initial_bytes,
        /// Maximum uTP packet pool budget. TOML accepts integer bytes or
        /// strings with binary suffixes such as "256MiB".
        utp_packet_pool_max_bytes: u64 = 256 * 1024 * 1024,
        utp_target_delay_ms: u32 = 100,
        utp_min_timeout_ms: u32 = 500,
        utp_connect_timeout_ms: u32 = 3000,
        utp_syn_resends: u8 = 2,
        utp_fin_resends: u8 = 2,
        _configured_preferences: preferences.Fields = .empty,
        utp_data_resends: u8 = 3,

        /// Resolve the effective TransportDisposition from config fields.
        /// `transport` takes precedence when set; otherwise falls back to `enable_utp`.
        pub fn parse_proxy(self: Network) !?@import("io/proxy.zig").Proxy {
            const proxy_mod = @import("io/proxy.zig");
            const url = self.proxy orelse {
                if (self.proxy_username != null or self.proxy_password != null) return error.InvalidProxyCredentials;
                if (self.proxy_tls_name != null) return error.InvalidProxyTlsName;
                return null;
            };
            var proxy = try proxy_mod.Proxy.init(url, self.proxy_username, self.proxy_password);
            if (proxy.mode == .https and @import("build_options").tls_backend == .none)
                return error.HttpsProxyRequiresTls;
            if (self.proxy_tls_name) |name| {
                if (proxy.mode != .https or name.len > 253) return error.InvalidProxyTlsName;
                _ = proxy_mod.Destination.from_host(name, 0) catch return error.InvalidProxyTlsName;
                proxy.tls_identity = name;
            }
            return proxy;
        }

        pub fn resolveTransportDisposition(self: Network) TransportDisposition {
            if (self.transport) |disp| {
                return disp;
            }
            return TransportDisposition.fromEnableUtp(self.enable_utp);
        }

        /// Parse the port alias, DNS policy and transport presets before the other fields.
        pub fn tomlIntoStruct(ctx: anytype, table: *toml.Table) !Network {
            var result = Network{};
            const alloc = ctx.alloc;
            captureNetworkPreferences(&result._configured_preferences, table);
            const explicit_port_min = table.contains("port_min");
            const port_alias: ?u16 = if (table.fetchRemove("port")) |entry| port: {
                alloc.free(entry.key);
                defer entry.value.deinit(alloc);
                var alias = Network{};
                try setField(Network, &alias, "port_min", alloc, entry.value);
                break :port alias.port_min;
            } else null;

            if (table.fetchRemove("dns")) |entry| {
                alloc.free(entry.key);
                defer entry.value.deinit(alloc);
                result.dns = switch (entry.value) {
                    .string => |name| std.meta.stringToEnum(dns_mod.Mode, name) orelse return error.InvalidDnsMode,
                    else => return error.InvalidValueType,
                };
            }

            // Handle `transport` specially: string preset or array of flags.
            if (table.fetchRemove("transport")) |entry| {
                alloc.free(entry.key);
                switch (entry.value) {
                    .string => |s| {
                        result.transport = TransportDisposition.parsePreset(s) catch
                            return error.InvalidTransportPreset;
                    },
                    .array => |ar| {
                        // Collect string values from the array.
                        var flags: [4][]const u8 = undefined;
                        if (ar.items.len == 0 or ar.items.len > 4) return error.InvalidTransportFlag;
                        for (ar.items, 0..) |item, i| {
                            switch (item) {
                                .string => |s| flags[i] = s,
                                else => return error.InvalidTransportFlag,
                            }
                        }
                        result.transport = TransportDisposition.parseFlags(flags[0..ar.items.len]) catch
                            return error.InvalidTransportFlag;
                    },
                    else => return error.InvalidTransportPreset,
                }
            }

            try setFields(Network, &result, alloc, table);
            if (port_alias) |port| {
                if (explicit_port_min and result.port_min != port) return error.ConflictingPeerListenPorts;
                result.port_min = port;
            }
            return result;
        }
    };

    /// Set all fields that the table has. The others keep their values, and
    /// unknown keys are ignored.
    fn setFields(comptime T: type, dest: *T, alloc: std.mem.Allocator, table: *toml.Table) !void {
        inline for (@typeInfo(T).@"struct".field_names) |field_name| {
            if (comptime std.mem.startsWith(u8, field_name, "_")) continue;
            if (table.fetchRemove(field_name)) |entry| {
                alloc.free(entry.key);
                if (comptime std.mem.eql(u8, field_name, "utp_packet_pool_initial_bytes") or
                    std.mem.eql(u8, field_name, "utp_packet_pool_max_bytes"))
                {
                    @field(dest.*, field_name) = parseByteSizeToml(entry.value) catch
                        return error.InvalidValueType;
                } else {
                    try setField(T, dest, field_name, alloc, entry.value);
                }
            }
        }

        var it = table.iterator();
        while (it.next()) |entry| {
            alloc.free(entry.key_ptr.*);
            entry.value_ptr.deinit(alloc);
        }
        table.deinit();
    }

    fn captureNetworkPreferences(configured: *preferences.Fields, table: *toml.Table) void {
        const direct = [_]preferences.Field{ .dl_limit, .dht, .pex, .encryption, .web_seed_max_request_bytes };
        for (direct) |field| if (table.contains(@tagName(field))) {
            configured.insert(field);
        };
        if (table.contains("ul_limit")) configured.insert(.up_limit);
        if (table.contains("port_min") or table.contains("port")) configured.insert(.listen_port);
        if (table.contains("bind_device")) configured.insert(.current_network_interface);
        if (table.contains("max_connections")) configured.insert(.max_connec);
        if (table.contains("transport") or table.contains("enable_utp")) {
            configured.* = configured.unionWith(preferences.transport_fields);
        }
    }

    pub fn configuredPreferences(self: Config) preferences.Fields {
        return self.daemon._configured_preferences.unionWith(self.storage._configured_preferences)
            .unionWith(self.network._configured_preferences);
    }

    /// Apply the settings saved through the WebAPI after reading TOML and
    /// before opening sockets. Saved settings take precedence field by field.
    pub fn applySavedPreferences(self: *Config, patch: preferences.Update) !void {
        if (patch.dl_limit) |value| self.network.dl_limit = value;
        if (patch.up_limit) |value| self.network.ul_limit = value;
        if (patch.max_ratio_enabled) |value| self.daemon.max_ratio_enabled = value;
        if (patch.max_ratio) |value| self.daemon.max_ratio = value;
        if (patch.max_ratio_act) |value| self.daemon.max_ratio_act = if (value <= 3) value else 0;
        if (patch.max_seeding_time_enabled) |value| self.daemon.max_seeding_time_enabled = value;
        if (patch.max_seeding_time) |value| self.daemon.max_seeding_time = value;
        if (patch.max_inactive_seeding_time_enabled) |value| self.daemon.max_inactive_seeding_time_enabled = value;
        if (patch.max_inactive_seeding_time) |value| self.daemon.max_inactive_seeding_time = value;
        if (patch.queueing_enabled) |value| self.daemon.queueing_enabled = value;
        if (patch.max_active_downloads) |value| self.daemon.max_active_downloads = value;
        if (patch.max_active_uploads) |value| self.daemon.max_active_uploads = value;
        if (patch.max_active_torrents) |value| self.daemon.max_active_torrents = value;
        if (patch.dht) |value| self.network.dht = value;
        if (patch.pex) |value| self.network.pex = value;
        if (patch.transport_disposition) |value| {
            if (value > 15) return error.InvalidTransportFlag;
            self.network.transport = TransportDisposition.fromBitfield(value);
        }
        if (patch.web_seed_max_request_bytes) |value| self.network.web_seed_max_request_bytes = value;
        if (patch.listen_port) |value| {
            if (value == 0) return error.InvalidPort;
            self.network.port_min = value;
        }
        if (patch.current_network_interface) |value| {
            if (std.mem.indexOfScalar(u8, value, 0) != null) return error.InvalidInterface;
            self.network.bind_device = if (value.len == 0) null else value;
        }
        if (patch.max_connec) |value| self.network.max_connections = switch (value) {
            -1 => std.math.maxInt(u32),
            1...(std.math.maxInt(u32) - 1) => @intCast(value),
            else => return error.InvalidConnectionLimit,
        };
        if (patch.save_path) |value| {
            if (!preferences.validPath(value)) return error.InvalidSavePath;
            self.storage.data_dir = value;
        }
        if (patch.temp_path) |value| {
            if (value.len != 0 and !preferences.validPath(value)) return error.InvalidTempPath;
            self.storage.temp_path = value;
        }
        if (patch.temp_path_enabled) |value| self.storage.temp_path_enabled = value;
        if (patch.encryption) |value| self.network.encryption = switch (value) {
            0 => "preferred",
            1 => "forced",
            2 => "disabled",
            else => return error.InvalidEncryptionMode,
        };
        try validateConfig(self.*);
    }

    /// One string is a list of one.
    fn stringList(alloc: std.mem.Allocator, value: toml.Value) ![]const []const u8 {
        const items: []const toml.Value = switch (value) {
            .string => &.{value},
            .array => |array| array.items,
            else => return error.InvalidValueType,
        };
        const list = try alloc.alloc([]const u8, items.len);
        for (list, items) |*text, item| text.* = switch (item) {
            .string => |s| s,
            else => return error.InvalidValueType,
        };
        return list;
    }

    /// Set a named field on a struct from a TOML Value, using type-directed
    /// dispatch. Handles the types of the fields of Daemon and Network.
    fn setField(comptime T: type, dest: *T, comptime name: []const u8, alloc: std.mem.Allocator, value: toml.Value) !void {
        const FieldType = @TypeOf(@field(dest.*, name));
        switch (@typeInfo(FieldType)) {
            .int => {
                switch (value) {
                    .integer => |x| @field(dest.*, name) = std.math.cast(FieldType, x) orelse return error.InvalidValueType,
                    else => return error.InvalidValueType,
                }
            },
            .float => {
                switch (value) {
                    .float => |x| @field(dest.*, name) = @floatCast(x),
                    .integer => |x| @field(dest.*, name) = @floatFromInt(x),
                    else => return error.InvalidValueType,
                }
            },
            .bool => {
                switch (value) {
                    .boolean => |b| @field(dest.*, name) = b,
                    else => return error.InvalidValueType,
                }
            },
            .pointer => |ptr_info| {
                if (FieldType == []const []const u8) {
                    if (value != .array) return error.InvalidValueType;
                    @field(dest.*, name) = try stringList(alloc, value);
                } else if (ptr_info.size == .slice and ptr_info.child == u8) {
                    switch (value) {
                        .string => |s| @field(dest.*, name) = s,
                        else => return error.InvalidValueType,
                    }
                } else {
                    return error.InvalidValueType;
                }
            },
            .optional => |opt_info| {
                if (opt_info.child == []const []const u8) {
                    @field(dest.*, name) = try stringList(alloc, value);
                } else switch (@typeInfo(opt_info.child)) {
                    .pointer => |ptr_info| {
                        if (ptr_info.size == .slice and ptr_info.child == u8) {
                            switch (value) {
                                .string => |s| @field(dest.*, name) = s,
                                else => return error.InvalidValueType,
                            }
                        } else {
                            return error.InvalidValueType;
                        }
                    },
                    else => return error.InvalidValueType,
                }
            },
            else => return error.InvalidValueType,
        }
    }

    pub const Performance = struct {
        hasher_threads: u32 = 4,
        /// Piece cache size in bytes. 0 = use default (64 MB).
        piece_cache_size: u64 = 0,
    };
};

/// Parsed config result. Holds ownership of the TOML parse tree so that
/// string slices in the Config struct remain valid for the program lifetime.
pub const LoadedConfig = struct {
    value: Config,
    /// Opaque handle to the TOML parse tree. Must NOT be deinit'd while
    /// Config string slices (data_dir, bind_device, etc.) are still in use.
    _parse_result: ?toml.Parsed(Config) = null,

    pub fn deinit(self: *LoadedConfig) void {
        if (self._parse_result) |r| {
            var copy = r;
            copy.deinit();
        }
    }
};

pub fn load(allocator: std.mem.Allocator, path: []const u8) !LoadedConfig {
    var parser = toml.Parser(Config).init(allocator);
    // The parser allocates `error_info` on a struct-mapping failure
    // (e.g. unknown field, type mismatch). That allocation lives on the
    // parser's allocator, not the parsed-tree arena, so it must be freed
    // even when `parseFile` itself returns an error.
    defer parser.deinit();
    const result = try parser.parseFile(std.Io.Threaded.global_single_threaded.io(), path);
    errdefer {
        var copy = result;
        copy.deinit();
    }
    try validateConfig(result.value);
    // Do NOT deinit result — the Config's string slices point into its memory.
    // Ownership transfers to the caller via LoadedConfig.
    return .{ .value = result.value, ._parse_result = result };
}

fn loadOptional(allocator: std.mem.Allocator, path: []const u8) !?LoadedConfig {
    return load(allocator, path) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

fn loadFromCandidates(
    allocator: std.mem.Allocator,
    paths: []const []const u8,
    xdg_config_home: ?[]const u8,
    home: ?[]const u8,
) !LoadedConfig {
    for (paths) |path| {
        if (try loadOptional(allocator, path)) |config| {
            return config;
        }
    }

    // Check $XDG_CONFIG_HOME/varuna/config.toml
    if (xdg_config_home) |xdg| {
        var buf: [1024]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "{s}/varuna/config.toml", .{xdg});
        if (try loadOptional(allocator, path)) |config| {
            return config;
        }
    }

    // Check ~/.config/varuna/config.toml
    if (home) |home_dir| {
        var buf: [1024]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "{s}/.config/varuna/config.toml", .{home_dir});
        if (try loadOptional(allocator, path)) |config| {
            return config;
        }
    }

    return .{ .value = Config{} };
}

pub fn loadDefault(allocator: std.mem.Allocator) !LoadedConfig {
    const paths = [_][]const u8{
        "varuna.toml",
        "/etc/varuna/config.toml",
    };
    return loadFromCandidates(
        allocator,
        &paths,
        posix.getenv("XDG_CONFIG_HOME"),
        posix.getenv("HOME"),
    );
}

pub fn validateConfig(config: Config) !void {
    _ = try config.logging.options();
    if (config.daemon.metrics_token) |token| {
        if (token.len != 64) return error.InvalidMetricsToken;
        for (token) |c| if (!std.ascii.isHex(c)) return error.InvalidMetricsToken;
    }
    _ = try parseRuntimeIoBackend(config.daemon.io_backend);
    _ = try parseEncryptionMode(config.network.encryption);
    if (try config.network.parse_proxy() == null) {
        if (!dns_mod.uses_cares and config.network.dns != .auto) return error.DnsModeUnsupported;
        if (config.network.dns == .varlink and config.network.bind_address != null) return error.VarlinkCannotBindAddress;
    }
    _ = config.network.resolveTransportDisposition();
    try @import("storage/path_confinement.zig").validateConfig(config.storage.allowed_roots, config.storage.data_dir orelse preferences.default_save_path, config.storage.temp_path);
    if (config.storage.temp_path.len != 0 and !preferences.validPath(config.storage.temp_path)) return error.InvalidTempPath;
    if (config.storage.temp_path_enabled and config.storage.temp_path.len == 0) return error.InvalidTempPath;
    if (config.network.utp_packet_pool_initial_bytes > config.network.utp_packet_pool_max_bytes) {
        return error.InvalidUtpPacketPoolBudget;
    }
    if (config.network.utp_target_delay_ms == 0 or
        config.network.utp_min_timeout_ms == 0 or
        config.network.utp_connect_timeout_ms == 0)
    {
        return error.InvalidUtpTimeout;
    }
    if (config.network.default_announce_interval == 0 or
        config.network.min_announce_interval == 0)
    {
        return error.InvalidAnnounceInterval;
    }
    if (config.network.dht_max_packets_per_second == 0 or
        config.network.dht_max_packets_per_second > dht_engine.highest_max_packets_per_second)
    {
        return error.InvalidDhtMaxPacketsPerSecond;
    }
}

/// Parse the encryption config string into an EncryptionMode enum.
pub fn parseEncryptionMode(value: []const u8) !mse.EncryptionMode {
    if (std.mem.eql(u8, value, "forced")) return .forced;
    if (std.mem.eql(u8, value, "preferred")) return .preferred;
    if (std.mem.eql(u8, value, "enabled")) return .enabled;
    if (std.mem.eql(u8, value, "disabled")) return .disabled;
    return error.InvalidEncryptionMode;
}

test "default config has sensible values" {
    const config = Config{};
    try std.testing.expectEqual(@as(u16, 6881), config.network.port_min);
    try std.testing.expectEqual(@as(u16, 6889), config.network.port_max);
    try std.testing.expectEqual(@as(u32, 50), config.network.max_peers);
    try std.testing.expectEqual(@as(u32, 500), config.network.max_connections);
    try std.testing.expectEqual(@as(u32, 100), config.network.max_peers_per_torrent);
    try std.testing.expectEqual(@as(u32, 50), config.network.max_half_open);
    try std.testing.expectEqual(@as(u32, 3000), config.network.peer_connect_timeout_ms);
    try std.testing.expectEqual(@as(u32, 1800), config.network.default_announce_interval);
    try std.testing.expectEqual(@as(u32, 300), config.network.min_announce_interval);
    try std.testing.expectEqual(@as(u32, 4), config.performance.hasher_threads);
    try std.testing.expectEqual(@as(?[]const u8, null), config.network.bind_device);
    try std.testing.expectEqual(@as(?[]const u8, null), config.network.bind_address);
    try std.testing.expectEqualStrings("auto", config.daemon.io_backend);
}

test "load missing file returns FileNotFound" {
    try std.testing.expectError(error.FileNotFound, load(std.testing.allocator, "nonexistent.toml"));
}

test "parseEncryptionMode recognizes all modes" {
    try std.testing.expectEqual(mse.EncryptionMode.forced, try parseEncryptionMode("forced"));
    try std.testing.expectEqual(mse.EncryptionMode.preferred, try parseEncryptionMode("preferred"));
    try std.testing.expectEqual(mse.EncryptionMode.enabled, try parseEncryptionMode("enabled"));
    try std.testing.expectEqual(mse.EncryptionMode.disabled, try parseEncryptionMode("disabled"));
    try std.testing.expectError(error.InvalidEncryptionMode, parseEncryptionMode("unknown"));
}

test "parseRuntimeIoBackend recognizes runtime backend names" {
    try std.testing.expectEqual(RuntimeIoBackend.auto, try parseRuntimeIoBackend("auto"));
    try std.testing.expectEqual(RuntimeIoBackend.io_uring, try parseRuntimeIoBackend("io_uring"));
    try std.testing.expectEqual(RuntimeIoBackend.io_uring, try parseRuntimeIoBackend("io-uring"));
    try std.testing.expectEqual(RuntimeIoBackend.epoll_posix, try parseRuntimeIoBackend("epoll_posix"));
    try std.testing.expectEqual(RuntimeIoBackend.epoll_posix, try parseRuntimeIoBackend("epoll+posix"));
    try std.testing.expectEqual(RuntimeIoBackend.epoll_mmap, try parseRuntimeIoBackend("epoll_mmap"));
    try std.testing.expectEqual(RuntimeIoBackend.kqueue_posix, try parseRuntimeIoBackend("kqueue_posix"));
    try std.testing.expectEqual(RuntimeIoBackend.kqueue_mmap, try parseRuntimeIoBackend("kqueue+mmap"));
    try std.testing.expectError(error.InvalidIoBackend, parseRuntimeIoBackend("select"));
}

test "parseByteSize accepts integer bytes and binary string suffixes" {
    try std.testing.expectEqual(@as(u64, 1234), try parseByteSizeToml(toml.Value{ .integer = 1234 }));
    try std.testing.expectEqual(@as(u64, 1024), try parseByteSizeToml(toml.Value{ .string = "1K" }));
    try std.testing.expectEqual(@as(u64, 1024), try parseByteSizeToml(toml.Value{ .string = "1KB" }));
    try std.testing.expectEqual(@as(u64, 1024), try parseByteSizeToml(toml.Value{ .string = "1KiB" }));
    try std.testing.expectEqual(@as(u64, 2 * 1024 * 1024), try parseByteSizeToml(toml.Value{ .string = "2MB" }));
    try std.testing.expectEqual(@as(u64, 3 * 1024 * 1024 * 1024), try parseByteSizeToml(toml.Value{ .string = "3GiB" }));
    try std.testing.expectEqual(@as(u64, 4 * 1024 * 1024 * 1024 * 1024), try parseByteSizeToml(toml.Value{ .string = "4TB" }));
    try std.testing.expectEqual(@as(u64, 5) * 1024 * 1024 * 1024 * 1024 * 1024 * 1024, try parseByteSizeToml(toml.Value{ .string = "5EiB" }));
}

test "parseByteSize rejects decimals negatives unknown suffixes and overflow" {
    try std.testing.expectError(error.InvalidByteSize, parseByteSizeToml(toml.Value{ .string = "1.5MiB" }));
    try std.testing.expectError(error.InvalidByteSize, parseByteSizeToml(toml.Value{ .string = "-1MiB" }));
    try std.testing.expectError(error.InvalidByteSize, parseByteSizeToml(toml.Value{ .string = "1ZB" }));
    try std.testing.expectError(error.InvalidByteSize, parseByteSizeToml(toml.Value{ .string = "1bytes" }));
    try std.testing.expectError(error.Overflow, parseByteSizeToml(toml.Value{ .string = "16EiB" }));
    try std.testing.expectError(error.InvalidByteSize, parseByteSizeToml(toml.Value{ .integer = -1 }));
}

test "network config parses uTP packet pool byte-size fields" {
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(.{
        .sub_path = "utp-pool.toml",
        .data =
        \\[network]
        \\utp_packet_pool_initial_bytes = "1MiB"
        \\utp_packet_pool_max_bytes = 2097152
        \\
        ,
    });

    var path_buf: [fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath("utp-pool.toml", &path_buf);
    var loaded = try load(std.testing.allocator, path);
    defer loaded.deinit();

    try std.testing.expectEqual(@as(u64, 1024 * 1024), loaded.value.network.utp_packet_pool_initial_bytes);
    try std.testing.expectEqual(@as(u64, 2 * 1024 * 1024), loaded.value.network.utp_packet_pool_max_bytes);
}

fn loadText(text: []const u8) !LoadedConfig {
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "varuna.toml", .data = text });
    var path_buf: [fs.max_path_bytes]u8 = undefined;
    return load(std.testing.allocator, try tmp.dir.realpath("varuna.toml", &path_buf));
}

test "allowed roots validate configured and restored storage preferences" {
    var loaded = try loadText(
        \\[storage]
        \\allowed_roots = ["/movies", "/ssd"]
        \\download_dir = "/movies"
        \\temp_dir = "/ssd/tmp"
    );
    defer loaded.deinit();
    try std.testing.expectEqualStrings("/ssd", loaded.value.storage.allowed_roots[1]);
    try std.testing.expectEqualStrings("/movies", loaded.value.storage.data_dir.?);
    try std.testing.expectEqualStrings("/ssd/tmp", loaded.value.storage.temp_path);
    var cfg = loaded.value;
    try std.testing.expectError(error.PathOutsideAllowedRoots, cfg.applySavedPreferences(.{ .temp_path = "/outside" }));
    cfg = loaded.value;
    try std.testing.expectError(error.PathOutsideAllowedRoots, cfg.applySavedPreferences(.{ .save_path = "/outside" }));
    try std.testing.expectError(error.PathOutsideAllowedRoots, loadText(
        \\[storage]
        \\allowed_roots = ["/movies"]
        \\data_dir = "/movies_evil"
    ));
    try std.testing.expectError(error.PathOutsideAllowedRoots, loadText(
        \\[storage]
        \\allowed_roots = ["/movies"]
    ));
    var empty = try loadText(
        \\[storage]
        \\allowed_roots = []
        \\data_dir = "/anywhere"
    );
    defer empty.deinit();
    try empty.value.applySavedPreferences(.{ .save_path = "/elsewhere" });
}

test "saved preferences override only their fields and preserve TOML provenance" {
    var loaded = try loadText(
        \\[daemon]
        \\queueing_enabled = false
        \\max_active_downloads = 17
        \\[storage]
        \\data_dir = "/downloads"
        \\[network]
        \\port_min = 4242
        \\ul_limit = 999
        \\transport = "tcp_only"
    );
    defer loaded.deinit();
    const sources = loaded.value.configuredPreferences();
    try std.testing.expect(sources.contains(.queueing_enabled));
    try std.testing.expect(sources.contains(.save_path));
    try std.testing.expect(sources.contains(.listen_port));
    try std.testing.expect(sources.contains(.up_limit));
    try std.testing.expect(sources.contains(.incoming_tcp));
    try std.testing.expect(!sources.contains(.encryption));
    try loaded.value.applySavedPreferences(.{
        .listen_port = 1234,
        .up_limit = 0,
        .save_path = "/new",
        .queueing_enabled = true,
        .temp_path = "/scratch",
        .temp_path_enabled = true,
        .transport_disposition = 15,
    });
    try std.testing.expectEqual(1234, loaded.value.network.port_min);
    try std.testing.expectEqual(0, loaded.value.network.ul_limit);
    try std.testing.expectEqualStrings("/new", loaded.value.storage.data_dir.?);
    try std.testing.expectEqualStrings("/scratch", loaded.value.storage.temp_path);
    try std.testing.expect(loaded.value.storage.temp_path_enabled);
    try std.testing.expect(loaded.value.daemon.queueing_enabled);
    try std.testing.expectEqual(17, loaded.value.daemon.max_active_downloads);
    try std.testing.expectEqual(15, loaded.value.network.resolveTransportDisposition().toBitfield());
    try std.testing.expectEqualDeep(sources, loaded.value.configuredPreferences());
}

test "the WebAPI settings take one string or a list" {
    const Case = struct { text: []const u8, api_bind: ?[]const []const u8 = null, api_device: ?[]const []const u8 = null, host: []const u8 };
    for ([_]Case{
        .{ .text = "", .host = "127.0.0.1" },
        .{ .text = "api_bind = \"0.0.0.0\"", .api_bind = &.{"0.0.0.0"}, .host = "127.0.0.1" },
        .{ .text = "api_bind = [\"10.0.0.1\", \"::1\"]", .api_bind = &.{ "10.0.0.1", "::1" }, .host = "::1" },
        .{ .text = "api_bind = \"::\"", .api_bind = &.{"::"}, .host = "::1" },
        .{ .text = "api_bind = [\"10.0.0.1\"]\napi_device = \"eth1\"", .api_bind = &.{"10.0.0.1"}, .api_device = &.{"eth1"}, .host = "10.0.0.1" },
        .{ .text = "api_device = [\"lo\", \"eth1\"]", .api_device = &.{ "lo", "eth1" }, .host = "127.0.0.1" },
        .{ .text = "api_bind = []", .api_bind = &.{}, .host = "127.0.0.1" },
    }) |case| {
        var buf: [256]u8 = undefined;
        var loaded = try loadText(try std.fmt.bufPrint(&buf, "[daemon]\n{s}\nmax_ratio = 2\n", .{case.text}));
        defer loaded.deinit();
        const daemon = &loaded.value.daemon;
        errdefer printReport("{s}\n", .{case.text});
        try std.testing.expectEqualDeep(case.api_bind, daemon.api_bind);
        try std.testing.expectEqualDeep(case.api_device, daemon.api_device);
        try std.testing.expectEqualStrings(case.host, daemon.apiHost());
        try std.testing.expectEqual(2, daemon.max_ratio);
        try std.testing.expectEqual(8080, daemon.api_port);
    }
    for ([_][]const u8{ "api_bind = 5", "api_device = [\"lo\", 5]", "api_bind = true" }) |text| {
        var buf: [256]u8 = undefined;
        if (loadText(try std.fmt.bufPrint(&buf, "[daemon]\n{s}\n", .{text}))) |loaded| {
            var copy = loaded;
            copy.deinit();
            return error.TestExpectedError;
        } else |_| {}
    }
}

test "loadDefault stops on malformed config in current directory" {
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    var cwd = try fs.cwd().openDir(".", .{});
    defer cwd.close();

    try tmp.dir.writeFile(.{
        .sub_path = "varuna.toml",
        .data = "[daemon]\napi_port = \"not-a-number\"\n",
    });
    try tmp.dir.setAsCwd();
    defer cwd.setAsCwd() catch unreachable;

    if (loadDefault(std.testing.allocator)) |_| {
        return error.TestExpectedError;
    } else |_| {}
}

test "loadDefault returns defaults when no config is discovered" {
    const loaded = try loadFromCandidates(std.testing.allocator, &.{}, null, null);
    defer {
        var copy = loaded;
        copy.deinit();
    }

    try std.testing.expectEqual(@as(u16, 8080), loaded.value.daemon.api_port);
    try std.testing.expectEqualSlices(u8, "preferred", loaded.value.network.encryption);
}

test "load rejects invalid encryption mode" {
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    var cwd = try fs.cwd().openDir(".", .{});
    defer cwd.close();

    try tmp.dir.writeFile(.{
        .sub_path = "invalid-encryption.toml",
        .data = "[network]\nencryption = \"bad-mode\"\n",
    });
    try tmp.dir.setAsCwd();
    defer cwd.setAsCwd() catch unreachable;

    try std.testing.expectError(
        error.InvalidEncryptionMode,
        load(std.testing.allocator, "invalid-encryption.toml"),
    );
}

test "network DNS mode selects the resolver at startup and rejects unsafe combinations" {
    try std.testing.expectError(error.InvalidDnsMode, loadText("[network]\ndns = \"other\"\n"));
    if (!dns_mod.uses_cares) {
        try std.testing.expectError(error.DnsModeUnsupported, loadText("[network]\ndns = \"c_ares\"\n"));
        return;
    }
    for (std.enums.values(dns_mod.Mode)) |mode| {
        var buf: [128]u8 = undefined;
        var loaded = try loadText(try std.fmt.bufPrint(&buf, "[network]\ndns = \"{t}\"\nbind_device = \"wg0\"\n", .{mode}));
        defer loaded.deinit();
        try std.testing.expectEqual(mode, loaded.value.network.dns);
    }
    try std.testing.expectError(error.VarlinkCannotBindAddress, loadText("[network]\ndns = \"varlink\"\nbind_address = \"10.8.0.2\"\n"));
}

test "network port and port_min are aliases that must agree" {
    for ([_][]const u8{ "port = 49152", "port_min = 49152", "port = 49152\nport_min = 49152" }) |fields| {
        var buffer: [128]u8 = undefined;
        const input = try std.fmt.bufPrint(&buffer, "[network]\n{s}\n", .{fields});
        var loaded = try loadText(input);
        defer loaded.deinit();
        try std.testing.expectEqual(49152, loaded.value.network.port_min);
        try std.testing.expect(loaded.value.configuredPreferences().contains(.listen_port));
    }
    try std.testing.expectError(error.ConflictingPeerListenPorts, loadText("[network]\nport = 49152\nport_min = 49153\n"));
}

test "default encryption config is preferred" {
    const config = Config{};
    try std.testing.expectEqualSlices(u8, "preferred", config.network.encryption);
}

test "default share ratio limits are disabled" {
    const config = Config{};
    try std.testing.expect(!config.daemon.max_ratio_enabled);
    try std.testing.expect(config.daemon.max_ratio == -1.0);
    try std.testing.expectEqual(@as(u8, 0), config.daemon.max_ratio_act);
    try std.testing.expect(!config.daemon.max_seeding_time_enabled);
    try std.testing.expectEqual(@as(i64, -1), config.daemon.max_seeding_time);
    try std.testing.expect(!config.daemon.max_inactive_seeding_time_enabled);
    try std.testing.expectEqual(@as(i64, -1), config.daemon.max_inactive_seeding_time);
}

test "inactive seeding limits load from TOML and saved preferences" {
    var loaded = try loadText("[daemon]\nmax_inactive_seeding_time_enabled = true\nmax_inactive_seeding_time = 30\nmax_ratio_act = 3\n");
    defer loaded.deinit();
    try std.testing.expect(loaded.value.daemon.max_inactive_seeding_time_enabled);
    try std.testing.expectEqual(@as(i64, 30), loaded.value.daemon.max_inactive_seeding_time);
    try std.testing.expectEqual(@as(u8, 3), loaded.value.daemon.max_ratio_act);
    try std.testing.expect(loaded.value.configuredPreferences().contains(.max_inactive_seeding_time_enabled));
    try std.testing.expect(loaded.value.configuredPreferences().contains(.max_inactive_seeding_time));

    try loaded.value.applySavedPreferences(.{
        .max_inactive_seeding_time_enabled = false,
        .max_inactive_seeding_time = -1,
        .max_ratio_act = 2,
    });
    try std.testing.expect(!loaded.value.daemon.max_inactive_seeding_time_enabled);
    try std.testing.expectEqual(@as(i64, -1), loaded.value.daemon.max_inactive_seeding_time);
    try std.testing.expectEqual(@as(u8, 2), loaded.value.daemon.max_ratio_act);

    try loaded.value.applySavedPreferences(.{ .max_ratio_act = 9 });
    try std.testing.expectEqual(@as(u8, 0), loaded.value.daemon.max_ratio_act);
}

test "default enable_utp is true" {
    const config = Config{};
    try std.testing.expect(config.network.enable_utp);
}

test "default transport disposition is tcp_and_utp" {
    const config = Config{};
    const disp = config.network.resolveTransportDisposition();
    try std.testing.expect(disp.outgoing_tcp);
    try std.testing.expect(disp.outgoing_utp);
    try std.testing.expect(disp.incoming_tcp);
    try std.testing.expect(disp.incoming_utp);
}

test "enable_utp false resolves to tcp_only disposition" {
    var net = Config.Network{};
    net.enable_utp = false;
    const disp = net.resolveTransportDisposition();
    try std.testing.expect(disp.outgoing_tcp);
    try std.testing.expect(!disp.outgoing_utp);
    try std.testing.expect(disp.incoming_tcp);
    try std.testing.expect(!disp.incoming_utp);
}

test "transport disposition overrides enable_utp" {
    var net = Config.Network{};
    net.enable_utp = false; // would normally mean tcp_only
    net.transport = TransportDisposition.utp_only; // but transport takes precedence
    const disp = net.resolveTransportDisposition();
    try std.testing.expect(!disp.outgoing_tcp);
    try std.testing.expect(disp.outgoing_utp);
    try std.testing.expect(!disp.incoming_tcp);
    try std.testing.expect(disp.incoming_utp);
}

test "TransportDisposition parsePreset recognizes all presets" {
    const all = try TransportDisposition.parsePreset("all");
    try std.testing.expect(all.outgoing_tcp and all.outgoing_utp);
    try std.testing.expect(all.incoming_tcp and all.incoming_utp);

    const tcp_and_utp = try TransportDisposition.parsePreset("tcp_and_utp");
    try std.testing.expect(tcp_and_utp.outgoing_tcp and tcp_and_utp.outgoing_utp);
    try std.testing.expect(tcp_and_utp.incoming_tcp and tcp_and_utp.incoming_utp);

    const tcp_only = try TransportDisposition.parsePreset("tcp_only");
    try std.testing.expect(tcp_only.outgoing_tcp and !tcp_only.outgoing_utp);
    try std.testing.expect(tcp_only.incoming_tcp and !tcp_only.incoming_utp);

    const utp_only = try TransportDisposition.parsePreset("utp_only");
    try std.testing.expect(!utp_only.outgoing_tcp and utp_only.outgoing_utp);
    try std.testing.expect(!utp_only.incoming_tcp and utp_only.incoming_utp);

    try std.testing.expectError(error.InvalidTransportPreset, TransportDisposition.parsePreset("invalid"));
}

test "TransportDisposition parseFlag recognizes individual flags" {
    const tcp_in = try TransportDisposition.parseFlag("tcp_inbound");
    try std.testing.expect(!tcp_in.outgoing_tcp and !tcp_in.outgoing_utp);
    try std.testing.expect(tcp_in.incoming_tcp and !tcp_in.incoming_utp);

    const tcp_out = try TransportDisposition.parseFlag("tcp_outbound");
    try std.testing.expect(tcp_out.outgoing_tcp and !tcp_out.outgoing_utp);
    try std.testing.expect(!tcp_out.incoming_tcp and !tcp_out.incoming_utp);

    const utp_in = try TransportDisposition.parseFlag("utp_inbound");
    try std.testing.expect(!utp_in.outgoing_tcp and !utp_in.outgoing_utp);
    try std.testing.expect(!utp_in.incoming_tcp and utp_in.incoming_utp);

    const utp_out = try TransportDisposition.parseFlag("utp_outbound");
    try std.testing.expect(!utp_out.outgoing_tcp and utp_out.outgoing_utp);
    try std.testing.expect(!utp_out.incoming_tcp and !utp_out.incoming_utp);

    try std.testing.expectError(error.InvalidTransportFlag, TransportDisposition.parseFlag("bogus"));
}

test "TransportDisposition parseFlags combines multiple flags" {
    // All four flags = same as tcp_and_utp
    const all = try TransportDisposition.parseFlags(&.{ "tcp_inbound", "tcp_outbound", "utp_inbound", "utp_outbound" });
    try std.testing.expect(all.outgoing_tcp and all.outgoing_utp);
    try std.testing.expect(all.incoming_tcp and all.incoming_utp);

    // TCP only via flags
    const tcp = try TransportDisposition.parseFlags(&.{ "tcp_inbound", "tcp_outbound" });
    try std.testing.expect(tcp.outgoing_tcp and !tcp.outgoing_utp);
    try std.testing.expect(tcp.incoming_tcp and !tcp.incoming_utp);

    // Asymmetric: TCP inbound + uTP outbound
    const asym = try TransportDisposition.parseFlags(&.{ "tcp_inbound", "utp_outbound" });
    try std.testing.expect(!asym.outgoing_tcp and asym.outgoing_utp);
    try std.testing.expect(asym.incoming_tcp and !asym.incoming_utp);

    // Single flag
    const single = try TransportDisposition.parseFlags(&.{"tcp_outbound"});
    try std.testing.expect(single.outgoing_tcp and !single.outgoing_utp);
    try std.testing.expect(!single.incoming_tcp and !single.incoming_utp);

    // Invalid flag in list
    try std.testing.expectError(error.InvalidTransportFlag, TransportDisposition.parseFlags(&.{ "tcp_inbound", "bad" }));
}

test "TransportDisposition bitfield round-trip" {
    const disp = TransportDisposition.tcp_and_utp;
    try std.testing.expectEqual(@as(u8, 15), disp.toBitfield());
    const rt = TransportDisposition.fromBitfield(15);
    try std.testing.expect(rt.outgoing_tcp and rt.outgoing_utp);
    try std.testing.expect(rt.incoming_tcp and rt.incoming_utp);

    try std.testing.expectEqual(@as(u8, 5), TransportDisposition.tcp_only.toBitfield());
    try std.testing.expectEqual(@as(u8, 10), TransportDisposition.utp_only.toBitfield());
}

test "TransportDisposition fromEnableUtp mapping" {
    const enabled = TransportDisposition.fromEnableUtp(true);
    try std.testing.expect(enabled.outgoing_tcp and enabled.outgoing_utp);
    try std.testing.expect(enabled.incoming_tcp and enabled.incoming_utp);

    const disabled = TransportDisposition.fromEnableUtp(false);
    try std.testing.expect(disabled.outgoing_tcp and !disabled.outgoing_utp);
    try std.testing.expect(disabled.incoming_tcp and !disabled.incoming_utp);
}

test "TransportDisposition toEnableUtp" {
    try std.testing.expect(TransportDisposition.tcp_and_utp.toEnableUtp());
    try std.testing.expect(!TransportDisposition.tcp_only.toEnableUtp());
    try std.testing.expect(TransportDisposition.utp_only.toEnableUtp());
}

test "TransportDisposition canConnectOutbound and canAcceptInbound" {
    try std.testing.expect(TransportDisposition.tcp_and_utp.canConnectOutbound());
    try std.testing.expect(TransportDisposition.tcp_and_utp.canAcceptInbound());
    try std.testing.expect(TransportDisposition.tcp_only.canConnectOutbound());
    try std.testing.expect(TransportDisposition.tcp_only.canAcceptInbound());

    // No transports at all
    const none: TransportDisposition = .{
        .outgoing_tcp = false,
        .outgoing_utp = false,
        .incoming_tcp = false,
        .incoming_utp = false,
    };
    try std.testing.expect(!none.canConnectOutbound());
    try std.testing.expect(!none.canAcceptInbound());
}

test "load rejects invalid transport preset" {
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    var cwd = try fs.cwd().openDir(".", .{});
    defer cwd.close();

    try tmp.dir.writeFile(.{
        .sub_path = "bad-transport.toml",
        .data = "[network]\ntransport = \"bad-mode\"\n",
    });
    try tmp.dir.setAsCwd();
    defer cwd.setAsCwd() catch unreachable;

    try std.testing.expectError(
        error.InvalidTransportPreset,
        load(std.testing.allocator, "bad-transport.toml"),
    );
}

test "load accepts transport as string preset" {
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    var cwd = try fs.cwd().openDir(".", .{});
    defer cwd.close();

    try tmp.dir.writeFile(.{
        .sub_path = "tcp-only.toml",
        .data = "[network]\ntransport = \"tcp_only\"\n",
    });
    try tmp.dir.setAsCwd();
    defer cwd.setAsCwd() catch unreachable;

    var loaded = try load(std.testing.allocator, "tcp-only.toml");
    defer loaded.deinit();
    const disp = loaded.value.network.resolveTransportDisposition();
    try std.testing.expect(disp.outgoing_tcp);
    try std.testing.expect(!disp.outgoing_utp);
    try std.testing.expect(disp.incoming_tcp);
    try std.testing.expect(!disp.incoming_utp);
}

test "load accepts transport as all preset" {
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    var cwd = try fs.cwd().openDir(".", .{});
    defer cwd.close();

    try tmp.dir.writeFile(.{
        .sub_path = "all-transport.toml",
        .data = "[network]\ntransport = \"all\"\n",
    });
    try tmp.dir.setAsCwd();
    defer cwd.setAsCwd() catch unreachable;

    var loaded = try load(std.testing.allocator, "all-transport.toml");
    defer loaded.deinit();
    const disp = loaded.value.network.resolveTransportDisposition();
    try std.testing.expect(disp.outgoing_tcp);
    try std.testing.expect(disp.outgoing_utp);
    try std.testing.expect(disp.incoming_tcp);
    try std.testing.expect(disp.incoming_utp);
}

test "load accepts transport as array of flags" {
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    var cwd = try fs.cwd().openDir(".", .{});
    defer cwd.close();

    try tmp.dir.writeFile(.{
        .sub_path = "transport-array.toml",
        .data = "[network]\ntransport = [\"tcp_inbound\", \"tcp_outbound\", \"utp_inbound\", \"utp_outbound\"]\n",
    });
    try tmp.dir.setAsCwd();
    defer cwd.setAsCwd() catch unreachable;

    var loaded = try load(std.testing.allocator, "transport-array.toml");
    defer loaded.deinit();
    const disp = loaded.value.network.resolveTransportDisposition();
    try std.testing.expect(disp.outgoing_tcp);
    try std.testing.expect(disp.outgoing_utp);
    try std.testing.expect(disp.incoming_tcp);
    try std.testing.expect(disp.incoming_utp);
}

test "load accepts asymmetric transport array" {
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    var cwd = try fs.cwd().openDir(".", .{});
    defer cwd.close();

    try tmp.dir.writeFile(.{
        .sub_path = "asym-transport.toml",
        .data = "[network]\ntransport = [\"tcp_inbound\", \"utp_outbound\"]\n",
    });
    try tmp.dir.setAsCwd();
    defer cwd.setAsCwd() catch unreachable;

    var loaded = try load(std.testing.allocator, "asym-transport.toml");
    defer loaded.deinit();
    const disp = loaded.value.network.resolveTransportDisposition();
    try std.testing.expect(!disp.outgoing_tcp);
    try std.testing.expect(disp.outgoing_utp);
    try std.testing.expect(disp.incoming_tcp);
    try std.testing.expect(!disp.incoming_utp);
}

test "load rejects invalid transport flag in array" {
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    var cwd = try fs.cwd().openDir(".", .{});
    defer cwd.close();

    try tmp.dir.writeFile(.{
        .sub_path = "bad-flag.toml",
        .data = "[network]\ntransport = [\"tcp_inbound\", \"bad_flag\"]\n",
    });
    try tmp.dir.setAsCwd();
    defer cwd.setAsCwd() catch unreachable;

    try std.testing.expectError(
        error.InvalidTransportFlag,
        load(std.testing.allocator, "bad-flag.toml"),
    );
}

test "load transport array with other network fields" {
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    var cwd = try fs.cwd().openDir(".", .{});
    defer cwd.close();

    try tmp.dir.writeFile(.{
        .sub_path = "full-network.toml",
        .data =
        \\[network]
        \\transport = ["tcp_inbound", "tcp_outbound"]
        \\port_min = 7000
        \\port_max = 7100
        \\max_peers = 200
        \\peer_connect_timeout_ms = 1250
        \\default_announce_interval = 2400
        \\min_announce_interval = 600
        \\encryption = "forced"
        \\dht = false
        \\dht_max_packets_per_second = 50
        \\
        ,
    });
    try tmp.dir.setAsCwd();
    defer cwd.setAsCwd() catch unreachable;

    var loaded = try load(std.testing.allocator, "full-network.toml");
    defer loaded.deinit();
    const net = loaded.value.network;
    const disp = net.resolveTransportDisposition();
    try std.testing.expect(disp.outgoing_tcp and !disp.outgoing_utp);
    try std.testing.expect(disp.incoming_tcp and !disp.incoming_utp);
    try std.testing.expectEqual(@as(u16, 7000), net.port_min);
    try std.testing.expectEqual(@as(u16, 7100), net.port_max);
    try std.testing.expectEqual(@as(u32, 200), net.max_peers);
    try std.testing.expectEqual(@as(u32, 1250), net.peer_connect_timeout_ms);
    try std.testing.expectEqual(@as(u32, 2400), net.default_announce_interval);
    try std.testing.expectEqual(@as(u32, 600), net.min_announce_interval);
    try std.testing.expectEqualSlices(u8, "forced", net.encryption);
    try std.testing.expect(!net.dht);
    try std.testing.expectEqual(50, net.dht_max_packets_per_second);
}

test "senseless DHT speeds are refused" {
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try fs.cwd().openDir(".", .{});
    defer cwd.close();
    try tmp.dir.setAsCwd();
    defer cwd.setAsCwd() catch unreachable;
    for ([_][]const u8{ "0", "2001", "-1", "5000000000" }, 0..) |value, i| {
        var buf: [100]u8 = undefined;
        try tmp.dir.writeFile(.{
            .sub_path = "speed.toml",
            .data = try std.fmt.bufPrint(&buf, "[network]\ndht_max_packets_per_second = {s}\n", .{value}),
        });
        const wanted = if (i < 2) error.InvalidDhtMaxPacketsPerSecond else error.InvalidValueType;
        try std.testing.expectError(wanted, load(std.testing.allocator, "speed.toml"));
    }
    try validateConfig(.{ .network = .{ .dht_max_packets_per_second = 1 } });
    try validateConfig(.{ .network = .{ .dht_max_packets_per_second = 2000 } });
}

test "proxy config requires a literal endpoint and complete credentials" {
    var config = try loadText("[network]\nproxy = \"socks5h://[::1]:1080\"\nproxy_username = \"user\"\nproxy_password = \"pass\"\n");
    defer config.deinit();
    const proxy = (try config.value.network.parse_proxy()).?;
    try std.testing.expectEqual(.socks5, proxy.mode);
    try std.testing.expectEqual(1080, proxy.endpoint.getPort());
    try std.testing.expectEqualStrings("user", proxy.username.?);

    try std.testing.expectError(error.InvalidProxyEndpoint, loadText("[network]\nproxy = \"socks5://proxy.test:1080\"\n"));
    try std.testing.expectError(error.InvalidProxyEndpoint, loadText("[network]\nproxy = \"socks5://127.0.0.1\"\n"));
    try std.testing.expectError(error.InvalidProxyCredentials, loadText("[network]\nproxy = \"socks5://127.0.0.1:1080\"\nproxy_password = \"pass\"\n"));
}

test "structured logging config selects levels, encoding and at least one destination" {
    var loaded = try loadText(
        \\[logging]
        \\format = "json"
        \\level = "error"
        \\console = false
        \\file = "/tmp/varuna.log"
    );
    defer loaded.deinit();
    const cfg = loaded.value.logging;
    try std.testing.expect(!cfg.console);
    try std.testing.expectEqualStrings("/tmp/varuna.log", cfg.file.?);
    try std.testing.expectEqual(logging.Format.json, (try cfg.options()).format);
    try std.testing.expectEqual(logging.Level.@"error", (try cfg.options()).level);
    try std.testing.expectError(error.InvalidLogLevel, loadText("[logging]\nlevel = \"noise\""));
    try std.testing.expectError(error.InvalidLogFormat, loadText("[logging]\nformat = \"plain\""));
    try std.testing.expectError(error.InvalidLogPath, loadText("[logging]\nfile = \"\""));
    try std.testing.expectError(error.NoLogSink, loadText("[logging]\nconsole = false"));
}

test "structured logging journal mode is optional and works as the only destination" {
    const testing = std.testing;
    try testing.expectEqual(logging.Journal.off, (try (Config.Logging{}).options()).journal);
    try testing.expectError(error.InvalidLogJournal, loadText("[logging]\njournal = \"unknown\""));
    if (@import("builtin").os.tag != .linux) return;
    try testing.expectError(error.InvalidJournalSocket, loadText("[logging]\njournal = \"native\"\njournal_socket = \"relative\""));
    var loaded = try loadText("[logging]\nconsole = false\njournal = \"native\"");
    defer loaded.deinit();
    const cfg = loaded.value.logging;
    try testing.expectEqualStrings("/run/systemd/journal/socket", cfg.journal_socket);
    try testing.expectEqual(logging.Journal.native, (try cfg.options()).journal);
}

test "runtime metrics require a complete hexadecimal token if configured" {
    try std.testing.expect((Config{}).daemon.metrics_token == null);
    for ([_][]const u8{ "", "abc", &@as([64]u8, @splat('z')), &@as([65]u8, @splat('a')) }) |token| {
        try std.testing.expectError(error.InvalidMetricsToken, validateConfig(.{ .daemon = .{ .metrics_token = token } }));
    }
    const good = "abababababababababababababababababababababababababababababababab";
    var cfg = try loadText("[daemon]\nmetrics_token = \"" ++ good ++ "\"\n");
    defer cfg.deinit();
    try std.testing.expectEqualStrings(good, cfg.value.daemon.metrics_token.?);
}
