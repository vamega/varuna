# Two Leftovers of uTP for Magnet Links

- **The download starts where the metadata came from.** A magnet link learns which peers take a connection over uTP, but the download began
  with TCP again, and a peer without a TCP port cost up to 3 seconds more. The fetch now keeps these peers
  (`src/io/metadata_handler.zig:262`), the session passes them on
  (`PendingPeer`, `src/daemon/torrent_session.zig:537`), and the first dial goes over uTP
  (`dialOverUtpFirst`, `src/io/peer_candidates.zig:96`). If uTP fails then, the next dial is over TCP after
  the usual 30 seconds. The settings for outgoing TCP and uTP go first, as before.
- **`peers_half_open` counts metadata connections.** The limit `max_half_open` did that already. Only the number that the API shows was wrong,
  and it was always 0 for a magnet link without metadata. Both now use `halfOpenCount` (`src/io/event_loop.zig:1175`).

## Learned

- The count of metadata connections is not a number that goes up and down. It is taken from the states of the slots each time, so a
  connection cannot give its place back twice or never. A test covers each end: success, refusal, reset, timeout, ban, the end of the UDP
  socket, removal and shutdown.

## Left

- What a fetch learned is lost when the user pauses the magnet link during it, and after a restart of the daemon. The first dial is then
  over TCP, as before.
