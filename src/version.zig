//! Canonical Varuna version and identity strings.
//!
//! `build.zig.zon` is the single source of truth. `build.zig` passes its
//! `.version` field to the `build_options` module, and every identity below is
//! derived from it at compile time. Do not hardcode a version elsewhere.

const std = @import("std");
const build_options = @import("build_options");

/// Canonical semantic version string, for example `"0.1.0"`.
pub const string: []const u8 = build_options.version;

const Parsed = struct {
    major: u16,
    minor: u16,
    patch: u16,
};

fn parseVersion(comptime text: []const u8) Parsed {
    var parts = std.mem.splitScalar(u8, text, '.');
    const major_text = parts.next() orelse @compileError("version must be major.minor.patch");
    const minor_text = parts.next() orelse @compileError("version must be major.minor.patch");
    const patch_text = parts.next() orelse @compileError("version must be major.minor.patch");
    if (parts.next() != null) @compileError("version must have exactly three components: major.minor.patch");
    return .{
        .major = parseComponent(major_text),
        .minor = parseComponent(minor_text),
        .patch = parseComponent(patch_text),
    };
}

fn parseComponent(comptime text: []const u8) u16 {
    if (text.len == 0) @compileError("version component must not be empty");
    for (text) |c| {
        if (!std.ascii.isDigit(c)) @compileError("version components must be decimal digits");
    }
    return std.fmt.parseInt(u16, text, 10) catch @compileError("version component is too large");
}

const parsed = parseVersion(string);

pub const major: u16 = parsed.major;
pub const minor: u16 = parsed.minor;
pub const patch: u16 = parsed.patch;

/// HTTP `User-Agent` sent by the daemon, tracker announces, web-seed requests
/// and clients (`Varuna/0.1.0`).
pub const user_agent: []const u8 = std.fmt.comptimePrint("Varuna/{s}", .{string});

/// BEP 10 extension handshake `v` client string (`Varuna 0.1.0`).
pub const bep10_client: []const u8 = std.fmt.comptimePrint("Varuna {s}", .{string});

const prefix_value = formatPeerIdPrefix(major, minor, patch);

/// Azureus-style 8-byte peer ID prefix (`-VR0100-` for `0.1.0`).
///
/// The three version components occupy one byte each, followed by the `0`
/// build placeholder and the closing dash. Components use the standard BEP 20
/// / Azureus single-character encoding: `0`-`9` for 0-9 and `A`-`Z` for 10-35.
/// A component outside 0-35 fails compilation.
pub const peer_id_prefix: *const [8]u8 = &prefix_value;

/// Format an Azureus-style Varuna prefix: `-VR` + major + minor + patch + `0-`.
pub fn formatPeerIdPrefix(
    comptime major_: u16,
    comptime minor_: u16,
    comptime patch_: u16,
) [8]u8 {
    return .{
        '-',
        'V',
        'R',
        encodePeerIdDigit(major_),
        encodePeerIdDigit(minor_),
        encodePeerIdDigit(patch_),
        '0',
        '-',
    };
}

fn encodePeerIdDigit(comptime value: u16) u8 {
    if (value <= 9) return '0' + @as(u8, @intCast(value));
    if (value < 36) return 'A' + @as(u8, @intCast(value - 10));
    @compileError("version component does not fit in one Azureus/BEP 20 base-36 digit (0-9, A-Z)");
}

test "canonical version identity is 0.1.0" {
    try std.testing.expectEqualStrings("0.1.0", string);
    try std.testing.expectEqual(@as(u16, 0), major);
    try std.testing.expectEqual(@as(u16, 1), minor);
    try std.testing.expectEqual(@as(u16, 0), patch);
    try std.testing.expectEqualStrings("Varuna/0.1.0", user_agent);
    try std.testing.expectEqualStrings("Varuna 0.1.0", bep10_client);
    try std.testing.expectEqualStrings("-VR0100-", peer_id_prefix);
}

test "formatPeerIdPrefix encodes Azureus base-36 version digits" {
    const p010 = formatPeerIdPrefix(0, 1, 0);
    try std.testing.expectEqualStrings("-VR0100-", &p010);

    const p123 = formatPeerIdPrefix(1, 2, 3);
    try std.testing.expectEqualStrings("-VR1230-", &p123);

    const p0102 = formatPeerIdPrefix(0, 10, 2);
    try std.testing.expectEqualStrings("-VR0A20-", &p0102);

    const p0359 = formatPeerIdPrefix(0, 35, 9);
    try std.testing.expectEqualStrings("-VR0Z90-", &p0359);
}
