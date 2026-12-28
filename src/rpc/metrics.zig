//! Prometheus text 0.0.4. Read on the event-loop thread. All names, help
//! and label values are compile-time strings. Never visit a session or peer.
const std = @import("std");
const builtin = @import("builtin");
const server = @import("server.zig");
const backend = @import("../io/backend.zig");
const RealHasher = @import("../io/hasher.zig").RealHasher;
const Memory = @import("../io/process_memory.zig").Sample;
const Writer = std.Io.Writer;
const Error = Writer.Error;

pub const content_type = "text/plain; version=0.0.4; charset=utf-8";
const capacity = 24 * 1024;
const Kind = enum { gauge, counter };

pub const StartTime = struct {
    unix_seconds: i64,
    monotonic_ms: i64,

    pub fn init(clock: @import("../runtime/clock.zig").Clock) StartTime {
        return .{ .unix_seconds = clock.now(), .monotonic_ms = clock.monotonicMs() };
    }
};

pub fn response(allocator: std.mem.Allocator, manager: anytype, started_at: ?StartTime, memory: ?Memory) server.Response {
    const el = manager.shared_event_loop orelse return .{ .status = 503, .body = "Metrics unavailable" };
    // One reservation inside the normal request slab. Never send a partial
    // scrape, even on a new build that outgrows this bound.
    const storage = allocator.alloc(u8, capacity) catch return .{ .status = 500 };
    var w = Writer.fixed(storage);
    write(&w, el, manager.count(), started_at, memory) catch {
        allocator.free(storage);
        return .{ .status = 500 };
    };
    return .{
        .body = w.buffered(),
        .owned_body = storage,
        .content_type = content_type,
        .extra_headers = "Cache-Control: no-store\r\n",
    };
}

fn header(w: *Writer, comptime name: []const u8, comptime kind: Kind, comptime help: []const u8) Error!void {
    try w.writeAll("# HELP varuna_" ++ name ++ " " ++ help ++ "\n# TYPE varuna_" ++ name ++ " " ++ @tagName(kind) ++ "\n");
}

fn metric(w: *Writer, comptime name: []const u8, comptime kind: Kind, comptime help: []const u8, value: u64) Error!void {
    try header(w, name, kind, help);
    try w.print("varuna_" ++ name ++ " {d}\n", .{value});
}

/// The field names of the literal supply the entire label vocabulary.
fn group(w: *Writer, comptime name: []const u8, comptime kind: Kind, comptime help: []const u8, comptime label: []const u8, values: anytype) Error!void {
    try header(w, name, kind, help);
    inline for (@typeInfo(@TypeOf(values)).@"struct".field_names) |field| {
        try w.print("varuna_" ++ name ++ "{{" ++ label ++ "=\"" ++ field ++ "\"}} {d}\n", .{@field(values, field)});
    }
}

fn cpu(w: *Writer, comptime name: []const u8, comptime help: []const u8, usage: std.os.linux.rusage) Error!void {
    try header(w, name, .counter, help);
    const micros: u64 = @intCast(usage.utime.usec + usage.stime.usec);
    const seconds: u64 = @intCast(usage.utime.sec + usage.stime.sec);
    try w.print("varuna_" ++ name ++ " {d}.{d:0>6}\n", .{ seconds + micros / 1_000_000, micros % 1_000_000 });
}

fn process(w: *Writer) Error!void {
    const linux = std.os.linux;
    var usage: linux.rusage = undefined;
    if (linux.getrusage(linux.rusage.SELF, &usage) == 0) {
        try cpu(w, "process_cpu_seconds_total", "User and system CPU time for all daemon threads.", usage);
        try metric(w, "process_peak_resident_memory_bytes", .gauge, "Highest resident set size since process start.", @as(u64, @intCast(usage.maxrss)) * 1024);
        try metric(w, "process_major_page_faults_total", .counter, "Page faults requiring IO.", @intCast(usage.majflt));
        try metric(w, "process_involuntary_context_switches_total", .counter, "Involuntary context switches across all threads.", @intCast(usage.nivcsw));
    }
    if (linux.getrusage(linux.rusage.THREAD, &usage) == 0)
        try cpu(w, "event_loop_cpu_seconds_total", "CPU time of the thread serving the event loop, included in process CPU.", usage);
}

