# macOS threadpool DNS E2E smoke

On macOS, the daemon-seed harness uses `localhost` for its local tracker URL so a hostname cache miss goes through the threadpool resolver. Other platforms retain `127.0.0.1`. The worker signals completion through the executor eventfd, and the transfer proves the tracker request resumed successfully.

On the authorized Mac, this passed:

```sh
mise exec -- zig build -j1 test-daemon-seed
```

The run created the torrent with `http://localhost:<ephemeral-port>/announce`, completed two local downloads, byte-compared both payloads, and stopped all daemon processes through the harness's graceful `SIGTERM` path. macOS selected the default `kqueue_posix` IO backend and the default threadpool DNS backend. No remote service or privileged network setup was used.

This checks a completed hostname lookup followed by normal daemon shutdown. It does not hold a DNS worker result pending during shutdown.

References: `src/automation/main.zig:1553`, `src/automation/harness.zig:19`, `src/io/http_executor.zig:508`, `src/io/http_executor.zig:536`, `src/io/dns_threadpool.zig:119`, `src/io/dns_threadpool.zig:353`.
