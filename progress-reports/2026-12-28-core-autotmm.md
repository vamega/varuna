# Core Automatic Torrent Management

Varuna resolves category placement before the first storage open, including
magnet and remote adds. A remote fetch resolves again at registration in case
settings changed. `src/daemon/placement_policy.zig:12` validates the result
against pinned roots. `src/daemon/session_manager.zig:1171` applies it before
loading the manifest.

Schema v9 (`src/storage/schema.zig:89`) starts old torrents in manual mode and
persists category options. A category edit or removal and its list of freezes
are one writer change; preference patches carry the same list
(`src/storage/torrent_store.zig:665`). This preserves atomicity when the
writer retries a rejected batch one change at a time. The existing ticket
model in `formal/lean/Varuna/Instances/TorrentStoreWriter.lean` still applies.

Each torrent has one queue node; a tick considers up to 16 entries and admits
automatic moves while fewer than two moves are active. Interactive moves
bypass the limit. Staging moves preserve the final destination across a
restart. A shared source, occupied destination or invalid policy freezes
management and adds a live aggregate warning. Split moves keep their recovery
target; completion errors retain the staged files. Successful commit clears
the recovery fields in the same patch as the path changes. An edit during a
move gets a fresh ownership check after commit. Otherwise a changed final
path could silently replace the last safe destination (`tests/restore_test.zig:644`).
See
`src/daemon/session_manager.zig:2914`, `src/daemon/session_manager.zig:3265`,
`tests/restore_test.zig:605` and
`tests/api_native_preview_test.zig:167`.

Live qBittorrent 5.3.2 accepts `downloadPathEnabled` and `downloadPath` on
category writes, and reports `download_path` as null, false or a string.
`useDownloadPath` alone does not override automatic placement. Varuna applies
the category and default-path switches consistently to affected children and
category removal; the reference can leave these torrents managed. Category
share-limit options survive restart and appear in sync; only global and
per-torrent settings drive actions, including `RemoveWithContent`.
See [WebAPI details](../docs/api-compatibility.md#automatic-torrent-management).

The TUI's Storage group exposes all four preferences. Its existing warnings
overlay displays the freeze count. The runtime warning is intentionally
ephemeral; the manual setting survives restart. An already active relocation
still has to finish or recover its files when management is switched off.

Verification: 28 focused tests, seven caught mutants, 1,567 unit and 1,088
integration passes (10 and four skipped respectively). `zig build verify`
passed 37 checks. Four of its five skips passed in the dedicated shells:
qBittorrent 5.3.2 (1,062 matching values), Lean (107 theorems), TLA+
(11 cases) and Z3 (five scripts). No C bindings changed, so Valgrind was
omitted. The syscall trace, TUI including PTY, and CLI end-to-end tests passed.