fn write(w: *Writer, el: anytype, sessions: usize, started_at: ?StartTime, memory: ?Memory) Error!void {
    if (comptime builtin.os.tag == .linux and @TypeOf(el.io) != backend.SimBackend) try process(w);
    try metric(w, "process_memory_sample_available", .gauge, "One if the current Linux resident memory estimate is available.", @intFromBool(memory != null));
    if (memory) |sample| {
        try metric(w, "process_resident_memory_bytes", .gauge, "Approximate current resident set from procfs.", sample.resident);
        try group(w, "process_resident_by_type_bytes", .gauge, "Approximate breakdown of the same resident set.", "type", .{ .anonymous = sample.anonymous, .file = sample.file, .shared = sample.shared });
        try header(w, "process_memory_sample_age_seconds", .gauge, "Time since the start of the shared memory probe.");
        try w.print("varuna_process_memory_sample_age_seconds 0.{d:0>3}\n", .{sample.age_ms});
    }
    if (started_at) |start| {
        if (start.unix_seconds >= 0) try metric(w, "start_time_seconds", .gauge, "Unix time when the daemon initialized the WebAPI.", @intCast(start.unix_seconds));
        const elapsed: u64 = @intCast(@max(0, el.clock.monotonicMs() - start.monotonic_ms));
        try header(w, "uptime_seconds", .gauge, "Elapsed time since WebAPI initialization on the monotonic clock.");
        try w.print("varuna_uptime_seconds {d}.{d:0>3}\n", .{ elapsed / 1000, elapsed % 1000 });
    }
    try metric(w, "torrents", .gauge, "Torrent sessions in the daemon, including stopped sessions.", sessions);
    try metric(w, "peer_slots_used", .gauge, "Peer slots in use.", el.peer_count);
    try metric(w, "peer_connections_limit", .gauge, "Configured global peer connection limit.", el.max_connections);
    try metric(w, "peer_connections_half_open", .gauge, "Outgoing connections being established.", el.half_open_count);
    try metric(w, "payload_received_bytes_total", .counter, "Payload accounted from peers and web seeds.", el.payload_received);
    try metric(w, "payload_submitted_bytes_total", .counter, "Upload payload submitted for sending, before acknowledgement.", el.payload_submitted);

    try transferMemory(w, el);
    try sends(w, el);
    try diskAndHasher(w, el);
    if (el.api_server) |api| try webApi(w, api);
    if (el.log_output) |out| try logs(w, out.stats());
}

