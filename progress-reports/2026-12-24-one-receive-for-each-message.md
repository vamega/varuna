# One receive for each message

## What changed

- A TCP peer connection received the length of a message, then the message. Each step was an operation of its own, and a chain of single operations needs an `io_uring_enter` for each.
- Now the receive for a message also asks for the 4 bytes after it, which are the length of the next one (`submitBodyRecv` in `src/io/protocol.zig`). If they came, the next receive is for the next message at once (`continueHeader` in `src/io/peer_handler.zig`). If only some came, the rest gets a receive of its own, as before.
- Bytes are decrypted in the order in which they arrive, so encryption needed no change. The handshakes still receive exactly what they need.
- The buffers for messages have room for 4 more bytes (`acquireBody` in `src/io/event_loop.zig`). A block fits in a pooled buffer as before, because the pool already had room for the length of a sent block.
- uTP is as before. It copies from packets and has no receive for each message.
- `perf-history` prints enters and receives for each block, counted with perf.
- `SimHasher` keeps the loop awake while it delays a result.

## Numbers

Release build, 256 MiB over plain TCP, both daemons on the same four performance cores, 7 runs each, measured in the order before, after, before, after:

| | before | after | before | after |
|---|---|---|---|---|
| Receives for each block, seeder | 2.00 | 1.18 | 2.00 | 1.27 |
| Receives for each block, leecher | 2.01 | 1.01 | 2.01 | 1.01 |
| Enters for each block, seeder | 2.05 | 1.22 | 2.04 | 1.31 |
| Enters for each block, leecher | 2.02 | 1.03 | 2.02 | 1.02 |
| CPU of the seeder, s/GB | 0.86 | 0.75 | 0.86 | 0.67 |
| CPU of the leecher, s/GB | 2.31 | 1.97 | 2.27 | 1.90 |

The machine did other work, so the throughput (191, 477, 270 and 624 MiB/s) says little. Memory did not change.

The seeder saves less, because requests come in small groups. After the last of a group there is no next length yet.

## Tests

- `tests/peer_rules_test.zig`: a stream of messages needs one receive for each.
- `tests/peer_rules_test.zig`: every message arrives, wherever the network cuts the stream. Random messages, plain and encrypted, with lengths around the ends of the small and the pooled buffer, and with cuts around the end of each message.
- `tests/io_backend_parity_test.zig`: an empty `flush` does not enter the kernel.

## Left

- Several messages in one receive would need a buffer for each peer and a copy of each block.
