//! Event loop accounting. Limits control admission, never completion.
const std = @import("std");

pub const DownloadBudget = struct {
    assembling: usize = 0,
    prefetch_deferrals: u64 = 0,
    downstream_deferrals: u64 = 0,
    verify_deferrals: u64 = 0,
    hashing: usize = 0,
    writing: usize = 0,
    web_reserved: usize = 0,

    // At the soft limit, stop speculative work. Existing partial pieces
    // must remain resumable even if all their original peers have gone.
    limit: usize = 128 << 20,

    pub fn downstream(self: DownloadBudget) usize {
        return self.hashing + self.writing;
    }

    pub fn canPrefetch(self: DownloadBudget, size: usize) bool {
        return size <= self.limit -| (self.assembling + self.downstream() + self.web_reserved);
    }

    pub fn webRoom(self: DownloadBudget) usize {
        // A multi-piece run can temporarily coexist with every piece copy.
        // An isolated oversized piece must still be able to make progress.
        const held = self.downstream() + self.web_reserved;
        return if (held == 0) @max(1, self.limit / 2) else (self.limit -| held) / 2;
    }
};

test "download budget holds back speculative work through hashing and writes" {
    var budget: DownloadBudget = .{ .limit = 64, .assembling = 32 };
    try std.testing.expect(budget.canPrefetch(32));
    try std.testing.expect(!budget.canPrefetch(33));
    budget.hashing = 24;
    try std.testing.expect(!budget.canPrefetch(9));
    budget.hashing = 0;
    budget.writing = 24;
    try std.testing.expect(!budget.canPrefetch(9));
    budget.web_reserved = 40;
    try std.testing.expectEqual(0, budget.webRoom());
    budget.writing = 0;
    try std.testing.expectEqual(12, budget.webRoom());
}
