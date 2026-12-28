//! Content-keyed prebuilt static C library cache for Mise / non-Nix builds.
//!
//! Run `zig build prebuild-deps` (or `mise run deps`) once per machine/toolchain
//! to compile the pinned vendored C/C++ libraries (`vendor/boringssl`,
//! `vendor/c-ares`, simulator `sim_cares`, and `llhttp`) into a shared cache
//! directory keyed by Zig version, target, optimize mode, and pinned manifest
//! contents. Subsequent native debug builds in any worktree link those `.a`
//! archives directly instead of recompiling C/C++ per worktree.
//!
//! Release, cross, and `-Ddist-build` builds ignore prebuilt caches and always
//! compile from the pinned sources.
const std = @import("std");
const builtin = @import("builtin");
const boringssl = @import("boringssl.zig");
const cares = @import("cares.zig");

pub const Archive = struct {
    lib_paths: []const []const u8,
    include_paths: []const []const u8,
    needs_libcpp: bool = false,
    needs_pthread: bool = false,

    pub fn link(self: Archive, mod: *std.Build.Module) void {
        if (self.needs_libcpp) mod.link_libcpp = true;
        for (self.include_paths) |inc| mod.addIncludePath(.{ .cwd_relative = inc });
        for (self.lib_paths) |lib| mod.addObjectFile(.{ .cwd_relative = lib });
        if (self.needs_pthread) mod.linkSystemLibrary("pthread", .{});
    }
};

pub const Cache = struct {
    /// Selected `<root>/<key>` directory when a root is configured (even if not
    /// populated yet, so `prebuild-deps` knows where to write).
    dir: ?[]const u8 = null,
    /// Explicit `-Dprebuilt-deps=...` option value, forwarded by `prebuild-deps`.
    cli_root: ?[]const u8 = null,
    /// True when invoked via the nested `-Dprebuild-deps-internal=true` build.
    internal: bool = false,
    /// True when `<dir>/.complete` exists and native debug builds may reuse it.
    ready: bool = false,
    boringssl: ?Archive = null,
    cares: ?Archive = null,
    sim_cares: ?Archive = null,
    llhttp: ?Archive = null,
};

