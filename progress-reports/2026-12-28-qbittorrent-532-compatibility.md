# qBittorrent 5.3.2 WebAPI compatibility baseline

## What changed

- Pinned the performance-shell comparison to qBittorrent 5.3.2 and updated the advertised WebAPI version to `2.16.2`.
- Adopted 5.3.2 response behavior: successful login and tracker edit return 204, bad credentials return 401, and an add request that adds nothing returns 409 `Conflict`. Varuna's clients still accept legacy 200 login/add replies.
- Serialized per-torrent `share_limit_action` in torrent info, properties and sync deltas; the action participates in sync revision hashing. `share_limits_mode` is reported as `Default`.
- Added the five-action selector to the TUI share-limits dialog and reviewed its updated snapshot.
- Added tracker-status fields and documented per-resolved-address differences that Varuna cannot represent.

## What was learned

The tested release reports WebAPI `2.16.2` (not `2.16.0`). Its tracker error summary can reflect a failed resolved-address endpoint even when the tracker URL itself succeeds. The compatibility run matched 938 values; remaining differences are covered by the documented allowlist.

## Validation and follow-up

`zig build verify` passed 37 checks with none failing; five optional checks were not run because their tools are absent from the default shell. `zig build test-api-compat` passed separately in the performance shell, as did `zig build test-tui`, `zig build test-tui-pty`, and the `share-limit-action-webapi-name` mutant. A filtered integration test covered duplicate-magnet conflict handling.

Key references: version and no-op-add status handling are in `src/rpc/handlers.zig:32` and `src/rpc/handlers.zig:699`; action JSON and sync-revision hashing are in `src/rpc/compat.zig:192` and `src/daemon/torrent_session.zig:2349`; TUI selection and encoding are in `src/tui/model.zig:1339` and `src/tui/model.zig:1452`. Regression tests are in `tests/api_share_limits_test.zig:129`, `tests/api_sync_export_test.zig:270`, and `tests/api_endpoints_test.zig:150`; the reviewed screen is `tests/tui/snapshots/share-limits.snap:1`.
