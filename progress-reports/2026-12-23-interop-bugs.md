# Bugs that the checks with qBittorrent marked

Each of them had a `known_bug` mark in `src/automation/`. The marks are gone.

## What changed

- **End of a uTP connection**: `cleanupPeer` dropped the RESET. It is now sent, and a RESET is never answered with one (`src/io/utp_handler.zig`, `src/net/utp_manager.zig`).
- **Two hashes in one announce**: trackers refuse that. Each swarm now has its own announce, and its peers get the handshake with its hash (`swarmHashes` in `src/daemon/torrent_session.zig`).
- **Pure v2 torrents**: qBittorrent never found the torrent, because varuna named it by the SHA-1 of its info dictionary. Behind that, no piece verified: the hash of a piece is a Merkle root over 16 KiB blocks (`pieceHash` in `src/torrent/merkle.zig`), and the hashes are in `piece layers` (`addPieceLayers` in `src/torrent/metainfo.zig`). libtorrent also asks for whole blocks at the end of a file, so varuna serves zeros behind it (`servePieceRequest` in `src/io/seed_handler.zig`).
- **Metadata in plaintext**: the fetch now starts with an MSE handshake if the encryption mode says so. With `preferred`, a peer that hangs up gets a second connection in plaintext (`src/io/metadata_handler.zig`).
- **Encrypted inbound uTP**: the bytes were read as a plaintext handshake. `mse.classifyFirstBytes` now decides, as on TCP.
- **No goodbye from an idle daemon**: the drain ended in the pass of the event loop in which the signal came, before the main loop could announce `stopped`. It now begins with the next pass, and waits for the trackers for 3 s at most (`goodbye_deadline` in `src/io/event_loop.zig`).

In the harness, a command that passes removes the folders that it made (`Shell.finish`), and `verify` shows how many cells of a nested run have a known bug.

## What was learned

- libtorrent looks up a uTP packet by its receive id alone. So a daemon that starts again after a crash cannot end the connections of its last run: it does not know their ids.
- `api-compat` did remove its folder, but qBittorrent wrote its configuration again when it stopped. Folders must go after the processes.

## Remaining

See "BEP 52, what is missing" and "`stopped` announces" in [STATUS.md](../STATUS.md). A torrent that was saved under the SHA-1 name of a pure v2 torrent has another name now.