pub fn resolve(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    dist_build: bool,
) Cache {
    const cli_root = b.option(
        []const u8,
        "prebuilt-deps",
        "Directory holding content-keyed prebuilt static C libraries (set by $VARUNA_PREBUILT_DEPS in native debug builds; populate with `zig build prebuild-deps`)",
    );
    const allow_env = !dist_build and optimize == .debug and target.query.isNative();
    if (cli_root == null and allow_env) b.graph.poisonCache();
    const raw_root = cli_root orelse (if (allow_env) b.graph.environ_map.get("VARUNA_PREBUILT_DEPS") else null);
    const root = expandTilde(b, raw_root orelse defaultCacheRoot(b) orelse return .{ .cli_root = cli_root });
    // Only reuse cached archives automatically when explicitly configured via
    // `-Dprebuilt-deps` or `$VARUNA_PREBUILT_DEPS`, and never for dist/release/cross.
    const internal = b.option(bool, "prebuild-deps-internal", "Internal flag set by the prebuild-deps step") orelse false;
    const auto_use = !dist_build and (cli_root != null or (allow_env and raw_root != null));
    if (!auto_use and !internal) return .{ .dir = root, .cli_root = cli_root, .internal = false, .ready = false };

    const key = computeKey(b, target, optimize);
    const dir = b.pathJoin(&.{ root, key });
    if (!auto_use) return .{ .dir = dir, .cli_root = cli_root, .internal = internal, .ready = false };

    const marker = b.pathJoin(&.{ dir, ".complete" });
    if (!pathExists(b.graph.io, marker)) return .{ .dir = dir, .cli_root = cli_root, .internal = internal, .ready = false };

    const lib_dir = b.pathJoin(&.{ dir, "lib" });
    const inc_dir = b.pathJoin(&.{ dir, "include" });

    var result: Cache = .{ .dir = dir, .cli_root = cli_root, .internal = internal, .ready = true };

    const bssl_ssl = b.pathJoin(&.{ lib_dir, "libboringssl-ssl.a" });
    const bssl_crypto = b.pathJoin(&.{ lib_dir, "libboringssl-crypto.a" });
    const bssl_bcm = b.pathJoin(&.{ lib_dir, "libboringssl-bcm.a" });
    const bssl_inc = b.pathJoin(&.{ inc_dir, "boringssl" });
    if (pathExists(b.graph.io, bssl_ssl) and pathExists(b.graph.io, bssl_crypto) and pathExists(b.graph.io, bssl_bcm) and pathExists(b.graph.io, bssl_inc)) {
        // Static archive order: ssl -> crypto -> bcm.
        result.boringssl = .{
            .lib_paths = b.allocator.dupe([]const u8, &.{ bssl_ssl, bssl_crypto, bssl_bcm }) catch @panic("OOM"),
            .include_paths = b.allocator.dupe([]const u8, &.{bssl_inc}) catch @panic("OOM"),
            .needs_libcpp = true,
            .needs_pthread = target.result.os.tag == .linux,
        };
    }

    const cares_lib = b.pathJoin(&.{ lib_dir, "libcares.a" });
    const cares_inc = b.pathJoin(&.{ inc_dir, "cares" });
    if (pathExists(b.graph.io, cares_lib) and pathExists(b.graph.io, cares_inc)) {
        result.cares = .{
            .lib_paths = b.allocator.dupe([]const u8, &.{cares_lib}) catch @panic("OOM"),
            .include_paths = b.allocator.dupe([]const u8, &.{cares_inc}) catch @panic("OOM"),
            .needs_pthread = true,
        };
    }

    const sim_cares_lib = b.pathJoin(&.{ lib_dir, "libvaruna_sim_cares.a" });
    if (pathExists(b.graph.io, sim_cares_lib) and pathExists(b.graph.io, cares_inc)) {
        result.sim_cares = .{
            .lib_paths = b.allocator.dupe([]const u8, &.{sim_cares_lib}) catch @panic("OOM"),
            .include_paths = b.allocator.dupe([]const u8, &.{cares_inc}) catch @panic("OOM"),
            .needs_pthread = true,
        };
    }

    const llhttp_lib = b.pathJoin(&.{ lib_dir, "libllhttp.a" });
    const llhttp_inc = b.pathJoin(&.{ inc_dir, "llhttp" });
    if (pathExists(b.graph.io, llhttp_lib) and pathExists(b.graph.io, llhttp_inc)) {
        result.llhttp = .{
            .lib_paths = b.allocator.dupe([]const u8, &.{llhttp_lib}) catch @panic("OOM"),
            .include_paths = b.allocator.dupe([]const u8, &.{llhttp_inc}) catch @panic("OOM"),
        };
    }

    return result;
}

/// Resolve an explicit `-Dsim-cares-prefix` or `$VARUNA_SIM_CARES_PREFIX`
/// directory (used by `flake.nix`'s prebuilt `varuna-sim-cares` derivation).
pub fn resolveSimCaresPrefix(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    dist_build: bool,
) ?Archive {
    const cli = b.option(
        []const u8,
        "sim-cares-prefix",
        "Prefix directory containing lib/libvaruna_sim_cares.a and include/ for varuna-sim-daemon",
    );
    const allow_env = !dist_build and optimize == .debug and target.query.isNative();
    if (cli == null and allow_env) b.graph.poisonCache();
    const raw = cli orelse (if (allow_env) b.graph.environ_map.get("VARUNA_SIM_CARES_PREFIX") else null) orelse return null;
    const prefix = expandTilde(b, raw);
    const lib_path = b.pathJoin(&.{ prefix, "lib", "libvaruna_sim_cares.a" });
    const inc_path = b.pathJoin(&.{ prefix, "include" });
    if (!pathExists(b.graph.io, lib_path) or !pathExists(b.graph.io, inc_path)) return null;
    return .{
        .lib_paths = b.allocator.dupe([]const u8, &.{lib_path}) catch @panic("OOM"),
        .include_paths = b.allocator.dupe([]const u8, &.{inc_path}) catch @panic("OOM"),
        .needs_pthread = true,
    };
}

