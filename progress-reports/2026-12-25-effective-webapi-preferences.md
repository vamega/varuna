# Effective WebAPI preferences

`app/setPreferences` now changes the new-torrent default directory, incomplete directory settings, global peer connection limit and peer encryption policy. Listener and interface changes go through the daemon's checked network reconfiguration. The HTTP server defers preference updates out of I/O callbacks so that rebinding can drain its completions without another preference change interrupting it. A failed network change leaves the other preferences in the same request unchanged.

Paths must be absolute, contain no NUL bytes and fit the platform's path and component limits. Enabling the incomplete directory requires an explicit path. A new default directory applies to later adds and clears the cached free space for the previous path. A slow client can finish its `app/defaultSavePath` response after another client changes the path. The response owns its bytes.

The connection limit applies to new admissions, with the existing per-torrent and peer-slot bounds. The qBittorrent API uses `-1` for no global cap, including requests with a nonpositive value. Encryption values `0`, `1` and `2` select preferred, required and disabled peer encryption policy respectively.

`app/preferences` reads the daemon's peer address and interface, port, per-torrent and global limits, DHT enabled flag, transport and TCP listen backlog. The legacy protocol field can describe TCP, uTP or both. The directional fields describe all supported combinations. Varuna's backlog is 128, which differs from qBittorrent's default of 30.

Focused validation passed with Zig 0.17.1 in `nix develop` using `zig build test-api -j2`, and the qBittorrent 5.1.4 comparison passed. The regression changes paths while a prior response is live, checks actual admission against a new connection limit and verifies effective readback. Restoring the old DHT readback made the regression fail. Invalid paths, mode and limits leave unrelated fields unchanged. DHT can be enabled at runtime when the engine was initialized.

- Preference reads, staging and application in `src/rpc/handlers.zig:640,710`
- Storage preference lifetime in `src/daemon/session_manager.zig:616` and `src/rpc/handlers.zig:1690`
- Effective values and invalid requests in `tests/api_endpoints_test.zig:709,773`
