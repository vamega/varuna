# Queue and seeding controls in varuna-tui

Press `Q` for the current torrent or the marked torrents. Use the arrow keys
and Enter, or choose an action with its shortcut.

- `u`, `d`, `t` and `b` move torrents up, down, to the top and to the bottom.
  Enable queueing in server preferences first. The server processes a batch
  in request order, so the client orders the hashes by queue position and
  leaves a selected block at an already reached edge in place.
- `f` requests force start. `n` starts the torrents normally under the queue
  rules. `s` enables super-seeding unless all selected torrents already have
  it enabled, in which case it disables it.
- `l` edits the per-torrent ratio and seeding-time limits. Seeding time is in
  minutes. Use `-2` to inherit the server default or `-1` for unlimited. The
  dialog prefills values the selected torrents share and requires an explicit
  value for each mixed field. Enter applies both fields in one request.

The menu reads queue positions, force start, super-seeding and share limits
from normal WebAPI sync. The daemon enforces the limits and decides the action
when a torrent reaches one. The live terminal test verifies each control
against the daemon's readback.

## Code references

- `src/tui/queue_actions.zig:91` for ordering batch requests
- `src/tui/model.zig:1182` for commands and share-limit validation
- `src/tui/render.zig:1016` for the menu and editor
- `src/tui/harness/real_test.zig:388` for the live WebAPI test
