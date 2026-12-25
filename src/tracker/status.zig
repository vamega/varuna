const std = @import("std");
const ScrapeResult = @import("scrape.zig").ScrapeResult;

/// The latest results for one configured tracker URL. A hybrid announces both
/// hashes, but its two peer lists and counts must not be added together.
pub const TrackerStatus = struct {
    announce: Operation = .{},
    announce_counts: Counts = .{},
    scrape: Operation = .{},
    scrape_counts: ?ScrapeResult = null,
    tried_in_pass: u64 = 0,

    pub const Counts = struct {
        peers: ?u32 = null,
        seeds: ?u32 = null,
        leeches: ?u32 = null,
    };

    pub fn deinit(self: *TrackerStatus, allocator: std.mem.Allocator) void {
        self.announce.deinit(allocator);
        self.scrape.deinit(allocator);
    }
};

pub const Operation = struct {
    /// Local queue time, which can precede actual network activity.
    last_attempt: ?i64 = null,
    last_success: ?i64 = null,
    last_failure: ?i64 = null,
    consecutive_failures: u32 = 0,
    /// Owned, bounded copies of tracker text.
    last_failure_message: []const u8 = "",
    warning: []const u8 = "",
    pending: usize = 0,
    answered: bool = false,

    pub const State = enum(u8) { waiting = 1, working = 2, updating = 3, failed = 4 };

    pub fn state(self: Operation) State {
        if (self.pending > 0) return .updating;
        if (self.consecutive_failures > 0) return .failed;
        if (self.last_success != null) return .working;
        return .waiting;
    }

    pub fn message(self: Operation) []const u8 {
        if (self.consecutive_failures > 0) return self.last_failure_message;
        return self.warning;
    }

    pub fn start(self: *Operation, now: i64) void {
        if (self.pending == 0) self.answered = false;
        self.pending += 1;
        self.last_attempt = now;
    }

    pub fn cancel(self: *Operation) void {
        self.pending -= 1;
    }

    pub fn succeed(self: *Operation, allocator: std.mem.Allocator, now: i64, warning: []const u8) void {
        self.pending -= 1;
        self.answered = true;
        self.last_success = now;
        self.consecutive_failures = 0;
        replaceMessage(&self.warning, allocator, warning);
    }

    pub fn fail(self: *Operation, allocator: std.mem.Allocator, now: i64, detail: []const u8) void {
        self.pending -= 1;
        self.recordFailure(allocator, now, detail);
        if (self.pending == 0 and !self.answered) self.consecutive_failures +|= 1;
    }

    pub fn submitFailed(self: *Operation, allocator: std.mem.Allocator, now: i64, detail: []const u8) void {
        self.recordFailure(allocator, now, detail);
        if (self.pending != 0) return;
        self.consecutive_failures +|= 1;
    }

    fn recordFailure(self: *Operation, allocator: std.mem.Allocator, now: i64, detail: []const u8) void {
        self.last_failure = now;
        replaceMessage(&self.last_failure_message, allocator, detail);
    }

    fn deinit(self: *Operation, allocator: std.mem.Allocator) void {
        allocator.free(self.last_failure_message);
        allocator.free(self.warning);
    }

    fn replaceMessage(target: *[]const u8, allocator: std.mem.Allocator, detail: []const u8) void {
        allocator.free(target.*);
        // Keep hostile or unusually large tracker replies out of long-lived state.
        // The WebAPI text writer handles the UTF-8 boundary and invalid bytes.
        target.* = allocator.dupe(u8, detail[0..@min(detail.len, 512)]) catch "";
    }
};
