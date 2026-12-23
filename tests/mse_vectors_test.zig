//! MSE handshakes recorded from libtorrent 2.1.3 on loopback. A script written from
//! the specification played the other side, with `private_key`. Varuna must read them.

const std = @import("std");
const varuna = @import("varuna");
const mse = varuna.crypto.mse;
const Random = varuna.runtime.Random;

pub const info_hash = unhex("513cf2bba9fdb9e1da7d94a8e78d152f627b0361");
pub const private_key = @as([76]u8, @splat(0)) ++ unhex("9a0ef9d838c55ab610ca14f673aa7e318a61092f");
/// All that libtorrent sent when it dialed: its key, 30 bytes of padding and the
/// request, with its BitTorrent handshake as the initial payload.
pub const dialed = unhex("951c2738834d8f5aa4b4a806b8aa811f0fc975be403de80994486247ea0f53be5126aee0ca9a2d39c67c4a6749728952" ++
    "712d929e1d6ea27b6475c78574d631209a7d2293785c94b00b507f5639cef4aec24723c27c469878f956ef2b1ed5eaff" ++
    "49a3ad2b3d456292e210ad74c5e159d1d8fe52ac433756b518ecbef11b94ef7485ffc7f0ef1dafe9b552b6137a32573a" ++
    "b6f9ebedc459d168a63fd3517d61b5706c6ebf1401e1f477137f3e863945bae99f3a90530b62bdffdd65779837b231bb" ++
    "b18721c8680179b1ebbad0ea5f400a8db8c08a5e7d1de1d13120f2697bb8ccc99e8186c44e4445e98b7116e345c9d059" ++
    "07c38b674a3838412bdd1ba5295da24db41e8f4cf10f591780d0e27a0ce8b792a377");
pub const dialed_pad_len = 30;
pub const dialed_handshake = "\x13BitTorrent protocol" ++ unhex("0000000000100005") ++ info_hash ++ "-LT2130-FdY.qVvuFA))";
/// All that libtorrent answered when it was dialed: its key, padding, its choice
/// and its encrypted BitTorrent handshake.
pub const answered = unhex("9f92c4e3b0b355616d5b77991a4d4c846b6647ba16a3a53d4d5c7442f2d9426921ff2f4203d7cf953037fa543e3b2654" ++
    "cc865829fd2d311aa08ee6e7ae78c63200e535be977ce266c2759bff7715caeb3c18fe8ff71851e40a9433741a15bfa0" ++
    "12002cf995141d28cc2f858a0fe01a5d0290db85c38bd39b90737f60fda2508ec9bd8f32888bc61b436c236ecb4b83ba" ++
    "8eecfd559c06e0178ddaca67362f99ca8f312ba6392bb4e238a224dc530adb800893b9f3af9706bbcc2b93e7569b5296" ++
    "af72e33defcc812fbafbfafc28cd3e317e0f5ac1447bebb878d97e3d0f5ff392caf6");
pub const answered_handshake = "\x13BitTorrent protocol" ++ unhex("0000000000100005") ++ info_hash ++ "-LT2130-GZlik_4f.NKs";

fn unhex(comptime hex: []const u8) [hex.len / 2]u8 {
    @setEvalBranchQuota(20_000);
    var bytes: [hex.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, hex) catch unreachable;
    return bytes;
}

/// Gives the handshake the bytes it asks for until it wants something else.
fn feedStream(handshake: anytype, first: mse.MseAction, stream: *[]const u8) !mse.MseAction {
    var action = first;
    while (action == .recv) {
        const n = @min(action.recv.len, stream.len);
        if (n == 0) return error.HandshakeWaitsForMore;
        @memcpy(action.recv[0..n], stream.*[0..n]);
        stream.* = stream.*[n..];
        action = handshake.feedRecv(n);
    }
    return action;
}

test "accepts a handshake recorded from libtorrent, whatever the padding" {
    var rng = Random.simRandom(1);
    var keyed = mse.MseResponderHandshake.init(&rng, &.{info_hash}, .forced);
    keyed.private_key = private_key;
    var stream: []const u8 = &dialed;
    try std.testing.expect(try feedStream(&keyed, keyed.start(), &stream) == .send);

    // The padding is not encrypted, so it may have any length. That moves the rest
    // relative to the chunks in which we read.
    const no_padding: [mse.max_pad_len]u8 = @splat(0);
    for (0..mse.max_pad_len + 1) |pad_len| {
        const rest = try std.mem.concat(std.testing.allocator, u8, &.{
            no_padding[0..pad_len], stream[dialed_pad_len..],
        });
        defer std.testing.allocator.free(rest);
        var hs = keyed;
        var unread: []const u8 = rest;
        try std.testing.expect(try feedStream(&hs, hs.feedSend(), &unread) == .send);
        try std.testing.expectEqual(@as(usize, 0), unread.len);
        try std.testing.expectEqualStrings(dialed_handshake, hs.initialPayload());
        try std.testing.expect(hs.feedSend() == .complete);
        try std.testing.expect(hs.result().isEncrypted());
    }
}

test "understands the answer recorded from libtorrent" {
    var rng = Random.simRandom(1);
    var hs = mse.MseInitiatorHandshake.init(&rng, info_hash, .forced);
    hs.private_key = private_key;
    var stream: []const u8 = &answered;
    try std.testing.expect(try feedStream(&hs, hs.feedSend(), &stream) == .send);
    try std.testing.expect(try feedStream(&hs, hs.feedSend(), &stream) == .complete);
    var handshake: [68]u8 = stream[0..68].*;
    var crypto = hs.result();
    crypto.decryptBuf(&handshake);
    try std.testing.expectEqualStrings(answered_handshake, &handshake);
}
