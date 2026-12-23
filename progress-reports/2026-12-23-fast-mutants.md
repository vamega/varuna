# Faster Seeded Bugs

`zig build test-mutants` took about three hours for all bugs. It now takes 28 minutes on Nexus with the same three jobs, and 14 s for one bug that was caught before.

## Where The Time Went

Measured on Nexus at a load of about 15:

| Part | Time |
|---|---|
| Compile and link a test binary | 1 to 6 s each, 15 s for all eight |
| Run `tests/all.zig` | 250 to 330 s, of which only 100 s use the CPU |
| Run the property tests | 25 to 42 s, 32 s of them in one test |
| Run the unit tests of `src` | 22 to 33 s |

So compiling was not the problem. The tool waited for tests that could not see the bug. The module graph does not help to choose: nearly every binary contains all of `src`.

## What Changed

- `build/test_binaries.zig`: the step `test-binaries` installs the test binaries that `test` depends on.
- `src/automation/test_binary.zig`: runs chosen tests of such a binary, in a chosen order, and stops at the first failure.
- `src/automation/mutants.zig`, `guess`: the order is (1) the test that caught this bug last time, (2) tests that caught another bug of the same file, and the unit tests in that file, (3) every test, (4) `zig build test`.
- `tests/mutants-caught-by.tsv`: which test caught each bug. The tool writes it. Wrong, stale or missing lines cost time only.
- `confirm`: a test catches a bug only if it fails three times with it and passes three times without it, in turns, with the same seed. This is also the control run, so a test that is broken anyway or fails under load is no proof.
- A bug survives only if `zig build test` passes with it. If tests failed but none proves anything, the verdict is `UNSURE`. The same holds for a bug that nothing caught while the property tests could not run.
- Each scratch copy has its own Zig cache, because builds that share one wait for each other. The copies are removed at the end; they reach about 25 GB in a full run.
- A second run in the same worktree is refused, and the originals come from a copy, so that an edit during a run does no harm.

## Proof

Old and new gave the same verdict, by the same test, for 15 bugs in all subsystems (three of them seen only by property tests), and the same verdict for three artificial ones: no effect (survived), an endless loop (caught) and code that does not compile (`NO TEST`). The old tool took 56 minutes for these 18.

The first full run, with 15 lines in the list of catches, took 99 minutes. The second, with the full list, took 28. All bugs that it caught were caught by the test of the first run.

## Survivors

- `prefetched-pieces-stranded` survived in both runs. The test that caught it once, `a peer goes on with its next piece when another peer finished the current one`, passes with it now.
- `v2-empty-file-takes-a-piece` survives sometimes. Only the property `every byte of every file is in one piece, at one place` sees it, with 26 of 40 seeds.

## Follow-Up

- Fix the two tests above.
- A new bug in code without unit tests in its file runs up to all tests, 2 to 4 minutes. The slowest tests of `tests/all.zig` are three crash tests of the torrent store, 108 s together.
