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
          defaultPackages = [
            zig
            pkgs.sqlite
            pkgs.c-ares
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
          # Debug builds link the prebuilt BoringSSL above instead of compiling
          # vendor/boringssl. Release builds ignore this; see build.zig.
          defaultEnv.VARUNA_DEBUG_TLS = "system_boringssl";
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
          # All checkouts share one Zig cache, so a new worktree reuses finished
          # builds. Zig never deletes old entries, and deleting only some of them
          # breaks later builds. So each day gets a new cache, and only today's
          # and yesterday's are kept.
          sharedZigCache = ''
            if [ -z "''${ZIG_LOCAL_CACHE_DIR:-}" ]; then
              zig_caches="''${XDG_CACHE_HOME:-$HOME/.cache}/varuna-zig"
              today=$(date +%F)
              yesterday=$(date -d yesterday +%F)
              for dir in "$zig_caches"/20??-??-??; do
                case "''${dir##*/}" in
                  "$today" | "$yesterday" | "20??-??-??") ;;
                  *) rm -rf "$dir" ;;
                esac
              done
              export ZIG_LOCAL_CACHE_DIR="$zig_caches/$today"
              unset zig_caches today yesterday dir
            fi
          '';
        in
        {
          default = pkgs.mkShell {
            packages = defaultPackages;
            env = defaultEnv;

            shellHook = sharedZigCache + ''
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

            shellHook = sharedZigCache + ''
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

            shellHook = sharedZigCache + ''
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

            shellHook = sharedZigCache + ''
              echo "varuna formal devshell — zig $(zig version), z3 $(z3 --version | awk '{print $3}'), lean $(lean --version | awk '{print $3}' | tr -d ','), $(valgrind --version)"
            '';
          };
        });
    };
}
