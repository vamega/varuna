{
  description = "varuna BitTorrent daemon";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    zig-overlay = {
      url = "github:mitchellh/zig-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, zig-overlay }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAllSystems = nixpkgs.lib.genAttrs systems;
    in
    {
      devShells = forAllSystems (system:
        let
          pkgs = import nixpkgs { inherit system; };
          zig = zig-overlay.packages.${system}."0.17.1";
          # nixpkgs currently carries 5.3.1; pin only the compatibility-test
          # daemon to the verified 5.3.2 release source.
          qbittorrent532 = pkgs.qbittorrent-nox.overrideAttrs (_: {
            version = "5.3.2";
            src = pkgs.fetchFromGitHub {
              owner = "qbittorrent";
              repo = "qBittorrent";
              rev = "release-5.3.2";
              hash = "sha256-i58l3seyScSVgneXQsuJbv5Thc9Kjjsn5CmGfSXZ59Y=";
            };
          });
          # Prebuilt static c-ares for the whole-daemon simulator: redirects
          # getrandom and clock_gettime to the simulator's seeded virtual hooks
          # using the repository's pinned Linux ares_config.h (HAVE_GETRANDOM=1,
          # no arc4random_buf). Cached in /nix/store across all worktrees.
          simCares = pkgs.stdenv.mkDerivation {
            pname = "varuna-sim-cares";
            version = pkgs.c-ares.version;
            src = pkgs.c-ares.src;
            caresGenerated = ./build/cares-generated;
            dontConfigure = true;
            buildPhase = ''
              runHook preBuild
              mkdir -p obj
              cflags=(
                -std=gnu11 -O2 -fvisibility=hidden -fPIC
                -DHAVE_CONFIG_H=1
                -DCARES_BUILDING_LIBRARY=1
                -DCARES_STATICLIB=1
                -D_GNU_SOURCE=1
                -Dgetrandom=varuna_cares_getrandom
                -Dclock_gettime=varuna_sim_dns_clock
                -Isrc/lib
                -Isrc/lib/include
                -Iinclude
                -I"$caresGenerated"
              )
              objs=()
              pids=()
              while IFS= read -r -d "" f; do
                base=$(basename "$f")
                case "$base" in
                  ares_android.c|ares_sysconfig_mac.c|ares_sysconfig_win.c|windows_port.c|ares_event_win32.c) continue ;;
                esac
                obj="obj/$(echo "$f" | tr '/.' '__').o"
                "$CC" "''${cflags[@]}" -c "$f" -o "$obj" &
                pids+=("$!")
                objs+=("$obj")
                if [ "$(jobs -r | wc -l)" -ge "$NIX_BUILD_CORES" ]; then
                  wait -n
                fi
              done < <(find src/lib -path 'src/lib/thirdparty' -prune -o -name '*.c' -print0)
              for pid in "''${pids[@]}"; do
                wait "$pid"
              done
              "$AR" rcs libvaruna_sim_cares.a "''${objs[@]}"
              runHook postBuild
            '';
            installPhase = ''
              runHook preInstall
              mkdir -p "$out/lib" "$out/include"
              cp libvaruna_sim_cares.a "$out/lib/"
              cp -r include/. "$out/include/"
              cp -r "$caresGenerated"/. "$out/include/"
              runHook postInstall
            '';
          };
          defaultPackages = [
            zig
            pkgs.sqlite
            pkgs.c-ares
            pkgs.llhttp
            pkgs.boringssl
            pkgs.liburing
            pkgs.opentracker
            pkgs.python3
            pkgs.curl
            pkgs.diffutils
            pkgs.zip
            pkgs.pkg-config
            pkgs.git
          ];
          # Native debug builds link the prebuilt dev-shell libraries instead of
          # compiling vendor/boringssl, vendor/c-ares, and llhttp in every
          # worktree. Release, cross, and distribution builds ignore these; see
          # build.zig.
          defaultEnv.VARUNA_DEBUG_TLS = "system_boringssl";
          defaultEnv.VARUNA_DEBUG_CARES = "system";
          defaultEnv.VARUNA_DEBUG_LLHTTP = "system";
          defaultEnv.VARUNA_SIM_CARES_PREFIX = "${simCares}";
          # The engine of the property tests; see build/properties.zig. The version
          # and the hashes must be those in the build.zig of the hegel package.
          defaultEnv.VARUNA_LIBHEGEL =
            let
              archive = {
                x86_64-linux = { name = "amd64"; hash = "sha256-kSP9CT6ZlOD7W1FR5UKbJ5kRgKliNSAk5d1YjB7Ejb0="; };
                aarch64-linux = { name = "arm64"; hash = "sha256-YiovzifOpo6iKnQqm0oTYQMtDnJfQHc/RyVCLA9VpWs="; };
              }.${system};
            in
            "${pkgs.fetchurl {
              url = "https://github.com/hegeldev/hegel/releases/download/libhegel/0.48.0/libhegel-linux-${archive.name}.a";
              inherit (archive) hash;
            }}";
          # Shard ZIG_GLOBAL_CACHE_DIR by the exact Zig Nix store path so two
          # worktrees with different flake.lock revisions never lock-thrash on
          # Zig 0.17's shared `maker` manifest in ~/.cache/zig/h/, while sharing
          # the immutable downloaded package archives in ~/.cache/zig/p/.
          # Leave ZIG_LOCAL_CACHE_DIR unset so each worktree keeps its own
          # persistent `.zig-cache` (avoiding cross-worktree lock contention and
          # midnight cold wipes). VARUNA_SHARED_ZIG_CACHE=1 opts into a sharded
          # shared local cache, mirroring ZIG_GLOBAL_CACHE_DIR.
          zigCacheHook = ''
            # mkShell prepends a dummy `-rpath $out/lib` to NIX_LDFLAGS. Strip
            # only that exact pair, keeping every other flag (including other
            # -rpath entries and -L paths) intact.
            if [ -n "''${out:-}" ] && [ -n "''${NIX_LDFLAGS:-}" ]; then
              dummy_rpath="-rpath $out/lib"
              case "$NIX_LDFLAGS" in
                "$dummy_rpath")
                  NIX_LDFLAGS=""
                  ;;
                "$dummy_rpath "*)
                  NIX_LDFLAGS="''${NIX_LDFLAGS#"$dummy_rpath" }"
                  NIX_LDFLAGS="''${NIX_LDFLAGS# }"
                  ;;
              esac
              unset dummy_rpath
            fi
            zig_cache_root="''${XDG_CACHE_HOME:-$HOME/.cache}"
            zig_store_id=$(basename "${zig}")
            if [ -z "''${ZIG_GLOBAL_CACHE_DIR:-}" ]; then
              export ZIG_GLOBAL_CACHE_DIR="$zig_cache_root/varuna-zig-global/$zig_store_id"
              mkdir -p "$zig_cache_root/zig/p" "$ZIG_GLOBAL_CACHE_DIR"
              if [ ! -e "$ZIG_GLOBAL_CACHE_DIR/p" ]; then
                ln -s "$zig_cache_root/zig/p" "$ZIG_GLOBAL_CACHE_DIR/p"
              fi
            fi
            if [ "''${VARUNA_SHARED_ZIG_CACHE:-0}" = "1" ] && [ -z "''${ZIG_LOCAL_CACHE_DIR:-}" ]; then
              export ZIG_LOCAL_CACHE_DIR="$zig_cache_root/varuna-zig-local/$zig_store_id"
              mkdir -p "$ZIG_LOCAL_CACHE_DIR"
            fi
            unset zig_cache_root zig_store_id
          '';
        in
        {
          default = pkgs.mkShell {
            packages = defaultPackages;
            env = defaultEnv;

            shellHook = zigCacheHook + ''
              echo "varuna devshell — zig $(zig version)"
            '';
          };

          # For pictures of the terminal client (zig build tui-screen).
          tui = pkgs.mkShell {
            packages = defaultPackages ++ [ pkgs.librsvg ];
            env = defaultEnv // {
              FONTCONFIG_FILE = pkgs.makeFontsConf {
                fontDirectories = [
                  pkgs.dejavu_fonts
                  pkgs.wqy_microhei
                  pkgs.noto-fonts-monochrome-emoji
                ];
              };
            };

            shellHook = zigCacheHook + ''
              echo "varuna terminal client devshell — zig $(zig version)"
            '';
          };

          performance-tools = pkgs.mkShell {
            packages = [
              # First, to take the place of the plain Python below.
              (pkgs.python3.withPackages (python: [
                python.qbittorrent-api
                python.requests
              ]))
            ] ++ defaultPackages ++ [
              pkgs.strace
              pkgs.perf
              qbittorrent532
            ];
            env = defaultEnv;

            shellHook = zigCacheHook + ''
              echo "varuna performance devshell — zig $(zig version)"
            '';
          };

          # For formal verification (TLA+/TLC, Z3, Lean 4) and C FFI Valgrind memcheck.
          formal = pkgs.mkShell {
            packages = [
              # First, to take the place of the plain Python below.
              (pkgs.python3.withPackages (python: [
                python.z3-solver
              ]))
            ] ++ defaultPackages ++ [
              pkgs.z3
              pkgs.tlaplus
              pkgs.lean4
              pkgs.valgrind
            ];
            env = defaultEnv;

            shellHook = zigCacheHook + ''
              echo "varuna formal devshell — zig $(zig version), z3 $(z3 --version | awk '{print $3}'), lean $(lean --version | awk '{print $3}' | tr -d ','), $(valgrind --version)"
            '';
          };
        });
    };
}
