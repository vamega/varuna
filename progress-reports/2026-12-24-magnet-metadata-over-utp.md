# The Metadata of a Magnet Link over uTP

The metadata fetch knew only TCP. A magnet link whose peers have no open TCP port
never started, and with `utp_only` the fetch used TCP although the user forbade it.

## The rules

- A peer is asked over TCP first. If there is no connection, it is asked over uTP,
  after the peers that nobody has asked yet. `utp_only` uses no TCP, `tcp_only` no uTP.
- A peer that hangs up during the MSE handshake is asked without encryption over the
  same transport, if the mode allows that.
- The connections count for `max_connections` and `max_half_open`, and leave less room
  for peers. But a fetch that has no connection may always open one. So a full daemon
  can have up to 16 connections more than its limit, one for each fetch.
- A banned peer is not asked, and a ban ends its connection.
- While `source.trouble` is set nothing is dialed and the fetch does not end. A
  connection that ends meanwhile says nothing about the peer, which is asked again.
- A fetch starts the UDP socket if there is none, as peers do. It does so in `tick`,
  because a dial can happen in the callback of an operation. If there can be no socket,
  the dials over uTP fail.

## Slots that are used again

A uTP connection that starts right after another one ended gets the same slot. The
early packets of the old one are freed then, but the loop in `handleDatagram` still
had slices of them. This was no bug before this change: 187 such slices reached
`deliverUtpData` in an experiment, and no byte of them was read. After a redial the
peer is `.connecting`, where `receiveRoom` gives no room, and leaving that state takes
another packet. But this depended on the state alone, and a fetch dials the next peer
as soon as a connection ends. Now `UtpManager.generations` tells whether it is still
the same connection. `utpTick` looks again whether a connection in its list has really
timed out.

## Tests

- `tests/metadata_utp_test.zig`: event loops as peers, with all encryption modes, a link
  with only a v2 hash, both sides of the limits, bans, trouble with the network, and
  the end of the UDP socket.
- `src/io/utp_handler.zig`: the bytes of an old connection, and another MSE key.
- The simulator uses magnet links again when seeds take no TCP (`utp_metadata`). The
  short list of seeds in `build.zig` is new.
- The scenario `bind-settings` expected metadata over TCP from a daemon with
  `utp_only`. Now it expects that no peer is dialed over TCP.

## Left

- After the metadata, the peers are dialed over TCP first again, although the fetch
  knows which of them answered over uTP. That costs up to one TCP time limit.
- `peers_half_open` in the diagnostics does not include metadata connections.

Code: `metadata_handler.zig` (`fillSlots`, `nextDial`, `retryAfter`),
`utp_handler.zig` (`deliverUtpData`, `findFetchByUtpSlot`), `event_loop.zig`
(`hasRoomForConnection`, `tickMetadataFetches`).
