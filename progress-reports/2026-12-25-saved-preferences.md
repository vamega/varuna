# Preferences across daemon restarts

The daemon saves WebAPI preference patches in SQLite. Schema version 6 adds a
row for each overridden field. The existing store writer commits the changed
fields together and applies requests in submission order. When the request
includes a ban list, the normalized list is part of that commit. TCP and uTP
options are saved as one effective transport setting, so an older setting
cannot override a newer alias on restart.

Startup reads the saved settings before configuring peer and tracker sockets
or restoring torrents. Saved fields take precedence over TOML fields. Fields
with neither source use the built-in defaults. The daemon tracks those origins
per field, including fields explicitly set to their default value in TOML.
A live API update records whether a save is pending or has committed. An
in-memory database keeps settings for the current run.

The WebAPI waits asynchronously for a successful commit. If persistence is
unavailable after the change takes effect, it responds with HTTP 503. A queued
patch can still commit after its HTTP reply times out. A successful reply
retains its original body and Content-Length framing. See
`src/rpc/preference_response.zig` for response handling.

The regression tests reopen the database after two sparse patches and check
that omitted fields survive. The real restart test checks that both
`app/setPreferences` and `transfer/setUploadLimit` survive a kill immediately
after their success responses. These tests passed, along with the preference
origin test, simulation replays 16 and 462, and `zig build test-syscalls`.

- Startup overlay and explicit TOML fields in `src/config.zig:481` and
  `src/main.zig:155`.
- Canonical values, writer submission and origin lookup in
  `src/daemon/session_manager.zig:484`.
- Durable rows and migration in `src/storage/torrent_store.zig:272` and
  `src/storage/schema.zig:72`.
- Tests in `tests/torrent_store_test.zig:132` and
  `src/automation/restart.zig:120`.

Follow-up work for the native API includes effective and configured values,
an operation to clear a saved override, and a way to opt into temporary
updates.
