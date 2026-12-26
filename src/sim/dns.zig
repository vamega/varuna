//! Small authoritative test fixture. Echo the actual question and transaction
//! ID from c-ares. Strip EDNS and answer only A, with a 60-second TTL.
const std = @import("std");

pub const Reply = union(enum) { address: [4]u8, truncated, nx_domain, failure };

pub fn answer(out: []u8, request: []const u8, reply: Reply) ![]u8 {
    var end: usize = 12;
    while (end < request.len and request[end] != 0) end += 1 + @as(usize, request[end]);
    end += 5;
    if (end > request.len or end > out.len) return error.InvalidQuestion;
    const has_answer = reply == .address and std.mem.readInt(u16, request[end - 4 ..][0..2], .big) == 1;
    @memcpy(out[0..end], request[0..end]);
    std.mem.writeInt(u16, out[2..4], switch (reply) {
        .address => 0x8180,
        .truncated => 0x8380,
        .nx_domain => 0x8183,
        .failure => 0x8182,
    }, .big);
    std.mem.writeInt(u16, out[6..8], @intFromBool(has_answer), .big);
    @memset(out[8..12], 0);
    if (has_answer) {
        const record = [_]u8{ 0xc0, 12, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4 } ++ reply.address;
        if (end + record.len > out.len) return error.InvalidQuestion;
        @memcpy(out[end..][0..record.len], &record);
        end += record.len;
    }
    return out[0..end];
}
