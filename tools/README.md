# zipir comparison tools

Status: **Active** (last updated: 2026-11-30)

These scripts build the peer codecs, fetch the test corpus, check every peer for correctness, and time peers against zipir. They are for maintainers. The published numbers in [`bench/`](../bench/README.md) come from its own engine, which builds and checks these same pinned peers; `bench.sh` times one peer quickly while it is being added. The zipir library and CLI do not use anything here.

Linux x86_64 only. Everything the tools produce is gitignored: peers under `tools/.local/` and `tools/bin/`, the corpus under `data/`.

## Quick start

```bash
tools/install.sh prime      # build or link the prime peers and the bgzip oracle
tools/corpus.sh             # fetch and derive every corpus file
tools/qualify.sh            # check the prime peers (sanity and small files)
tools/bench.sh --list       # show what bench would time, and run nothing
tools/bench.sh              # matched timing, then the report
```

The default everywhere is the _prime_ peers at their three _lane_ levels on the sanity and small files. That is the daily set. `--peers all --levels all --full` times every peer at every level on every file; it takes hours.

## Files

- `common.sh`: sourced by every script. Pinned versions, paths, the peer table loader, peer and level selection, corpus rows, shared options, and `tool_cmd`, the one place that knows each tool's command line.
- `peers.tsv`: one row per peer. Format, tier, levels, lanes, decode mode, the gzip checks that block qualify, and whether the adapter takes records mode.
- `corpus.tsv`: one row per category, class, format, and file (zstd has one row per level). A row is either a pinned download (size and SHA-256) or a recipe derived from the gzip row's plaintext.
- `install.sh`: builds or links peers and oracles, and checks installs.
- `corpus.sh`: fetches, derives, and verifies the corpus.
- `qualify.sh`: correctness checks per peer, with a receipt.
- `bench.sh`: matched timing with [Zebrac](https://github.com/eneskemalergin/zebrac) 0.6.2.
- `report.py`: the per-run facts table and Markdown summary.
- `build.zig`, `build.zig.zon`, `zig/`: Zig adapters. The zipir adapters import the repository as a path dependency, so they get the same CPU backend code as the library build.
- `c/`: the zlib API adapters (host libz, zlib-ng native API, libdeflate full buffer) and the libzstd API adapter.
- `rust/`: the flate2 and zflate adapters, and the zstd adapters (rust-zstd, zefiro, structured-zstd, zrip) in one package, with tracked `Cargo.lock` files.
- `go/`: the klauspost/compress zstd adapter, a Go module with a tracked `go.sum`.

## Peers

Versions are pinned in `common.sh`. Levels are on each tool's own scale.

| Peer                 | Version       | Format  | Tier     | Levels  | Lanes (fast, even, dense)     | Decode      | Origin                                        |
| -------------------- | ------------- | ------- | -------- | ------- | ----------------------------- | ----------- | --------------------------------------------- |
| `zipir-gzip`         | this checkout | gzip    | prime    | 1, 5, 9 | 1, 5, 9                       | streaming   | this repository, Zig adapter                  |
| `zlib-ng`            | 2.3.3         | gzip    | prime    | 0-7     | 1, 5, 7                       | streaming   | static `minigzip`, native instructions        |
| `igzip`              | 2.32.1        | gzip    | prime    | 0-3     | 0, 1, 2                       | streaming   | ISA-L CLI, static, no shim, no `-T`           |
| `std-gzip`           | 0.16.0        | gzip    | prime    | 1-9     | 1, 5, 9                       | streaming   | Zig standard library adapter                  |
| `libdeflate-gzip`    | 1.26          | gzip    | extended | 1-10    | 1, 6, 10                      | full-buffer | libdeflate CLI, static                        |
| `gnu-gzip`           | 1.14          | gzip    | extended | 1-9     | 1, 5, 9                       | streaming   | host `/usr/bin/gzip -n`                       |
| `pigz`               | 2.8           | gzip    | all      | 0-9     | 1, 5, 9                       | streaming   | host `/usr/bin/pigz -p1`                      |
| `flate2-miniz`       | 1.1.10        | gzip    | all      | 0-9     | 1, 5, 9                       | streaming   | Rust flate2, `miniz_oxide`                    |
| `flate2-zlib-rs`     | 1.1.10        | gzip    | all      | 0-9     | 1, 5, 9                       | streaming   | Rust flate2, zlib-rs 0.6.7                    |
| `zipir-zlib`         | this checkout | zlib    | prime    | 1, 5, 9 | 1, 5, 9                       | streaming   | this repository, Zig adapter                  |
| `zlib-ng-zlib`       | 2.3.3         | zlib    | prime    | 0-7     | 1, 5, 7                       | streaming   | zlib-ng native API, C adapter                 |
| `std-zlib`           | 0.16.0        | zlib    | prime    | decode  |                               | streaming   | Zig standard library adapter                  |
| `libdeflate-zlib`    | 1.26          | zlib    | extended | 1-10    | 1, 6, 10                      | full-buffer | libdeflate, C adapter, told the output size   |
| `system-zlib`        | 1.3.1.zlib-ng | zlib    | extended | 0-9     | 1, 5, 9                       | streaming   | host libz, C adapter                          |
| `zflate-zlib`        | 1.0.0         | zlib    | extended | 1-10    | 1, 6, 10                      | full-buffer | Rust zflate, told the output size             |
| `zipir-deflate`      | this checkout | deflate | prime    | 1, 5, 9 | 1, 5, 9                       | streaming   | this repository, Zig adapter                  |
| `zlib-ng-deflate`    | 2.3.3         | deflate | prime    | 0-7     | 1, 5, 7                       | streaming   | zlib-ng native API, C adapter, windowBits -15 |
| `libdeflate-deflate` | 1.26          | deflate | extended | 1-10    | 1, 6, 10                      | full-buffer | libdeflate, C adapter, told the output size   |
| `system-deflate`     | 1.3.1.zlib-ng | deflate | extended | 0-9     | 1, 5, 9                       | streaming   | host libz, C adapter, windowBits -15          |
| `zipir-bgzf`         | this checkout | bgzf    | prime    | 1, 5, 9 | 1, 5, 9                       | streaming   | this repository, Zig adapter                  |
| `bgzip-libdeflate`   | 1.24          | bgzf    | prime    | 0-8     | 1, 5, 8                       | streaming   | htslib `bgzip -@1`, static libdeflate         |
| `bgzip-zlib-ng`      | 1.24          | bgzf    | prime    | 0-7     | 1, 5, 7                       | streaming   | htslib `bgzip -@1`, static zlib-ng (compat)   |
| `zflate-bgzf`        | 1.0.0         | bgzf    | prime    | 1-10    | 1, 6, 10                      | full-buffer | Rust zflate, 65,280-byte blocks               |
| `zipir-zstd`         | this checkout | zstd    | prime    | 1, 5, 9 | 1, 5, 9                       | streaming   | this repository, Zig adapter                  |
| `zstd-cli`           | 1.5.7         | zstd    | extended | 1-11    | 1, 6, 11                      | streaming   | libzstd CLI, `-T1`, no zlib, lzma, or lz4    |
| `libzstd`            | 1.5.7         | zstd    | prime    | 1-11    | 1, 6, 11                      | streaming   | libzstd C API, static, C adapter              |
| `rust-zstd`          | 0.4.1         | zstd    | extended | 1-11    | 1, 6, 11                      | streaming   | Rust crate, no `parallel` feature             |
| `structured-zstd`    | 0.4.3         | zstd    | prime    | 1-11    | 1, 6, 11                      | streaming   | Rust crate, run-time kernels                  |
| `klauspost-zstd`     | 1.20.5        | zstd    | prime    | 1, 3, 6, 10    | 1, 6, 10               | streaming   | Go klauspost/compress, GOAMD64=v3             |
| `zrip`               | 0.8.24        | zstd    | prime    | -7 to 4 | 1, 3, 4                       | streaming   | Rust crate, encoder levels -7 to 4           |
| `zefiro`             | 1.0.0         | zstd    | prime    | decode  |                               | streaming   | Rust crate, decoder only                      |
| `std-zstd`           | 0.16.0        | zstd    | prime    | decode  |                               | streaming   | Zig standard library, decoder only            |

All peers run single-threaded. Every peer of a format decodes the same corpus file: Python zlib level 6 for zlib and raw DEFLATE, `bgzip -l 6` (htslib with host zlib) for BGZF, and the `zstd-cli -T1` level 1, 3, and 19 files for zstd (each level file is its own decode input). The zlib, raw DEFLATE, and BGZF compressors were added on 2026-09-26; `std-zlib` stays decode-only, and the standard library has no raw DEFLATE or BGZF peer. The zlib-API C adapter (`c/zlib_adapter.c`) and the libdeflate adapter serve both zlib and raw DEFLATE: `-DZIPIR_RAW` selects raw DEFLATE at build time.

The two `bgzip` peers are what bioinformatics users run: htslib's `bgzip` with one thread, built once with libdeflate (the usual distribution build) and once with zlib-ng in zlib-compatible mode. Both use htslib's default compiler flags; the codec libraries are built with native instructions like the other peers. `bgzip -l` takes 0 to 9; with libdeflate, htslib maps it to libdeflate levels (1, 5, 9 become 1, 6, 12). By default `bgzip` ends blocks at line breaks for text input; `zipir-bgzf` follows the same rule as the zipir CLI (line breaks unless the first 64 KiB contain a NUL byte).

A full-buffer decoder reads the whole input and allocates the whole output. Its throughput and memory are reported but never ranked against streaming decoders. `libdeflate-zlib` and `zflate-zlib` are also told the output size, which a streaming decoder never knows.

zflate is a pure-Rust codec on libdeflate's design, the one pasta's `ntools` uses for BGZF. One adapter binary (`rust/zflate/`) runs as `zflate-zlib` or `zflate-bgzf`: the BGZF compressor cuts the input into 65,280-byte blocks, as `bgzip` does for binary data, without line breaks; the decoder checks each block's CRC-32 and size. zflate does not report how much input a zlib stream used, so `zflate-zlib` refuses trailing data only when the Adler-32 is not the input's last four bytes.

`bgzip` (no suffix) from htslib 1.24 is a format oracle, not a peer; the timed BGZF peers are `bgzip-libdeflate` and `bgzip-zlib-ng`. The oracle is built without libdeflate (`configure` links libdeflate silently when its headers exist), is never timed, and answers only format questions: `-t` integrity, `.gzi` indexes, block boundaries. Its compressed bytes depend on the linked zlib and are never compared with zipir's.

The zstd peers are the libzstd 1.5.7 command line (`zstd-cli`) and its C API (`libzstd`), the Rust crates in `rust/zstd/` (rust-zstd, zefiro, structured-zstd, zrip), klauspost/compress in `go/klauspost-zstd/`, the Zig standard library decoder (`std-zstd`), and zipir's own `zipir-zstd`. The prime set times each engine once: `zstd-cli` and `rust-zstd` run libzstd 1.5.7's engine, as `libzstd` does, so they are `extended`. Every zstd adapter follows the path CLI: `compress --level N IN OUT`, `decompress IN OUT`, and `-` for standard input or output. `zipir-zstd` takes zipir's presets 1, 5, and 9 as its levels, so its fast, even, and dense lanes sit beside libzstd's 1, 6, and 11. `libzstd` requests no worker threads and writes a content checksum; `rust-zstd` and `klauspost-zstd` set the checksum explicitly, and `zrip` writes one by default. `structured-zstd` writes no content checksum (its frame header has the flag clear), so its output is four bytes per file shorter, and its frames carry no checksum for a decoder to verify. `zefiro` and `std-zstd` are decode-only, and the standard library's decoder does not check content checksums. `klauspost-zstd` maps each level to one of its four presets, so its levels are the ones that change preset. zrip has no level above 4, so its dense lane is 4, a provisional choice. `zstd-cli` is also the reference decoder that `qualify.sh` and `corpus.sh` use, so its own decode checks compare it with itself.

## Choosing peers and levels

`--peers` picks tiers, and the tiers nest:

- `prime` (default): the rows of `peers.tsv` with tier `prime`: zipir's own adapters, zlib-ng, ISA-L (`igzip`), the Zig standard library, the `bgzip` builds and zflate for BGZF, and the zstd peers other than `zstd-cli` and `rust-zstd`. This is the development set.
- `extended`: prime plus libdeflate, GNU gzip, host zlib, zflate for zlib, and `zstd-cli` and `rust-zstd`, which run libzstd's engine again. Use it to check a claim more widely.
- `all`: extended plus pigz and both flate2 backends.

`--levels` picks compression levels:

- `lanes` (default): each compressor's fast, even, and dense level from `peers.tsv`.
- `all`: every level in `peers.tsv`.

Decode rows always run. A tool named on the command line runs whatever its tier. `--list` prints the planned matrix and the corpus size without running anything.

Lanes come from peer-only measurements, never from a zipir result. The lanes are named after zipir's presets, `fast`, `even`, and `dense`, which run in them as levels 1, 5, and 9. A peer's three lanes are the first level of its own scale, its middle, and its sweet spot: the last level that still buys 1% of size per doubling of time, measured by compressing every corpus shape once at every level. That gives zlib-ng 1, 5, 7; libdeflate and zflate 1, 6, 10; `bgzip -l` 1, 5, 8 with libdeflate and 1, 5, 7 with zlib-ng; the zstd tools 1, 6, 11; klauspost 1, 6, 10. igzip keeps 0, 1, and 2, its measured frontier (its level 3 helps some shapes and hurts others), and zrip's lanes are provisional.

Levels above a sweet spot are not run, and reports say so. On the corpus shapes they buy under 1% of size for about twice the time: zlib-ng 8 and 9 (9 writes more than 8), libdeflate and zflate 11 and 12, `bgzip -l 9` (and 8 with zlib-ng), and zstd 12. zstd's levels 13 to 19 are left out for a second reason: on inputs over 256 KiB they use binary-tree match search (13 to 15) and then optimal parsing (16 and up), kinds of encoder zipir does not have, so their numbers do not translate to its presets. klauspost's level 9 is left out because it writes the same bytes as its 6. The tools not yet measured this way (GNU gzip, pigz, the host zlib, flate2, Zig's standard library) keep the zlib scale's 1, 5, and 9.

## Corpus

`data/{category}/{format}/{class}/{file}` for categories `sequencing`, `ms`, `generalized`, classes `sanity`, `small`, `medium`, `large`, and formats `gzip`, `zlib`, `deflate`, `bgzf`, `zstd`. `corpus.sh` fetches the pinned rows first, then derives the others: `derive:zlib-6` (Python zlib level 6), `derive:deflate-6` (the same as raw DEFLATE; sanity, small, and medium only), `derive:bgzip-6` (pinned `bgzip -l 6 -@ 1`), and `derive:zstd-1`, `derive:zstd-3`, `derive:zstd-19` (pinned `zstd-cli -T1` at that level, with `--check`). The zstd files are named `.l1.zst`, `.l3.zst`, and `.l19.zst`, one per level, and all three hold the same plaintext. Decoders are timed and checked on every zstd file; compressors are timed and checked once, on the level 3 file. Each derived file gets a `.derive.tsv` sidecar with its recipe, tool version, and the size and mtime of its source and itself. `corpus.sh --check` decodes every file against its source; the BGZF check walks every block independently of zipir.

## Install

```bash
tools/install.sh [--rebuild | --check] [NAME | prime | extended | all]
tools/install.sh --list
```

Each peer goes into `tools/.local/installs/NAME/VERSION/` with a `receipt.tsv` (source, compiler, build profile, commit), and `tools/bin/NAME` links to it. `--check` confirms the version each binary reports and that native engines do not link Fedora's libdeflate, ISA-L, or zlib. A Zig adapter is stale when any of its sources (`src/` and the root build files for the zipir adapters, `tools/zig/` and the tools build files for all of them) is newer than its build; `--check` then fails and a plain install rebuilds it. After you change the library, `tools/install.sh prime` rebuilds the five zipir adapters. The staleness check covers Zig sources only: after changing a C adapter, run `tools/install.sh --rebuild NAME`. A reinstall renames the previous install to `tools/.local/installs/NAME/replaced/` instead of deleting it. Source archives (libdeflate, ISA-L, zlib-ng, htslib) are pinned by version in `common.sh` with a SHA-256 each, recorded from the archive as first downloaded (the publishers give none for GitHub tag archives); a download that does not match is refused before it is unpacked. Source builds use a `$TMPDIR/zipir-tools.*` work directory (default `/var/tmp`, on disk) and `TOOL_JOBS` jobs (default 2). The scripts never delete recursively: on exit they remove the files they made, and a directory that is not empty afterwards (a source build tree) is left there and printed (`KEEP_TOOL_WORK=1` keeps everything). The zstd builds are the exception to the work directory: the libzstd source tree and the Rust target persist under `tools/.local/build/`, and the Go 1.27.4 toolchain, downloaded and checked against its published SHA-256, persists under `tools/.local/toolchains/`, with the Go module and build caches under `tools/.local/go/`.

## Qualify

```bash
tools/qualify.sh [--peers SET] [--levels SET] [--category C] [--class C[,C...] | --full] [--list] [TOOL...]
```

For each peer and corpus file, `qualify.sh` checks decoded bytes against GNU gzip or Python zlib (raw DEFLATE with windowBits -15), never against another peer. Compressors of zlib, raw DEFLATE, and BGZF must write output that the reference decodes to the input (BGZF output must also pass the independent block walker in `common.sh`) and must round-trip it themselves. BGZF decoders must decode two joined BGZF files and reject a cut inside a data block; a missing EOF marker and a flipped block CRC are recorded, not required. Raw DEFLATE decoders must reject truncation and trailing data; a flipped body byte is recorded (the format has no check value). Compressors must write output that GNU gzip accepts and decodes to the input, and must round-trip it themselves. On sanity files it also checks stdin input, concatenated members, truncation, flipped body bytes, and flipped trailer fields; zlib peers must also reject a bad header, bad Adler-32, trailing data, and preset dictionaries. The `crc`, `isize`, and `concat` columns of `peers.tsv` say which gzip checks block a peer; the others are recorded as observed.

zstd peers are checked against the decoded bytes of `zstd-cli -d` from the pinned libzstd 1.5.7. Every zstd decoder must decode each corpus file, and two frames back to back as one stream; on sanity files it also checks stdin input, truncation, trailing data, and a bad magic number. A flipped content checksum is recorded, not required, because the standard library's decoder does not verify checksums. Compressors must write output that the reference decodes to the input, and must round-trip it themselves, including an empty file.

A tool whose `records` column is `yes` or `decode` is also checked in records mode, once, on a record file `records.py` cuts from the first sanity file (items of 0, 1, 100, and 4,096 bytes and the rest). With `yes`, each level's `compress-records` output must decode item by item with the reference to the same items and must round-trip through the tool's own `decompress-records`; with `decode`, the tool must decode items the reference compressed. The receipt's `records` line holds the result. Records mode is timed on well-formed items only, one stream each as the format's reference encoder writes it; on a malformed item the adapters differ (on an empty item some zstd decoders write nothing and exit 0, others fail; on an item of two zstd frames all but `libzstd` decode both), and qualify does not test it.

Results go to `tools/.local/qualify/TOOL/checks.tsv` and `receipt.tsv`. The receipt records the qualified levels, classes, and category, and the binary's path, size, and mtime.

## Bench

```bash
tools/bench.sh [--peers SET] [--levels SET] [--category C] [--class C[,C...] | --full] [--op OP] [--format F] [--rounds N] [--warmup N] [--force] [--list] [TOOL...]
```

This is the matched method; the benchmark engine in `bench/lib/` times the same way. For each corpus file and operation, all selected subjects run in one Zebrac batch: Zebrac runs every command once per round in a changing order, with 3 warmups and 25 rounds by default (`--warmup` and `--rounds` change them), pinned to one CPU with `taskset -c $BENCH_CPU` (default 4). A busy machine then slows every subject in the same rounds, so the ratios stay fair. The 1-minute load average before and after each batch is recorded.

The zipir tool of each format is always in the batch as the anchor. Before timing, `bench.sh` compresses once with each subject, records the bytes, and checks that the format's reference decoder (GNU gzip, Python zlib, or `zstd-cli -d`) decodes them to the input. A tool is timed only if its qualify receipt passed on the same binary and covers the levels, classes, and category being timed; `--full` timing needs `qualify.sh --full` first.

For zstd, each decode batch is one level file, and the lane tables average the three level files of a class together. The per-file tables keep each level apart. Compress batches read the level 3 file's plaintext.

Results go to `tools/.local/bench/RUN/FORMAT/OP/CATEGORY.CLASS.{json,tsv}`; where a class holds several files of the format, as zstd's three level files do, the file's name follows the class (`CATEGORY.CLASS.FILE.{json,tsv}`). RUN is `PEER_SET-LEVEL_SET` (for example `prime-lanes`), or `named-TOOL+TOOL-LEVEL_SET` when tools are named. A batch is skipped when its subjects, lanes, binaries, and input are unchanged; `--force` re-times it.

The default run (prime, lanes, sanity and small, all four formats) took 7 minutes 20 seconds on 2026-09-26 (48 batches). Medium files multiply that: decompression of the three medium files took 3.5 minutes, but compression of sequencing and MS medium took 59 minutes, most of it the slow level 9 peers (stdlib gzip 9 and `bgzip -l 9`, which is libdeflate 12). Check `--list` first, and use `--op` and `--category` to limit a run.

## Report

```bash
tools/report.py [--check] [RUN]
```

`bench.sh` runs it at the end. It writes `tools/.local/report/RUN/facts.tsv`, with one row per file, operation, tool, and level, and `summary.md`, with a lane table per format, operation, and class and a per-file table for each format and operation. Lane tables leave out the sanity files, which mostly measure process start-up, unless a run has nothing else. A run directory whose batches used different zipir binaries is reported as a problem. Every row is compared with zipir in the same batch: time and RSS against the same operation, size against zipir's level in the same lane. MB/s is uncompressed bytes per second (10^6). `--check` only validates the batches.

## Adding a peer

1. Add a row to `peers.tsv`, with lanes from a peer-only frontier measurement.
2. Pin its version in `common.sh` and add it to `version_for`.
3. If it is not a path-CLI adapter (`NAME compress --level N IN OUT`, `NAME decompress IN OUT`), add its command line to `tool_cmd` in `common.sh`. An adapter that times small items also takes `compress-records --level N IN OUT` and `decompress-records IN OUT`: each item is a u32 little-endian length and its bytes, every item is compressed as its own stream, and one compressor or decompressor context is reused across items. Set its `records` column to match.
4. Add its build to `build_target` in `install.sh`, and its version probe or forbidden libraries to `check_target` if they differ from the default.
5. Run `tools/install.sh NAME`, `tools/qualify.sh NAME`, and `tools/bench.sh NAME`.
