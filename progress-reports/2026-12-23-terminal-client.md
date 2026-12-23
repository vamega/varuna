# Terminal Client

## What Changed

- `varuna-tui` is a terminal client for the WebAPI, in the style of lazygit: filters, torrents, details.
- `zig build tui-screen` prints or draws its screen after a list of keys, so an agent can see what it changes.
- `zig build test-tui` checks the logic and compares screens with snapshot files. `zig build test-tui-pty` runs the real program in a pseudo-terminal against real daemons.

## Library

libvaxis, pinned by commit and hash. Five libraries were built and tested with Zig 0.17.1, and the same screen was written with the best two.

| | libvaxis | zigzag |
|---|---|---|
| Model | grid of cells, sends changed cells | view returns a string with escape sequences, sends changed lines |
| Escape sequences in a torrent name | dropped | reach the terminal and erased the screen |
| Rows with joined emoji | aligned | not aligned |
| First frame, one cursor move | 1097, 255 bytes | 1304, 411 bytes |
| Contributors | more than 75 | 8 |

zigtui, tui.zig and tui-zig are younger. libvaxis can draw into memory without a terminal, which the snapshot tests use.

Ghostty's emulator reads the output in the harness. It shares no code with libvaxis except the Unicode tables.

### tui.zig

The main screen and the remove dialog were later written a second time with muhammad-fiaz/tui.zig 0.1.0 (commit bf8b75e), on the same `model.State`. The code was an experiment and is not in the repository. ReleaseSafe, same torrents:

| | libvaxis | tui.zig |
|---|---|---|
| First frame, one cursor move, 120x36 | 11857, 1282 bytes | 12788, 1340 bytes |
| Building one frame, 120x36 | about 0.35 ms | 1.2 to 2.9 ms |
| Program without the network part | 6.9 MB | 6.4 MB |
| ESC in a name, with the library's own text function | dropped | dropped |
| Invalid byte such as 0x9b, direction override after a letter | passed on | passed on |
| Width of characters | Unicode tables, asks the terminal for its method | ranges written by hand |
| Events from other threads | `Loop.postEvent` | none, `pollEvent` waits for the keyboard only |
| Terminal after a signal or panic | needs `terminal.zig` | not restored, needs the same code |

- tui.zig has the better widgets: table, tabs, key and value list, sparkline and popup worked as they are. Its cells own their text, so frames need no second arena.
- Its table wants a row for every item. A jump to the end of 10,000 rows took 82 ms, so the experiment passed only the rows in view.
- It reads only the first 4 KiB of the environment on Linux without libc. With a larger one, such as in a Nix shell, it missed `COLORTERM` and fell back to 16 colours.
- Both need our filter in `text.zig` before they draw.
- We stay with libvaxis: the widgets save little code here, and the event loop and the character widths would be ours to repair.

## Design

- `model.zig` has no I/O. Keys, time and answers go in; requests come out in `outbox`.
- `render.zig` draws the state. All text passes through `Graphemes` in `text.zig`, which replaces control characters, direction overrides and invalid UTF-8.
- `net.zig` has three workers: list, details, actions. Quitting does not wait for them.
- `terminal.zig` restores the terminal after a panic, a fault or a signal, with system calls only.
- Requests use the names of qBittorrent 5 and try the older name after a 404.
- A dialog fixes its torrents when it opens. A list that changes underneath cannot redirect a removal.

## What Was Learned

- A lazy package is fetched as soon as `build.zig` asks for it, whatever step runs. So the steps start a second build with `-Dtui=...`.
- libvaxis and Ghostty must share one `uucode` module. Ghostty exports one for this.
- Thin progress lines read better than full blocks, which run together from row to row. That was only visible in a picture.
- The test in a pseudo-terminal found three faults of the daemon. They are in STATUS.md under Known Issues.

## Long Lists and Failure Reasons

- The limit for a reply is now a setting of `HttpExecutor.Config`. Its default stays 8 MiB, because trackers and web seeds are strangers. The client sets 256 MiB for the daemon.
- `src/tui/harness/load.zig` measures the real program in a pseudo-terminal. Its server uses the daemon's own `SyncState`, so the answers have the real size. It does not measure how a daemon with that many live torrents behaves.
- ReleaseSafe, 10,000 torrents, 12 cores. Times start when the request arrives and include the work of the server:

| Answer | Size | On the screen after | Processor time in the client |
|---|---|---|---|
| first list | 15.5 MiB | 350 ms | not measured |
| 100 changed torrents | 0.16 MiB | 30 ms | 13 ms |
| all torrents changed | 15.5 MiB | 285 ms | 186 ms |

- The client uses 14 MiB, and 77 MiB at the peak while it reads a full list.
- The general tab shows `error_msg` of a failed torrent on two or three lines. A long reason loses its middle, because it starts with the kind of failure and ends with the cause.

## Remaining

- No mouse, no https, no suspend with ctrl-z.
- An answer can have at most 256 MiB, which is enough for about 165,000 torrents.
- The pseudo-terminal harness needs Linux.

## Key References

- `src/tui/model.zig`, `src/tui/render.zig`, `src/tui/net.zig`, `src/tui/terminal.zig`
- `src/tui/harness/pty.zig`, `src/tui/harness/screen.zig`, `src/tui/harness/real_test.zig`
- `build/tui.zig`, `tests/tui/snapshots/`