fn transferMemory(w: *Writer, el: anytype) Error!void {
    const budget = el.download_budget;
    const down = &el.download_pool;
    try group(w, "download_bytes", .gauge, "Active download budget charges by stage, including web reservations.", "stage", .{
        .assembling = budget.assembling,
        .hashing = budget.hashing,
        .writing = budget.writing,
        .web_reserved = budget.web_reserved,
    });
    try metric(w, "download_limit_bytes", .gauge, "Soft admission limit for download payloads.", budget.limit);
    try group(w, "admission_deferrals_total", .counter, "Work deferred at admission checks. Retries count again.", "reason", .{
        .prefetch = budget.prefetch_deferrals,
        .downstream = budget.downstream_deferrals,
        .verification = budget.verify_deferrals,
        .upload = el.piece_buffer_pool.deferrals,
    });
    try metric(w, "download_cache_hits_total", .counter, "Piece requests reusing an idle payload.", down.payload_hits);
    try metric(w, "download_cache_misses_total", .counter, "Piece requests without an idle payload, including uncached sizes.", down.payload_misses);
    try metric(w, "download_cache_discards_total", .counter, "Cacheable payloads freed because the byte or slot limit was reached.", down.payload_discards);
    try metric(w, "download_cache_slots_used", .gauge, "Idle download payloads.", down.payload_count);
    try metric(w, "download_cache_slots_limit", .gauge, "Maximum idle payload count.", down.payloads.len);
    try metric(w, "download_cache_limit_bytes", .gauge, "Maximum idle download payload storage.", @TypeOf(down.*).payload_limit);

    const up = &el.piece_buffer_pool;
    try group(w, "upload_buffer_bytes", .gauge, "Live upload buffers including class rounding.", "storage", .{ .mapped = up.mapped_bytes, .heap = up.live_bytes - up.mapped_bytes });
    try metric(w, "upload_buffer_peak_bytes", .gauge, "Peak live upload buffer storage.", up.peak_bytes);
    try metric(w, "upload_limit_bytes", .gauge, "Soft admission limit for live upload buffers.", up.live_limit);
    try metric(w, "upload_mapping_bytes", .gauge, "Piece cache mapping size including unused space.", if (el.huge_page_cache) |cache| cache.capacity else 0);
    try metric(w, "upload_mapping_misses_total", .counter, "Requests falling through the configured mapping to heap storage or reuse.", up.map_misses);
    try metric(w, "upload_heap_allocations_total", .counter, "New heap buffers for uploads.", up.heap_allocations);
    try metric(w, "upload_cache_limit_bytes", .gauge, "Maximum idle upload heap buffer storage.", @TypeOf(up.*).retained_heap_limit);

    const msg = &el.message_buffers;
    try group(w, "cache_retained_bytes", .gauge, "Idle storage kept for reuse, excluding pool metadata.", "pool", .{
        .download = down.retained_bytes,
        .upload = up.retained_heap_bytes,
        .vectored_send = el.vectored_send_pool.retained_bytes,
        .control = msg.controls.retainedBytes(),
        .block = msg.blocks.retainedBytes(),
        .pair = msg.pairs.retainedBytes(),
        .triple = msg.triples.retainedBytes(),
        .disk_op = el.disk_ops.retainedBytes(),
        .file_request = el.data_files.requests.retainedBytes(),
    });
    const pools = .{ .control = &msg.controls, .block = &msg.blocks, .pair = &msg.pairs, .triple = &msg.triples, .disk_op = &el.disk_ops, .file_request = &el.data_files.requests };
    inline for (.{ "allocations", "discards" }, .{ "New allocations with no idle entry.", "Entries freed at the idle count limit." }) |field, help| {
        const name = "cache_" ++ field ++ "_total";
        try header(w, name, .counter, help);
        inline for (@typeInfo(@TypeOf(pools)).@"struct".field_names) |pool| {
            try w.print("varuna_" ++ name ++ "{{pool=\"" ++ pool ++ "\"}} {d}\n", .{@field(@field(pools, pool), field)});
        }
    }
}

fn sends(w: *Writer, el: anytype) Error!void {
    const pending = &el.pending_send_pool;
    const small = &el.small_send_pool;
    try group(w, "send_slots_used", .gauge, "Claimed send slots.", "pool", .{ .pending = pending.in_use, .small = small.in_use });
    try group(w, "send_slots_capacity", .gauge, "Preallocated send slots.", "pool", .{ .pending = pending.storage.len, .small = small.storage.len / @TypeOf(el.*).small_send_capacity });
    try group(w, "send_slots_peak", .gauge, "Peak claimed send slots.", "pool", .{ .pending = pending.peak, .small = small.peak });
    try group(w, "send_pool_exhaustions_total", .counter, "Failed slot claims. Small sends can fall back to the heap.", "pool", .{ .pending = pending.exhausted, .small = small.exhausted });
    try group(w, "send_pool_bytes", .gauge, "Preallocated send storage, excluding indexes and external payloads.", "pool", .{ .pending = std.mem.sliceAsBytes(pending.storage).len, .small = small.storage.len });

    const packets = el.packetStats();
    try group(w, "utp_packet_used_bytes", .gauge, "Occupied packet slots by class in the current listener.", "class", .{ .small = packets.small_used_bytes, .mtu = packets.mtu_used_bytes });
    try group(w, "utp_packet_capacity_bytes", .gauge, "Allocated packet slab storage by class.", "class", .{ .small = packets.small_capacity_bytes, .mtu = packets.mtu_capacity_bytes });
    try metric(w, "utp_packet_limit_bytes", .gauge, "Configured packet slab limit per listener.", el.utp_settings.packet_pool_max_bytes);
    try metric(w, "utp_packet_peak_bytes", .gauge, "Largest occupied packet storage of any one listener.", packets.peak_bytes);
    try metric(w, "utp_packet_growths_total", .counter, "Successful on-demand packet pool expansions.", packets.growth_count);
    try metric(w, "utp_packet_growth_failures_total", .counter, "Failed on-demand packet pool expansions.", packets.growth_failures);
    try metric(w, "utp_packet_allocation_failures_total", .counter, "Unserved packet slot requests, including growth failures.", packets.allocation_failures);
}

