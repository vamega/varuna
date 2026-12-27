# Piece limits, allocation failures and client panics

A review with Z3 models and allocation-failure tests found five groups
of faults in `src/torrent/`, `src/net/` and `src/tui/`. Each has a test
that failed before its fix, and a mutant in `tests/mutants.zon`, except
for the terminal client, whose tests `test-mutants` does not run.

## Piece length and block count

`blocks.Geometry.blockCount` rounded up with `piece_size + block_size - 1`
in a `u32`, which wraps from `2^32 - 16384` on. The downloader counts the
blocks of a piece in a `u16` (`src/io/peer_policy.zig:269`), which fails
from `65535 * 16384 + 1` bytes on. 1 GiB is one block too many. The
parser accepted any `u32`.

- `blocks.blockCount(piece_size, block_size)` is `(piece_size - 1) /
  block_size + 1`, which cannot wrap.
- `metainfo.max_piece_length` is `65535 * 16384` (1,073,725,440). The
  parser returns `error.InvalidPieceLength` above it, for every load
  path of `Session`. A v2 or hybrid piece is a power of two, so its
  limit is 512 MiB. libtorrent stops at 32767 blocks; the limit here is
  the largest that the `u16` allows, so that no torrent is refused
  without need.
- The creator returns `error.PieceLengthTooLarge` for such a piece.
- A pure v2 torrent has no table that bounds its piece count: a file
  tree may claim any length. The count was checked only when the layout
  was built. The parser now returns `error.PieceCountOverflow` itself,
  and the sum is formed in a `u32` with checks.

## Ban list

`banIp` and `banIpStr` put the key in the table before they copied the
reason. A failed copy left an entry with an undefined value, and
`banIp` on a known address had freed the old reason before: `deinit`,
`listBans` and `unbanIp` then freed it again. The copy now comes first,
and the old reason is freed after the new one is in place.

`listBans` leaked the copy of a reason, and `listRanges` the text of a
start or an end, when a later allocation failed. Both still skip an
entry whose text cannot be allocated.

## PEX

`parsePexMessage` leaked the added peers when the dropped ones could not
be allocated, and reported a failed allocation of the bencode tree as
`error.InvalidPexMessage`. A received message now adds at most 200 peers
and drops at most 200 (`max_received_per_message`); the rest of a longer
list is ignored. BEP 11 asks for 50, libtorrent sends up to 100 in the
first message of a peer.

## Torrent creation and Merkle trees

- `emitFileTreeMulti` freed paths that it had not split yet when a
  split failed: a free of undefined memory.
- `hashPiecesParallel` leaked the buffer of a worker that could not
  start. All buffers now exist before the first worker starts and are
  freed in one place. The test lowers `RLIMIT_NPROC` to zero, so that
  no thread starts; it is skipped for root.
- `parseFileTree`, `MerkleTree.fromPieceHashesPadded` and
  `MerkleCache.init` leaked what they had allocated before a failed
  allocation.

## Terminal client

- Shift-Tab in the details pane added 2 to a `u2`.
- `std.json` takes `"nan"` and `"inf"` for a float, and
  `std.math.order` has no answer for NaN. Sorting by progress or ratio
  then reached `unreachable`. The store keeps only finite numbers, and
  the comparator puts NaN before every number.
- The details subtracted `amount_left` from `size`, which overflows at
  the limits of `i64`. The subtraction saturates.

## Learned

- `std.testing.checkAllAllocationFailures` lets every resize fail too,
  so `toOwnedSlice` always allocates and the second of two such calls
  can be made to fail.
- It reports a swallowed failure as an error. `listBans` and
  `listRanges` skip entries on purpose, so their test counts bytes with
  a `FailingAllocator` instead.
- `.zig-cache/mutants` is shared by all worktrees through the symlink
  of `setup-worktree`, so only one of them can run `test-mutants` at a
  time. A worktree with a `.zig-cache` directory of its own has its own
  lock.

## Remaining

- `src/io/peer_policy.zig:269` still casts the block count with
  `@intCast`. The parser makes the cast safe; the cast itself is in
  another change.
- `MerkleCache.finishJob` removes the job before it allocates the list
  of its requests. A failed allocation leaves the requests without a
  job.
- `BanList.clearSource` keeps an entry that it cannot note for removal,
  and `getBannedIpsString` skips one whose text cannot be allocated.
- This report is not linked from `AGENTS.md` yet: other changes in
  progress edit that file.

## Code

- `src/torrent/blocks.zig:9`, `src/torrent/metainfo.zig:11,177,233,277`,
  `src/torrent/create.zig:91,299`
- `src/net/ban_list.zig:129,161,298,327,342`
- `src/net/pex.zig:30,170,269`
- `src/torrent/create.zig:506,857`, `src/torrent/file_tree.zig:94`,
  `src/torrent/merkle.zig:41`, `src/torrent/merkle_cache.zig:79`
- `src/tui/model.zig:827,1063`, `src/tui/store.zig:117`,
  `src/tui/render.zig:781`
- `src/storage/writer.zig:819`: the only test with a larger piece. It had
  a piece of `2^32 - 1` bytes and now has the largest one that loads.
