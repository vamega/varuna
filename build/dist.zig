const std = @import("std");

const Target = enum {
    @"x86_64-linux-musl",
    @"aarch64-linux-musl",
    @"x86_64-macos",
    @"aarch64-macos",
};

const programs = [_][]const u8{ "varuna", "varuna-ctl", "varuna-tui", "varuna-tools" };

pub fn add(b: *std.Build) void {
    const selected = b.option(Target, "dist-target", "Build only this distribution target (default: all)");
    const step = b.step("dist", "Build distributable binaries and ZIP archives under zig-out/dist");
    for (std.enums.values(Target)) |target| {
        if (selected) |choice| if (target != choice) continue;
        const name = @tagName(target);
        const build = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "install", "build-tui", "-Ddist-build", "-Dtui=client" });
        build.addArgs(&.{ "-j1", "-Doptimize=ReleaseSafe", "-Dcpu=baseline", b.fmt("-Dtarget={s}", .{name}), "--prefix" });
        build.setCwd(b.path("."));
        // Let the nested build check its own source dependencies every time.
        build.has_side_effects = true;
        // A Linux dev shell's library paths belong to the build host.
        build.removeEnvironmentVariable("NIX_CFLAGS_COMPILE");
        build.removeEnvironmentVariable("NIX_CFLAGS_LINK");
        build.removeEnvironmentVariable("NIX_LDFLAGS");
        const output = build.addOutputDirectoryArg2(name, .{ .make_absolute = true });

        const zip = b.addSystemCommand(&.{ "zip", "-q", "-j", "-X" });
        const archive_name = b.fmt("varuna-{s}.zip", .{name});
        const archive = zip.addOutputFileArg2(archive_name, .{});
        for (programs) |program| {
            const source = output.path(b, b.pathJoin(&.{ "bin", program }));
            zip.addFileArg2(source, .{});
            const dest = b.pathJoin(&.{ "dist", name, "bin", program });
            step.dependOn(&b.addInstallFileWithDir(source, .prefix, dest).step);
        }
        step.dependOn(&b.addInstallFileWithDir(archive, .prefix, b.pathJoin(&.{ "dist", archive_name })).step);
    }
}
