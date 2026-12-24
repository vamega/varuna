# Web seeds and torrents of many small files

## The problem

A web seed request had room for 16 files (`max_ranges`). If the chosen run of pieces touched more, the daemon gave the pieces back, counted a failure of the seed, and chose the same run again. It never sent a request. After ten rounds the seed was disabled. With the default request size of 16 MB this hit most torrents of small files: 5,000 files of 2 KB stayed at 0 % without one HTTP request.

Three more faults came up:

- **Wrong bytes were asked for again at once.** The seed counted as good when the bytes arrived, before they were hashed. From a server with one wrong file of 20 MB, varuna made 3,135 requests in 20 seconds.
- **A disabled seed came back.** A 404 disables a seed, but the next request that ended changed its state again.
- **Requests that failed side by side counted as several failures**, so a short outage disabled a seed after four rounds instead of ten.

A file with a URL of more than 2,048 bytes could not be fetched either. A few nested folders with names in Chinese are enough, because each character takes nine bytes.

## The change

- `FileRanges` (`src/net/web_seed.zig`) walks over the files of a run and gives one range at a time. It needs no memory for each file. Files of zero length and padding files are left out.
- A run asks for three files at a time and for the next one when an answer is there (`continueRun` in `src/io/web_seed_handler.zig`). Three is also the limit of connections to one server.
- A run takes no more pieces when it has 64 files, because a failure costs the whole run. One piece may have more.
- After a failure the run asks for nothing more. When the requests that still run have ended, its pieces are free for peers.
- `markVerified` and `markWrong` tell the seed what the hash says. Only a right hash ends a row of failures.
- The HTTP executor can use a URL that the caller keeps (`Job.initKeepingUrl`), of any length.

## Measured

A local Python server and the daemon on the same machine (aarch64, io_uring), 5,000 files of 2 KB, from the add until 100 %. "Small requests" means pieces of 16 KB and `web_seed_max_request_bytes = 16384`, the only way that worked before.

| | before | after |
|---|---|---|
| pieces of 64 KB, default settings | never (0 requests) | 1.4 s |
| pieces of 1 MB, default settings | never | 1.8 s |
| small requests | 1.5 s | 1.5 s |
| small requests, server waits 20 ms | 34.5 s | 35.1 s |
| pieces of 64 KB, server waits 20 ms | never | 35.2 s |
| one file of 200 MB | 0.3 s | 0.3 s |
| wrong bytes, requests in 20 s | 3,135 | 6 |

All 5,000 requests used three connections. With 20 ms for each answer, three at a time need at least 33.3 s, so the connections are never idle for long.

## Tests

- `tests/web_seed_files_test.zig`: hundreds of files in a piece and in a run, empty files, padding, v2, skipped files, a long URL, a missing file, errors with a peer that helps, and wrong bytes. All of them failed before.
- `src/net/web_seed.zig`: the ranges of every possible run of a small torrent.
- `test-web-seed-e2e` has a torrent of 302 files.
- Eight new entries in `tests/mutants.zon`.

## Not done

- Only more requests at a time would make small files from a distant server faster. HTTP pipelining over the three connections would do that without more connections.
- BEP 17 (`httpseeds`) is read and shown in the API, but nothing is downloaded from such a seed.
- A redirect is not followed, so web seeds that answer with one fail (archive.org does this).
- A server that ignores `Range` and sends the whole file (200) is refused, even if the whole file was wanted.
- A 404 for one file disables the seed for the whole torrent.
