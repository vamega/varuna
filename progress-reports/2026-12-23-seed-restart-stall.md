# The `seed-restart` stall

`zig build test-qbittorrent -- seed-restart` failed in about half of the runs. There were two causes, and a unit test of the queue failed for a third reason.

## qBittorrent refuses the first connection after a restart

- qBittorrent reads at its speed limit. When varuna ends, 1 to 4 MB of its data still wait in the kernel, so qBittorrent sees the end of that connection late.
- The restarted varuna connects within that time. Its extension handshake names its listen port (`p`). libtorrent looks for a peer with that address and port, finds the old connection, and closes the new one (`peer_list::update_peer_port`, `src/peer_list.cpp`). `strace` showed the close 0.1 ms after the extension handshake was read, and the end of the old connection 68 ms later.
- varuna dials the peer again after 30 s (`src/io/peer_candidates.zig`). The test gives up after 25 s. With a limit of 60 s, as an experiment, all of 60 runs ended well, after about 6 s or about 35 s.
- The test now waits until qBittorrent lists no peer before it starts varuna again (`waitUntilAlone` in `src/automation/qbittorrent.zig`). The limit is still 25 s. 60 of 60 runs passed, where 29 of 60 failed before.
- A test in `src/io/event_loop.zig` holds the second attempt after 30 s.
- The wait is only for TCP. varuna does not end a uTP connection properly (the known bug `utp_close`), so qBittorrent would list that peer for longer than 30 s. The uTP cells are as before.

## varuna took an encrypted connection for plaintext

- An encrypted connection starts with a random key. varuna looked only at the first byte. When that was 0x13 (1 of 256 connections), it took the key for the plaintext handshake and dropped the peer.
- Now only the whole "\x13BitTorrent protocol" counts as plaintext, also when it arrives in parts (`classifyFirstBytes` in `src/crypto/mse.zig`, `.inbound_handshake_recv` in `src/io/peer_handler.zig`).

## The random queue test

- The test program fails with `--seed=0x834b4d05`, and with about 1 of 100 other seeds. A finished download takes the upload slot of a torrent that is still checked. A check cannot be stopped, so for that time one more upload runs than the limit allows. That is intended.
- The test now allows it (`mostRunning` in `src/daemon/queue_manager.zig`).

## Remaining

- One report says that a restarted varuna made no connection at all. It did not happen again in 260 traced or repeated runs, so its cause is unknown.
- After a quick restart, a libtorrent peer with unread data can be missing for 30 s. An earlier second attempt would help, but it would also reach peers that closed the connection on purpose.