pub fn createLlhttpLibrary(
    b: *std.Build,
    dep: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Step.Compile {
    const lib = b.addLibrary(.{
        .name = "llhttp",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .linkage = .static,
    });
    lib.link_function_sections = true;
    lib.link_data_sections = true;
    lib.link_gc_sections = true;
    lib.root_module.addIncludePath(dep.path("include"));
    lib.root_module.addCSourceFiles(.{
        .root = dep.path("src"),
        .files = &.{ "llhttp.c", "http.c", "api.c" },
    });
    return lib;
}

/// Registers `zig build prebuild-deps` to compile pinned C/C++ static archives
/// once into `<prebuilt-deps>/<key>/{lib,include}` for reuse across worktrees.
pub fn addPrebuildStep(
    b: *std.Build,
    cache: Cache,
    llhttp_dep: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) void {
    const step = b.step(
        "prebuild-deps",
        "Compile pinned C/C++ deps (BoringSSL, llhttp, c-ares) once into $VARUNA_PREBUILT_DEPS (~/.cache/varuna-deps) for reuse across worktrees",
    );
    if (!cache.internal) {
        // Avoid parsing BoringSSL's sources.json and constructing ~800 C source
        // graph nodes during ordinary builds when `prebuild-deps` is not run.
        const again = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "prebuild-deps", "-Dprebuild-deps-internal=true" });
        again.addArg(b.fmt("-Doptimize={t}", .{optimize}));
        if (!target.query.isNative()) {
            again.addArg(b.fmt("-Dtarget={s}", .{target.query.zigTriple(b.allocator) catch @panic("OOM")}));
        }
        if (cache.cli_root) |val| {
            again.addArg(b.fmt("-Dprebuilt-deps={s}", .{val}));
        }
        again.setCwd(b.path("."));
        again.has_side_effects = true;
        again.stdio = .inherit;
        step.dependOn(&again.step);
        return;
    }

    const dest = cache.dir orelse {
        const fail = b.addFail("cannot determine prebuilt-deps cache directory; pass -Dprebuilt-deps=DIR or set HOME");
        step.dependOn(&fail.step);
        return;
    };

    const has_boringssl = repoFileExists(b, "vendor/boringssl/gen/sources.json");
    const has_cares = target.result.os.tag == .linux and repoFileExists(b, "vendor/c-ares/include/ares.h");

    const script =
        \\set -eu
        \\dest="$1"; shift
        \\tmp="${dest}.tmp.$$"
        \\rm -rf "$tmp"
        \\mkdir -p "$tmp/lib" "$tmp/include"
        \\while [ "$#" -gt 0 ]; do
        \\  kind="$1"; shift
        \\  case "$kind" in
        \\    lib)
        \\      name="$1"; src="$2"; shift 2
        \\      cp "$src" "$tmp/lib/$name"
        \\      ;;
        \\    inc)
        \\      sub="$1"; src="$2"; shift 2
        \\      mkdir -p "$tmp/include/$sub"
        \\      cp -R "$src/." "$tmp/include/$sub/"
        \\      ;;
        \\    *)
        \\      echo "unknown prebuild-deps directive: $kind" >&2
        \\      exit 1
        \\      ;;
        \\  esac
        \\done
        \\touch "$tmp/.complete"
        \\rm -rf "$dest"
        \\mkdir -p "$(dirname "$dest")"
        \\mv "$tmp" "$dest"
        \\echo "prebuilt C deps ready: $dest"
    ;

    const install = b.addSystemCommand(&.{ "sh", "-c", script, "prebuild-deps", dest });
    install.has_side_effects = true;
    install.stdio = .inherit;

    // llhttp (always available via build.zig.zon)
    const llhttp_lib = createLlhttpLibrary(b, llhttp_dep, target, optimize);
    install.addArgs(&.{ "lib", "libllhttp.a" });
    install.addArtifactArg(llhttp_lib);
    install.addArgs(&.{ "inc", "llhttp" });
    install.addDirectoryArg(llhttp_dep.path("include"));

    if (has_boringssl) {
        const bssl = boringssl.create(b, b.path("vendor/boringssl"), target, optimize);
        install.addArgs(&.{ "lib", "libboringssl-bcm.a" });
        install.addArtifactArg(bssl.bcm);
        install.addArgs(&.{ "lib", "libboringssl-crypto.a" });
        install.addArtifactArg(bssl.crypto);
        install.addArgs(&.{ "lib", "libboringssl-ssl.a" });
        install.addArtifactArg(bssl.ssl);
        install.addArgs(&.{ "inc", "boringssl" });
        install.addDirectoryArg(bssl.include_path);
    }

    if (has_cares) {
        const os_cares = cares.create(b, target, optimize, .os);
        install.addArgs(&.{ "lib", "libcares.a" });
        install.addArtifactArg(os_cares.lib);

        const sim_cares = cares.create(b, target, optimize, .simulated);
        sim_cares.lib.root_module.addCMacro("clock_gettime", "varuna_sim_dns_clock");
        install.addArgs(&.{ "lib", "libvaruna_sim_cares.a" });
        install.addArtifactArg(sim_cares.lib);

        install.addArgs(&.{ "inc", "cares" });
        install.addDirectoryArg(os_cares.include_path);
        install.addArgs(&.{ "inc", "cares" });
        install.addDirectoryArg(os_cares.generated_include_path);
    }

    step.dependOn(&install.step);
}

