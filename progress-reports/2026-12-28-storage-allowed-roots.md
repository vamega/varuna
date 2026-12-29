# Optional storage roots

`[storage] allowed_roots = ["/mnt/ssd", "/mnt/hdd1/movies", "/mnt/hdd2/tv"]`
restricts torrent data. An empty list preserves existing behavior. Use absolute
paths without symlinks, dot components, duplicate separators or trailing slashes.
Create each root before starting the daemon. Set `data_dir` (`download_dir`)
and any `temp_path` (`temp_dir`) under these roots. TOML and saved defaults
are checked separately, including existing intermediate directories. Missing
subdirectories are allowed. The database and log locations remain independent.

- `src/config.zig:319`, `src/main.zig:187`, `src/storage/path_confinement.zig:51`:
  the TOML arena owns the names. A separate instance of the selected backend
  pins the directories until all sessions and the shared loop have shut down.
  Preference edits wait for a directory probe on that instance.
- `src/io/io_interface.zig:271`, `src/io/real_io.zig:650`,
  `src/io/posix_file_pool.zig:783`: Linux requires `openat2` beneath a pinned
  descriptor with links disabled. Darwin opens each component with `O_NOFOLLOW`.
  The actual startup opens probe this capability; failure stops startup.
- `src/storage/path_confinement.zig:138`, `src/storage/writer.zig:115`,
  `src/io/data_files.zig:214`: leaf-only checks missed intermediate links.
  Directory operations now hold verified parents through completion, including
  both sides of a rename, rollback, alias checks and restart cleanup. Data
  file pool misses repeat the confined open before verifying inode identity.
- `tests/io_backend_parity_test.zig:1307`, `tests/api_native_preview_test.zig:522`:
  exercise redirected ancestors, root replacement after startup, simulated
  EXDEV and rejected API requests. The syscall scenario uses confined
  downloaders and a two-root move. Only the traced test daemons run with
  `MALLOC_ARENA_MAX=1` to avoid glibc 2.44's procfs read during thread
  teardown. The syscall rules are unchanged.

For AutoTMM, validate category-derived paths before changing torrent settings,
then use `SessionManager.startMoveJobLocked` (`src/daemon/session_manager.zig:2714`).
Previews and add requests check names; actual filesystem operations enforce
containment again. Free-space reporting and the preflight when a skipped file
becomes wanted use the selected root's filesystem (`src/storage/disk_space.zig:8`).
Configure a separate root for a nested mount to report its own free space.
