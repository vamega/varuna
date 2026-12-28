const std = @import("std");

/// What to do when a torrent reaches a share limit. `.default` uses the
/// global `max_ratio_act` setting.
pub const ShareLimitAction = enum(u8) {
    default = 0,
    stop = 1,
    remove = 2,
    remove_with_content = 3,
    enable_super_seeding = 4,

    /// qBittorrent's string names for the per-torrent action. Unknown names
    /// fall back to the global default, as qBittorrent's `toEnum` does.
    pub fn parse(text: []const u8) ShareLimitAction {
        if (std.mem.eql(u8, text, "Stop")) return .stop;
        if (std.mem.eql(u8, text, "Remove")) return .remove;
        if (std.mem.eql(u8, text, "RemoveWithContent")) return .remove_with_content;
        if (std.mem.eql(u8, text, "EnableSuperSeeding")) return .enable_super_seeding;
        return .default;
    }

    /// qBittorrent's exact WebAPI enum name.
    pub fn webapiName(self: ShareLimitAction) []const u8 {
        return switch (self) {
            .default => "Default",
            .stop => "Stop",
            .remove => "Remove",
            .remove_with_content => "RemoveWithContent",
            .enable_super_seeding => "EnableSuperSeeding",
        };
    }

    /// The global `max_ratio_act` code of qBittorrent 5.
    pub fn fromGlobal(code: u8) ShareLimitAction {
        return switch (code) {
            0 => .stop,
            1 => .remove,
            2 => .enable_super_seeding,
            3 => .remove_with_content,
            else => .stop,
        };
    }
};

test "share limit actions parse qBittorrent names and global codes" {
    try std.testing.expectEqual(ShareLimitAction.default, ShareLimitAction.parse("Default"));
    try std.testing.expectEqual(ShareLimitAction.stop, ShareLimitAction.parse("Stop"));
    try std.testing.expectEqual(ShareLimitAction.remove, ShareLimitAction.parse("Remove"));
    try std.testing.expectEqual(ShareLimitAction.remove_with_content, ShareLimitAction.parse("RemoveWithContent"));
    try std.testing.expectEqual(ShareLimitAction.enable_super_seeding, ShareLimitAction.parse("EnableSuperSeeding"));
    try std.testing.expectEqual(ShareLimitAction.default, ShareLimitAction.parse("Bogus"));
    try std.testing.expectEqual(ShareLimitAction.stop, ShareLimitAction.fromGlobal(0));
    try std.testing.expectEqual(ShareLimitAction.remove, ShareLimitAction.fromGlobal(1));
    try std.testing.expectEqual(ShareLimitAction.enable_super_seeding, ShareLimitAction.fromGlobal(2));
    try std.testing.expectEqual(ShareLimitAction.remove_with_content, ShareLimitAction.fromGlobal(3));
    try std.testing.expectEqual(ShareLimitAction.stop, ShareLimitAction.fromGlobal(9));
    try std.testing.expectEqualStrings("Default", ShareLimitAction.default.webapiName());
    try std.testing.expectEqualStrings("Stop", ShareLimitAction.stop.webapiName());
    try std.testing.expectEqualStrings("Remove", ShareLimitAction.remove.webapiName());
    try std.testing.expectEqualStrings("RemoveWithContent", ShareLimitAction.remove_with_content.webapiName());
    try std.testing.expectEqualStrings("EnableSuperSeeding", ShareLimitAction.enable_super_seeding.webapiName());
}
