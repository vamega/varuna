# One Path for TCP and uTP

## What Changed

- **Shared steps.** `src/io/peer_steps.zig` holds the steps of a connection from the BitTorrent handshake on: the handshakes, the framing of messages, and what is sent after what. TCP and uTP had a copy each. They differ in two places now: only TCP submits a receive (`receiveMore`), and a message over uTP counts as sent at once (`sentAtOnce`).
- **Bug: messages lost after a keep-alive over uTP.** `deliverUtpData` dropped the rest of a packet after a keep-alive. The next message was then read from its middle. The property test for streams in pieces (`tests/properties/fragments.zig`) found it as soon as it covered uTP.
- **Super-seeding.** It worked only for inbound TCP peers.
  - It works over uTP and for peers that we dial, too (`src/io/have.zig`, `startSuperSeeding`).
  - It is on again after a pause or a restart. Before, only the API said so (`applySuperSeeding` in `src/daemon/torrent_session.zig`).
  - Turning it off tells the peers the pieces that they were not shown. Before, they never learned them.
  - A torrent with missing pieces sends its bitfield. Before, it offered pieces that it did not have.
  - Two pieces are shown at a time, as in libtorrent. A peer that has them already is shown others.
- **HAVE for a piece that the peer has.** We did not send it. A varuna that super-seeds waits for it, so by the code a varuna leecher would stop after its first piece. We send it now, except to a peer that has everything. libtorrent does so by default (`send_redundant_have`).
- **uTP dials again for a new MSE key**, once, as TCP does (`redialForNewKey`). See `2026-12-24-one-dial-in-256.md`.

## Evidence

Three rounds of `perf-history` in turns, five transfers each, on the same four CPUs. "Before" is integration at f9905a1, "after" is the commit with the shared steps.

| Per 16 KiB block over TCP | Before | After |
|---|---|---|
| `io_uring_enter`, leecher | 1.02 to 1.03 | 1.02 |
| `io_uring_enter`, seeder | 1.23 to 1.44 | 1.32 to 1.45 |
| CPU of the leecher, s/GB | 1.83, 1.49, 1.49 | 1.79, 1.60, 1.42 |
| CPU of the seeder, s/GB | 0.71, 0.60, 0.60 | 0.67, 0.60, 0.56 |
| Throughput, MiB/s | 616, 760, 760 | 782, 769, 922 |

The ranges of the seeder overlap. How many blocks it sends at once depends on the load of the machine. The first "before" round ran under a higher load (23) than the others (3 to 6).

New end-to-end checks: `seed-super` and `seed-super-utp` in `test-qbittorrent` (with a restart in the middle), and `super-seed` in `test-scenarios`.

## Remaining Issues

- The uTP and DHT socket ignores `network.bind_address`: `startUtpListener` always binds to all interfaces. `bind_device` is respected.
- The MSE steps still exist twice (`executeMseAction` and `executeUtpMseAction`).
- An outgoing uTP connection has no fallback to plaintext in the mode "preferred".
- Super-seeding does not count the pieces in the bitfield of a peer as spread, only those it announces later.
- A request for a piece that a peer was not shown is still answered.
