# Torrent actions in varuna-tui

Select a torrent and press `x`. Choose an action with the arrow keys and
Enter, or use its shortcut.

- `n` renames the torrent through `torrents/rename`. Existing filenames
  stay tied to the metainfo.
- `m` submits an absolute daemon-side directory to `torrents/setLocation`.
  A successful reply acknowledges the request. The torrent state and save
  path update through the usual sync while the daemon handles the move.
- `e` downloads the original metainfo through `torrents/export` and saves
  it on the machine running the TUI. The suggested filename uses the
  torrent hash. Relative paths use the client's working directory. An
  atomic write publishes the file with owner-only access and preserves any
  file already at the destination.
- `y` fetches the selected torrent's magnet URI from `torrents/info`,
  preserving its tracker parameters and v1 or v2 hashes. The client sends
  the link to the host terminal via OSC 52. Clipboard writes must be
  enabled in the terminal.

The action menu holds the selected hash while live updates run. The live
terminal test compares exported bytes with the source metainfo, verifies an
existing file survives a repeated export, decodes the clipboard write, and
moves payload data out and back. The export endpoint reports an error when
the daemon has no original metainfo to return.

## Code references

- `src/tui/model.zig:1157` for the action menu and WebAPI requests
- `src/tui/net.zig:112` for the local file export
- `src/tui/main.zig:118` for the terminal clipboard
- `src/tui/harness/real_test.zig:276` for the live workflow
