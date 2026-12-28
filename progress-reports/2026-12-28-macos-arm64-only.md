# Apple silicon-only macOS support

Removed `x86_64-macos` from the distribution target list and archives. An explicit `-Dtarget=x86_64-macos` selection returns a clear error directing users to `aarch64-macos` on Apple silicon. Linux x86-64 and Arm64 distribution targets remain available.

Linux `zig build verify` keeps the `aarch64-macos` cross-typecheck. Native Mac verification uses its host architecture and kqueue checks, so it no longer schedules a separate Intel cross-typecheck. Earlier Intel cross-build results remain dated historical evidence.

Key code references: `build/dist.zig:3` (distribution target enum), `build.zig:13` (explicit target rejection), and `src/automation/verify.zig:203` (Linux-only macOS cross-typecheck).

What changed: build/dist.zig, build.zig, src/automation/verify.zig, docs/distribution.md, docs/macos-development.md, README.md, STATUS.md, and AGENTS.md.
