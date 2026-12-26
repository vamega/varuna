# Server preferences in varuna-tui

Press `P` from the torrent screen to read the daemon's effective preferences.
Use `[` and `]` to move between Storage, Speed, Queue, Seeding, Network and
Transport. Enter toggles a switch or opens a value editor. Enter in the
editor stages the new value. `w` applies the staged changes together, and
`r` reloads the effective values. Esc closes the screen after confirmation
if there are unapplied changes.

- The editor covers all 28 fields of `preferences.Update`. The UI checks
  coverage at compile time. It also displays the bound address, per-torrent
  peer limit, protocol summary and piece cache as read-only values.
- The client sends a sparse JSON patch in the WebAPI's form-encoded `json`
  field. Directional transport edits compose with the legacy uTP preset and
  bitmask. The manual ban list accepts pasted lines and validates addresses,
  CIDRs and ranges before replacing the list.
- A failed response can follow a live update, so the client reloads the
  effective values before the user retries. It keeps unapplied edits and
  shows the server's error. Persistence and startup prerequisites, including
  the DHT engine, remain governed by the daemon.

## Code references

- `src/tui/settings.zig:51` groups, validation and staging
- `src/tui/model.zig:1086` request and readback flow
- `src/tui/render.zig:971` settings screen
- `src/tui/model_test.zig:102` sparse updates and error handling tests
- `src/tui/harness/real_test.zig:250` pseudo-terminal test with a live daemon
