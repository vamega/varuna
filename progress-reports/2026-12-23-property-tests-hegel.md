# Property Tests With Hegel

`zig build test-properties` checks 32 properties of the parsers, the stores and the connection code with generated input. A failing input is shortened, and the message says how to repeat it. Why Hegel: `DECISIONS.md`.

## How It Works

- **`build/properties.zig`**: its own test binary, the only one that links `libhegel`. `nix develop` provides the library through `VARUNA_LIBHEGEL`; without it the step prints `SKIPPED the property tests` and passes. A cross build skips them too, unless `-Dlibhegel=PATH` is given.
- **Inputs per property**: 100 in `zig build test`, 2,000 in `verify`, 5,000 in `verify -- --full`; `-Dproperty-cases=N` for any other number. Six slow properties (`checkSlow`) get a fiftieth of that, but at least 100.
- **`tests/properties/harness.zig`**: `check(@src(), property)` runs the cases in a child process. `call(tc, max_bytes, f, args)` runs the code under test with a memory limit. A panic, an endless loop, a leak or too much memory is then an ordinary failure.
- **Generators** (`inputs.zig`, `torrents.zig`): rude on purpose. Names with quotes, control bytes and bytes that are not UTF-8, numbers at the edges of their type, repeated keys, lengths that lie.

## Properties

- `bencode.zig`, `text.zig`: round trips, JSON and URL escaping, agreement between the bencode parsers.
- `torrents.zig`: a torrent (v1, v2, hybrid) parses to what was written; the info-hash is that of the parsed dictionary; each byte of each file has one place; the v2 hashes of a torrent that we make are those of its pieces; no file leaves its folder.
- `links.zig`: magnets, URLs, redirects, announce and scrape URLs.
- `parsers.zig`: no parser of foreign bytes crashes, hangs or takes unbounded memory.
- `bans.zig`, `store.zig`: compared with a simple model, across a reopen.
- `fragments.zig`: HTTP client and server, MSE and the peer wire mean the same in pieces of any size.

## Bugs Found And Fixed

- **An address in a banned range was not banned** if a shorter range started later inside the longer one (`src/net/ban_list.zig`). This is normal in filter files.
- **Manual IPv6 bans and ranges were lost** when the preferences were saved.
- **P2P filter lines with IPv6** were read wrong (`src/net/ipfilter_parser.zig`).
- **A second request that comes at once garbled the first** in the WebAPI server (`src/rpc/server.zig`, `dropRequest`).
- **A passkey with a slash in the query** gave no scrape URL, or a wrong one (`src/tracker/scrape.zig`). A `?` behind a `#` was taken for the start of the query, there and in `src/tracker/announce.zig`.
- **An upload with a parameter after the multipart boundary** was refused (`src/rpc/multipart.zig`).
- **`+5`, `1_000` and `--1` counted as bencode integers** in three parsers.
- **A peer that asked for zero bytes was disconnected**, unless another answer went out with it (`src/io/buffer_pools.zig`, `advance`).

## Open

- There is no comparison with qBittorrent.

## What Was Learned

- The first long run took 14 minutes for 2,000 inputs, nearly all of it in five properties: 5 to 180 ms for each input, against 0.1 ms for the others. The store waited for the disk, so its files are in `/dev/shm` now. 5,000 inputs take about 40 s on x86_64.
- With 100 inputs, five seeded bugs were found only by luck. The generators now make those cases often. Refused redirects were not checked at all.
- That run also found a false expectation in the peer property, once in about 20,000 inputs: a `cancel` right behind its request stops the answer, one that comes later does not.
- Shortening repeats the property thousands of times. A property that takes 5 ms is fast when it passes and takes minutes when it fails.
- Memory that a completion uses must outlive the event loop in tests too: the loop still delivers while it ends.