fn computeKey(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) []const u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("v1\n");
    hasher.update(builtin.zig_version_string);
    hasher.update("\n");
    const triple = target.query.zigTriple(b.allocator) catch @panic("OOM");
    hasher.update(triple);
    hasher.update("\n");
    hasher.update(@tagName(optimize));
    hasher.update("\n");

    const inputs = [_][]const u8{
        "vendor/boringssl/gen/sources.json",
        "vendor/c-ares/include/ares_version.h",
        "build/cares-generated/ares_config.h",
        "build/cares-generated/ares_build.h",
        "build/boringssl.zig",
        "build/cares.zig",
        "build.zig.zon",
    };
    for (inputs) |sub_path| {
        hasher.update(sub_path);
        hasher.update(":");
        if (readOptionalFile(b, sub_path)) |bytes| {
            defer b.allocator.free(bytes);
            hasher.update(bytes);
        } else {
            hasher.update("<missing>");
        }
        hasher.update("\n");
    }

    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest[0..8], .lower);
    return b.fmt("zig-{s}-{s}-{s}-{s}-{s}-{s}", .{
        builtin.zig_version_string,
        @tagName(target.result.cpu.arch),
        @tagName(target.result.os.tag),
        @tagName(target.result.abi),
        @tagName(optimize),
        &hex,
    });
}

fn defaultCacheRoot(b: *std.Build) ?[]const u8 {
    if (b.graph.environ_map.get("XDG_CACHE_HOME")) |xdg| {
        if (xdg.len > 0) return b.pathJoin(&.{ xdg, "varuna-deps" });
    }
    if (b.graph.environ_map.get("HOME")) |home| {
        if (home.len > 0) return b.pathJoin(&.{ home, ".cache", "varuna-deps" });
    }
    return null;
}

fn expandTilde(b: *std.Build, path: []const u8) []const u8 {
    if (std.mem.startsWith(u8, path, "~/")) {
        if (b.graph.environ_map.get("HOME")) |home| {
            return b.pathJoin(&.{ home, path[2..] });
        }
    }
    return path;
}

fn repoFileExists(b: *std.Build, sub_path: []const u8) bool {
    b.root.access(b.graph.io, sub_path, .{}) catch return false;
    return true;
}

fn readOptionalFile(b: *std.Build, sub_path: []const u8) ?[]u8 {
    const path = b.root.joinString(b.allocator, sub_path) catch @panic("OOM");
    defer b.allocator.free(path);
    return b.root.root_dir.handle.readFileAlloc(b.graph.io, path, b.allocator, .unlimited) catch null;
}

fn pathExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.accessAbsolute(io, path, .{}) catch return false;
    return true;
}
