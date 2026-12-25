# Validation

The long and heavy correctness checks of zipir. They are development checks, run to close a piece of work and before a release; they are not part of the package and not what `zig build test` runs. This folder is its own Zig package that imports zipir by path, so every check sees only zipir's public module, as a dependent does. Nothing here is timed.

A failure found here becomes a small unit test in `tests/` before its fix is accepted. A check that could not run counts as incomplete, never as passed.

## Running

From this folder:

```sh
zig build check                     # seed: seconds; what CI runs
zig build check -Dbudget=full       # the contract suites at the size each long property was written for
zig build check -Dbudget=long       # the suites past the size they were written for
zig build suites -Dbudget=full      # only the contract suites
zig build fuzz                      # the fuzz targets over their seed inputs
./fuzz.sh --self-check              # proves the fuzzer finds a planted crash on this toolchain
./fuzz.sh 300000                    # a coverage-guided campaign in ReleaseSafe; fails if any target crashed
FUZZ_FILTER='bgzf files' ./fuzz.sh 2000   # one target only (any part of its test name)
```

`-Dbudget` sets the size of every check:

- `seed` builds the contract suites and runs the fuzz targets over their seed inputs only.
- `full` runs the contract suites of `tests/` at full scale: the same test files `zig build test` runs, with every long property at the size it was written for instead of the bounded size that keeps `tests/` quick.
- `long` runs them past that size, as a campaign.

Run heavy budgets under a memory and CPU cap, for example `systemd-run --user --scope -p CPUQuota=400% -p MemoryMax=4G zig build check -Dbudget=long -j4`.

## Checks

- `suites`: the contract suites `gzip`, `zlib`, `deflate`, `bgzf`, `tar`, `reader`, `writer`, `checksum`, `zstd`, `lz4`, and `snappy` from `tests/`. A test that is bounded in `tests/` takes its sizes from `support.pick(unit, full, long)`; this package compiles it at `full` or `long`.
- `fuzz`: coverage-guided targets over the public parsers and codecs (`fuzz.zig`). The buffers that the targets for decoders, slices, blocks and tables give out end at a page without access, so a byte read or written past one ends the run, also in the unchecked copy and lookup loops. Any bytes, read sizes, and buffer sizes end within the output limit or in a documented error, for the reader of every format, `bgzf.scan`, the `.gzi` reader, and the tar reader; the slice decoders agree with the readers, also on any bytes placed as the one compressed block of a zstd frame, which takes the fuzzer straight to the literals, sequences, and table descriptions; a BGZF block, damaged or not, decodes the same through `decodeBlock`, `decodeBlockInto`, and the gzip reader; zipir and `std.compress.flate` give the same bytes wherever both decode a damaged raw DEFLATE stream; every compressor round-trips any plaintext at every preset and write size; any bytes given to the bare-block decoders of LZ4 and Snappy end within the room or in a documented error, and as plaintext they come back from the block encoders at every preset; a zstd frame of several blocks, built from fuzzer-chosen sections of noise, repeated text, records and copies, round-trips at `even` and `dense` through the slice decoder and the reader, which reaches the cutting of blocks into parts; a BGZF file of one to six blocks, each of a fuzzer-chosen decoded size up to past the 65,536-byte limit, decodes whole or fails with `BlockTooLarge`, and agrees with the gzip reader; a tar archive built from fuzzer-chosen entries in every encoding the reader parses (`fuzz_tar.zig`: ustar names and prefixes, GNU long names, pax records, base-256 numbers, the three magics, every ending) reads back as its model or fails with the model's error, and a damaged one ends in a documented error, with a seeded sweep that fails unless every encoding was generated. Campaigns need ReleaseSafe (Zig 0.16.0's fuzz mode does not build in Debug), and the runner exits 0 even when a target crashes, so run them through `fuzz.sh`, which reads the log and the saved input. `fuzz.sh --self-check` builds only a target with a planted crash and fails unless the campaign finds it; run it before trusting a campaign on a new toolchain. `fuzz.sh` stops a campaign that is not done after 15 minutes and counts it as failed, so size one by its run count. Targets differ in speed by orders of magnitude (the BGZF-file target compresses up to six blocks per run).
