# Complete transfer memory and locality work

The requested changes were implemented in the recommended order in isolated
worktrees and fast-forwarded into local main. Production now reuses encrypted
TCP batches, single-span recheck buffers, disk records and adaptive download
payloads. Hash results use bounded queues. Direct TCP placement and kernel
SENDMSG_ZC were benchmarked as patches and remain experiments because their
measured CPU and throughput regressed. Shared uTP DATA packets are in
production with explicit lifetime ownership. The shutdown recheck fix was
merged before uTP integration. See [the shutdown report](2026-12-26-recheck-shutdown.md),
[direct receive](2026-12-26-direct-receive.md),
[receive lookahead](2026-12-26-receive-lookahead.md),
[shared uTP](2026-12-26-shared-utp.md), and
[SENDMSG_ZC](2026-12-26-sendmsg-zc.md).
Earlier per-change reports cover the first five improvements.

The final integrated worktree passed `zig build verify -- --full` with
45 checks in 1,109 seconds. This includes the syscall audit, simulator,
large transfers, and 33 qBittorrent interoperability cases. A separate
`sim-daemon-long` run passed 778 seeds and 120 hours of virtual time.
The standalone `zig build test` repeat passed. Four uTP mutations and
the updated recheck ownership mutation were caught. The raw aggregates
and trial driver are saved locally in
`perf/output/transfer-01a2b3b5/measurements.tar.gz`. The host was
busy during timing runs. The small uTP throughput difference remains
uncertain. On loopback the zero-copy trial fell by 57.5 percent and
all logged sends were copied by the kernel.

The [safety handoff](2026-12-26-handoff.md) was completed separately.
Its peer removal, deferred cache ownership, pending wait, shutdown drain,
simulated loan coverage, and persistence rejection fixes are recorded in
the [async lifetime completion report](2026-12-26-async-lifetimes-completion.md).
The duplicate recheck change was reconciled with the fix already on main.
