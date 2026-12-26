# Measure kernel send zero-copy for TCP piece batches

The [patch](../perf/experiments/sendmsg-zc.patch) is an experiment on
the current production send path. It marks only vectored TCP piece
batches and checks the ring probe for SENDMSG_ZC. The first CQE records
the number of bytes accepted. The pending send and its owned piece
buffers live until the notification CQE releases the kernel's loan.
The patch logs both completion count and copy fallback count.
See `src/io/event_loop.zig:3941`, and the patched
`src/io/real_io.zig:330,555`, `src/io/ring.zig:129`.
The [Linux API](https://man7.org/linux/man-pages/man3/io_uring_prep_sendmsg_zc.3.html)
specifies the extra notification and the copied flag.

On this x86-64 loopback host, every logged notification had the
`IORING_NOTIF_USAGE_ZC_COPIED` flag. The kernel still sent the bytes
correctly. Across six measured trial transfers, 49,173–57,566
notifications were delivered for each GiB. All 12 benchmark files
matched byte for byte. The same 1 GiB v1 transfer method as the
[earlier measurements](2026-12-26-encrypted-batches.md) was used,
with one ABBA BAAB rotation plus four instrumented transfers.
Host load was 69–95 throughout, so exact timing should be repeated
when quieter. The size of the regression and the all-copied flags are
strong evidence against enabling this path on loopback.

| Build | Median throughput | Combined CPU | Seed / download peak RSS | Seed / download calls |
|---|---:|---:|---:|---:|
| Current sendmsg | 971 MiB/s | 2.450 s | 34.13 / 40.18 MiB | 18 / 118.5 |
| SENDMSG_ZC trial | 413 MiB/s | 2.835 s | 34.18 / 34.79 MiB | 856.5 / 111.5 |

The extra CQE and buffer loan also extend the lifetime of each send.
The apparent downloader RSS reduction comes with the slower send,
which changes how much data queues at once. It is not a demonstrated
memory saving. Keep the current production path. A physical NIC with
zero-copy support could behave differently. Benchmark it with the
same piece workload and inspect notification flags before deciding
whether to add an opt-in implementation. Zero-copy receive has
additional NIC queue and flow-steering requirements documented by
[the kernel](https://docs.kernel.org/networking/iou-zcrx.html) and was
not attempted on this shared host.
