# `skip_checking`: Seed Existing Files at Once

## Why

A new torrent whose files are there is checked completely before it seeds. For a large collection from another client that takes days or weeks.

## What It Does

`skip_checking=true` in `torrents/add` (multipart form, `urls` form, query), or `varuna-ctl add --skip-checking`:

- The torrent is complete at once. The start looks only at the sizes of the files.
- Before the first block of a piece is sent, the piece is checked in the hasher pool. The read for the upload is also the read for the check. Requests for the piece wait for that one read (`src/io/seed_handler.zig`, `startCheck`).
- A wrong or short piece is not sent. All of the torrent is then checked, and what is missing is downloaded. No peer is blamed, and there is no disk error.
- The pieces that nobody has checked yet are saved every few seconds (`unchecked_pieces`). A restart goes on where it was. A full check ends the mode.
- If a file is missing or too short, the flag is dropped, and saved as dropped, before the start creates any file. Otherwise a crash after that would leave files that look complete.
- Magnet links ignore the flag. So do v2 torrents without the hashes of their pieces.

## Numbers

4,000 torrents of 1 MiB with 64 pieces each, 50 in a request, on the aarch64 machine, release build of 2deca5f. The load of the machine was 1 to 3.
`zig build perf-large-install -Doptimize=ReleaseFast -- --existing --torrents 4000 --pieces 64 --batch 50 [--skip-checking]`

| | with a check | `--skip-checking` |
|---|---|---|
| Requests | 8.8 s | 0.13 s |
| After that, until all seed | 33.5 s | 2.2 s |
| Longest pause of the API until then | 940 ms | 17 ms |
| Memory afterwards | 191 MiB | 161 MiB |

The time without a check does not depend on the size of the torrents.

## What Was Learned

- `unverified_pieces` in the store could not be used: a start reads those pieces back, all of them.
- The hashes need no memory of their own. The .torrent bytes stay in memory, and the freed table was a copy of them (`Session.pieceHash`).
- After a check that found a wrong piece varuna drops its peers, because the protocol cannot take a piece back. qBittorrent came back after about 60 s.
- The simulator checked only what daemons download. It now has a peer that asks daemons for blocks and compares them (`bad-block-sent`).

## Remaining Issues

- A request for a wrong piece gets no answer. varuna does not have the reject message of BEP 6.
- A piece is checked once. If the disk damages it later, varuna sends it, as it does for every other torrent.
- Adding many torrents whose files must be checked made the API wait for up to a second. Fixed since, see [2026-12-24-check-pause.md](2026-12-24-check-pause.md).
- The database has version 5, so an older varuna refuses it.
