# Separate storage for incomplete downloads

`temp_path_enabled` and `temp_path` provide the defaults for new torrents. A
`torrents/add` request can override them with `downloadPath` or disable staging
with `useDownloadPath=false`. A relative override resolves against the
configured incomplete directory, or the default save directory's `temp`
subdirectory. A torrent keeps its chosen incomplete directory across later
preference changes and restarts. A magnet saves the choice at add time and
chooses where to write once its metadata has arrived.

The first start looks for existing files at the final destination. If it finds
some, it checks and uses those files. Otherwise it saves the incomplete
location before creating files there. SQLite records the actual root, the
configured incomplete directory, and the planned final root separately.
Two concurrent torrents with different final directories cannot both claim
the same temporary file.
`save_path` in the WebAPI is the planned destination. `content_path` and
`root_path` reflect the actual storage location. `setLocation` retargets a
staged torrent without moving its incomplete files.

When the wanted pieces complete, the daemon uses the usual move job and its
recovery record. A failure leaves the job's reason visible on the torrent.
This relies on the same collision checks as other moves. An interrupted move
retains its target so that a restart can find the files already moved.
Finished torrents stay at the final destination when newly selected files
need downloading.

The property suite checks path selection with per-add overrides and
arbitrary resume-store transactions. The restore tests cover a blocked
database write, a successful restart from incomplete data, a crash between
files of a completion move, destination collisions, selective completion,
magnet metadata, and seeding data that already exists at the final path.
The filtered integration binary passed 10 tests. The two focused Hegel
runs passed with `-Dproperty-cases=300` each.
The daemon simulation now restores its default save path after a hostile
preference change. Seed 15 reproduced the model mismatch and passes with
the reset.
Per-category incomplete directories and changing the storage directory of
an existing incomplete download are separate follow-ups.

- Add-time path selection in `src/rpc/torrent_add.zig:15`.
- Persist-before-create in `src/daemon/torrent_session.zig:820,840,2317`.
- Completion transition in `src/daemon/session_manager.zig:3284`.
- Resume DB migration in `src/storage/schema.zig:72`.
- Recovery and lifecycle tests in `tests/restore_test.zig:375`.
