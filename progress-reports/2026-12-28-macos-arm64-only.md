# Apple silicon-only macOS support

Removed x86_64-macos from the distribution target list and archives. A normal Zig build that explicitly selects x86_64-macos now stops with a message that names the supported Apple silicon target. Linux x86-64 and Arm64 distribution targets remain available.

Linux zig build verify keeps the aarch64-macos cross-typecheck. Native Mac verification uses its host architecture and kqueue checks, so it no longer spends a second target check on Intel macOS. Earlier Intel cross-build results remain dated historical evidence.

What changed: build/dist.zig, build.zig, src/automation/verify.zig, docs/distribution.md, docs/macos-development.md, README.md, STATUS.md, and AGENTS.md.

Follow-up: the Mac host verification and the normal dist build are still in progress.
