# Tracker management in varuna-tui

Select a torrent, press `3` to focus its details, and use `[` or `]` to reach
Trackers. Press `a` to add a URL. Select a tracker and press `e` or Enter to
edit its URL, or Delete and Enter to remove it. Each dialog works on one
tracker for the current torrent, even if other torrents are marked. The DHT,
PeX and LSD rows show peer discovery status and are read-only.

The client keeps the original torrent hash and URL while the dialog is open.
Tracker polls keep the highlighted URL selected when its row moves, and the
client requests a fresh list after an accepted edit. The daemon continues to
own tracker tiers, announces and persistence.

The WebAPI already decodes form fields before dispatch. Splitting the decoded
`urls` field only on its literal separator preserves `%0A` and `%7C` inside
tracker URLs. The API regression test checks both escapes alongside ordinary
multi-tracker requests. The live terminal test also adds, edits and removes a
tracker with escaped query values and observes each change in the Trackers tab.

- `src/tui/model.zig:1226` handles action targets and input.
- `src/tui/render.zig:975` draws the editor and confirmation.
- `src/rpc/handlers.zig:1071` parses tracker lists.
- `src/tui/harness/real_test.zig:377` tests against a live daemon.
