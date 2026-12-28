# Active runtime warnings and read-only previews

## What changed and why

- Added authenticated `GET /api/v2/varuna/warnings` for the live operator
  snapshot (`dns`, `file_pool`, active `warnings`). It clears immediately when a
  condition heals, never replays history, never includes tracker URLs, queried
  hostnames, passkeys or log paths, and reads error torrents by scanning session
  states only. Codes cover `network_binding_unavailable`,
  `dns_binding_unenforced`, `webapi_listener_unavailable`,
  `log_output_degraded`, `log_outputs_failed`, `file_pool_pressure` and
  `torrents_in_error`. DNS backend reporting follows the runtime Varlink/c-ares
  selection and fallback state.
- Added `POST /api/v2/varuna/torrents/delete/preview` and
  `POST /api/v2/varuna/torrents/move/preview`. Both are read-only and run on
  the event-loop thread with zero filesystem syscalls. Delete preview evaluates
  the whole selection using normalized manifest paths, reports shared files
  with their other owners (a shared file becomes exclusive when both owners are
  selected), blocks moving/unloadable/busy/metadata-less torrents, and keeps
  files conservatively while restoring or unusable sessions make ownership
  unresolved. Move preview reports destination conflicts, shared cross-seeded
  sources, same-destination no-ops, file counts/bytes and blocked states.
- Added `varuna-tui` integration: live warnings polled alongside sync with
  graceful 404 handling for qBittorrent daemons; header warning badge when
  active; `W` overlay with DNS/file-pool details and active warning
  messages/actions; cross-seed deletion preview summary in the remove dialog;
  two-step move preview that refuses conflicting/blocked destinations and
  automatically sends clean moves or falls back to `setLocation` on 404.
- Added API tests (`tests/api_native_preview_test.zig`), TUI model tests,
  snapshots, live PTY coverage (warnings overlay plus two cross-seeded torrents
  sharing one file, preview, and deletion preserving the shared file), and four
  targeted mutants.

## What was learned

- Delete/move execution already re-runs directory alias checks asynchronously
  on the ring. Previews can stay fast and safe by planning manifest ownership
  in memory while flagging unresolved ownership (`restore_in_progress`,
  `unusable_torrents`, `ownership_unknown`) and documented alias/on-disk
  re-validation at execute time.
- Non-Varuna destination files must not be probed with synchronous `stat` on
  the event loop; the existing move job's no-replace publication remains the
  enforcement point and the preview documents this explicitly.
- TUI extension requests need per-dialog tags so late preview responses cannot
  attach to a closed or different dialog; fixture support for 404s keeps older
  daemons and real qBittorrent working unchanged.

## Remaining issues or follow-up

- Delete preview intentionally does not run `file_owners.AliasScan`; a
  symlinked parent alias can make actual deletion keep more files than the
  manifest-path preview shows. The actual delete job re-checks aliases before
  unlinking and saves the narrowed selection.
- Move preview does not probe existing non-Varuna files on disk during preview;
  `MoveJob` still checks every destination before moving and uses no-replace
  publication for late collisions.
- Preview response arrays are capped at 200 entries with exact counts and byte
  sums for the full selection; pagination could be added if clients need every
  path of very large selections.

## Key code references

- `src/rpc/health.zig:38` - warnings snapshot builder.
- `src/daemon/preview.zig:150`, `src/daemon/preview.zig:263`,
  `src/daemon/preview.zig:392` - ownership scan, delete and move planning.
- `src/rpc/preview_response.zig:66`, `src/rpc/preview_response.zig:112` - JSON
  response shaping and bounded arrays.
- `src/rpc/handlers.zig:222`, `src/rpc/handlers.zig:233`,
  `src/rpc/handlers.zig:257` - authenticated extension routes.
- `src/io/dns.zig:25`, `src/io/dns_cares_async.zig:183` - DNS backend and
  binding reporting.
- `src/io/data_files.zig:241`, `src/rpc/server.zig:238`,
  `src/daemon/session_manager.zig:3263`, `src/daemon/session_manager.zig:3275`
  - health fields and O(1)/bounded state helpers.
- `src/tui/model.zig:457`, `src/tui/model.zig:607`,
  `src/tui/model.zig:1427`, `src/tui/model.zig:1794` - TUI polling, extension
  response handling and preview requests.
- `src/tui/render.zig:1334` - warnings overlay and preview dialog rendering.
- `src/tui/harness/real_test.zig:608` - live PTY warnings and cross-seed delete
  preview coverage.
- `tests/api_native_preview_test.zig` - API behavior and auth/read-only tests.
- `tests/mutants.zon` - four preview/warning mutants.