fn diskAndHasher(w: *Writer, el: anytype) Error!void {
    const files = &el.data_files;
    try metric(w, "data_file_slots_used", .gauge, "Data file handles including opens and closes in progress.", files.count);
    try metric(w, "data_file_slots_limit", .gauge, "Data file handle budget.", files.limit);
    try metric(w, "data_file_slots_peak", .gauge, "Peak number of occupied data file slots.", files.peak);
    try metric(w, "data_file_hits_total", .counter, "Pins served from ready handles.", files.hits);
    try metric(w, "data_file_opens_total", .counter, "Submitted data file opens.", files.opens);
    try metric(w, "data_file_evictions_total", .counter, "File handle evictions excluding retirement.", files.evictions);
    try metric(w, "pending_piece_reads", .gauge, "Pending seed piece reads.", el.pending_reads.items.len);
    try metric(w, "pending_piece_writes", .gauge, "Pending piece writes.", el.pending_writes.count());
    try metric(w, "recheck_bytes", .gauge, "Recheck bytes in flight through reading and hashing.", el.recheck_budget.bytes);
    try metric(w, "recheck_peak_bytes", .gauge, "Peak bytes charged to rechecks.", el.recheck_budget.peak_bytes);
    try metric(w, "recheck_limit_bytes", .gauge, "Soft recheck byte budget.", el.recheck_budget.max_bytes);
    try metric(w, "recheck_reads", .gauge, "Recheck reads charged to the budget.", el.recheck_budget.reads);
    try metric(w, "recheck_reads_limit", .gauge, "Soft recheck read budget.", el.recheck_budget.max_reads);
    if (el.hasher) |h| if (h.realInner()) |real| {
        try metric(w, "hash_workers", .gauge, "Piece verification worker threads.", real.threadCount());
        try metric(w, "hash_jobs", .gauge, "Piece verifications submitted but not yet collected.", real.outstanding);
        try metric(w, "hash_jobs_capacity", .gauge, "Result slots for piece verification.", RealHasher.capacity);
    };
}

fn webApi(w: *Writer, api: anytype) Error!void {
    var clients: usize = 0;
    var reserved: usize = 0;
    var spills: u64 = 0;
    var refused: u64 = 0;
    for (&api.clients) |*client| {
        if (client.occupied()) clients += 1;
        if (client.request_arena) |*arena| {
            reserved += arena.slabCapacity();
            spills +|= arena.spills;
            refused +|= arena.refused;
        }
    }
    try metric(w, "api_clients", .gauge, "Occupied WebAPI slots, including this scrape.", clients);
    try metric(w, "api_slab_bytes", .gauge, "Reserved WebAPI request slabs.", reserved);
    try metric(w, "api_spill_bytes", .gauge, "WebAPI arena storage currently charged outside the slabs.", server.spill_limit - api.spill_available);
    try metric(w, "api_spill_limit_bytes", .gauge, "Shared WebAPI spill budget.", server.spill_limit);
    try metric(w, "api_spills_total", .counter, "WebAPI arena allocations outside the slabs.", spills);
    try metric(w, "api_refusals_total", .counter, "WebAPI allocations refused by request or shared spill limits.", refused);
}

fn logs(w: *Writer, stats: @import("../io/log_output.zig").Stats) Error!void {
    inline for (.{ "queue_depth", "dropped", "write_failures" }, .{ "log_queue_records", "log_dropped_total", "log_write_failures_total" }, .{ Kind.gauge, Kind.counter, Kind.counter }, .{ "Queued log records.", "Undelivered log records.", "Log write failures." }) |field, name, kind, help| {
        try header(w, name, kind, help);
        inline for (.{ "console", "file", "journal" }) |dest| {
            if (@field(stats, dest)) |sink| try w.print("varuna_" ++ name ++ "{{destination=\"" ++ dest ++ "\"}} {d}\n", .{@field(sink, field)});
        }
    }
}
