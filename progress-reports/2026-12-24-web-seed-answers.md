# Web seeds that redirect, ignore ranges or lack a file

## Redirects

The HTTP executor follows 301, 302, 303, 307 and 308 (`followRedirect` in `src/io/http_executor.zig`). Web seeds, trackers and torrents added by URL all use it. The own code of torrents added by URL is gone. `varuna-ctl` does not follow any (`max_redirects = 0`): a POST must not turn into a GET that seems to work.

- Relative and absolute targets work. After five redirects the request ends with `error.TooManyRedirects`, which also ends loops.
- `Range` and the other headers stay. The cookie is dropped when scheme, host or port change. A login in a URL is never sent, as before.
- POST becomes GET after 301, 302 and 303, and stays POST after 307 and 308.
- From https to http is allowed, as in libtorrent and curl. The pieces are checked by their hashes. A tracker that uses https and sends us to http decides itself to show the announce.
- The redirected request waits in the queue of the new server, so the limits per server hold there too. It can be cancelled there. Each step has its own timeout of 30 seconds.
- The page around a redirect or an error is thrown away. Up to 64 KB are read, to keep the connection. For a longer one the connection is closed.

**Home network.** A public server could make the daemon send requests to the router or to other services at home. Like libtorrent (`ssrf_mitigation`), varuna refuses to connect to a local address after a redirect from a public one. It checks the address of the connection, not the name, because the server controls its names. A chain of redirects cannot hide it, and neither can an open connection in the pool. Two rules of libtorrent are left out, because they are not about redirects: no query string for web seeds in the local network, and only `/announce` for trackers on loopback.

**The place is remembered**, one for each web seed, so many files need no more memory:

- If the target ends with the name of the file in the torrent, everything before it is used for the other files too. archive.org redirects like this. libtorrent asks the seed itself about each new file.
- Otherwise it is used for the next ranges of the same file.
- After any failure there, the seed itself is asked again. If the guess for the other files was wrong, varuna does not guess again for this seed.

## Servers that ignore `Range`

`Job.accepts` looks at status and headers before the body is read. A 200 is right when the range is the whole file. Any other 200 ends the request at once. A body that is longer than the range is an error, so nobody can send gigabytes.

The first wrong answer for a file is a failure, and the seed is asked again after 5 seconds, because a cache on the way may be the reason. After the second one the file counts as missing. So such a server still gives all small files of a torrent.

## Missing files

A 404, 410 or 416 costs only the pieces of that file on that seed (`WebSeed.has`, one bit for each piece, allocated at the first missing file). Peers and other seeds give them. The seed is disabled when no piece is left. A missing file is asked for once. After ten missing files in a row without one good piece there is a pause of 5 seconds, then 10, up to 5 minutes.

## Tests

- `tests/redirects_test.zig`: the executor with four servers on a simulated network, two public, one at home, one on loopback.
- `tests/web_seed_files_test.zig`: mirrors with the same and with other names, a mirror without some files, whole files only, one missing file, all files missing.
- `tests/tracker_announce_test.zig`: an announce follows a redirect.
- `test-web-seed-e2e` has a server that redirects and one that ignores `Range`.
- 23 new entries in `tests/mutants.zon`, all caught.

Thirteen of these tests failed on 5d15b7e.

## Learned

- `slot.address` was not set for a connection from the pool. The check for local addresses needs it, so the pool keeps it now.
- The simulated downloads gave the executor its clock too late, so requests timed out after a jump of time.

## Not done

- **BEP 17** (`httpseeds`): shown in the API, not used.
- **Pipelining.** Three connections with one request each get at most three small files in one round trip. 5,000 files of 2 KB from a server that answers after 20 ms need at least 33.3 s, and took 35 s. With k requests in a row on each connection, the waiting is divided by about k: with 5, as in libtorrent, about 7 s. Large files gain nothing. It needs a queue of requests for each connection in the executor, and an answer for what happens to the others when one fails.
- A file that is missing on a seed is asked for again only after a restart.
