# Native macOS integration test fixtures

## What changed and why

- Reduced the long web-seed path fixture to three 255-byte components. The escaped URL remains above 2,048 bytes, while the native path fits macOS limits. The test asserts that URL length before transferring.
- Kept pooled storage fault-injection coverage on Linux. On non-Linux, the test checks the documented unsupported result and verifies there are no open files, simulator loans, or created data files.

## What was learned

The web-seed failure happened in manifest path validation before URL generation. The storage failure came from the pooled initializer's deliberate non-Linux guard; the regular initializer still reaches the injected tick failure on macOS.

## Follow-up

The native Mac run covers the unsupported pooled branch. Run the same focused storage test on Linux to exercise its pooled injected-failure branch.

## Code references

- tests/web_seed_files_test.zig:78
- tests/storage_writer_test.zig:153
- src/storage/writer.zig:141
