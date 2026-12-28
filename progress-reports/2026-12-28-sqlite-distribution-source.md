# Pin the SQLite distribution source

Distribution builds now fetch the official SQLite 3.55.0 autoconf archive and compile its root sqlite3.c. The source pin uses the BFgw Zig package hash, reproduced on clean Mac and Linux caches. This avoids the previous amalgamation ZIP hash mismatch and the differing rooted versus flattened package trees.

The Mac checks used both a fresh default package cache and a fresh ZIG_LOCAL_PKG_DIR; both resolved the same BFgw package with sqlite3.c at its root. A clean native aarch64-macos release ZIP build passed without setting a local package override. Extracted binaries ran the daemon and control CLI over loopback, created a temporary SQLite resume database, shut down cleanly, and used varuna-tools to create and inspect a torrent.

References: build.zig.zon line 45, build.zig line 2001.
