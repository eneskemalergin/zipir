# zipir benchmarks

Published benchmark reports for users, one directory per measured target. Each report states its host, build flags, inputs, method, and limits, and ships the measured rows as TSV next to its figures. Every number here comes from the pinned corpus and pinned peers in [`tools/`](../tools/README.md), so anyone can reproduce it.

| Target | Host | zipir | Report |
| --- | --- | --- | --- |
| `linux-x86-avx2` | AMD Ryzen 9 3950X (Zen 2), Linux x86-64 | `d04ecd8` (every peer in the same run) | [linux-x86-avx2/README.md](linux-x86-avx2/README.md) |

## How the numbers are made

The measurements come from the comparison harness in [`tools/`](../tools/README.md):

1. `tools/install.sh` builds or links every peer and records how it was built.
2. `tools/qualify.sh` checks every peer, and zipir, against independent references before anything is timed.
3. `tools/bench.sh` times matched Zebrac batches: every tool for one file and operation runs in the same interleaved rounds on one pinned CPU.
4. [`report.py`](report.py) turns a finished run into a report directory here: `README.md`, `measurements.tsv`, `summary.tsv`, and light and dark figures.

`report.py` measures nothing itself. To regenerate a report from an existing run:

```sh
python3 bench/report.py prime-lanes --target linux-x86-avx2
```

When only zipir changed, its rows can be re-timed without re-timing the peers: time the zipir adapters alone (`tools/bench.sh zipir-gzip zipir-zlib zipir-deflate zipir-bgzf` with the classes of the base run; add `--op compress` when only the encoder changed), re-time any batch disturbed by other jobs (a later run overrides an earlier one), then [`splice.py`](splice.py) writes a run with zipir's rows replaced and every other row as measured, and `report.py` states in the report which of zipir's rows were not timed in the same rounds as the peers. `--control FILE` adds a note on a batch that timed zipir next to one peer, to show how far the load moved between the runs:

```sh
python3 bench/splice.py prime-lanes-ff8e9e8 prime-lanes-fca02df named-zipir-gzip+zipir-zlib+zipir-deflate+zipir-bgzf-lanes
python3 tools/report.py prime-lanes-fca02df
python3 bench/report.py prime-lanes-fca02df --target linux-x86-avx2 \
    --frontier named-zlib-ng+igzip+libdeflate-gzip-all --frontier named-bgzip-libdeflate+bgzip-zlib-ng-all
```

`--frontier RUN` (repeatable, one run per format) adds a frontier figure and a peer-equivalents table per format: zipir's presets against every level of each peer, from a run that timed every level (`tools/bench.sh --levels all --format gzip --op compress --class medium,small zlib-ng igzip libdeflate-gzip` names it `named-zlib-ng+igzip+libdeflate-gzip-all`; the BGZF run times `bgzip-libdeflate bgzip-zlib-ng` with `--format bgzf`).

## The measurement engine

[`lib/`](lib/) holds the engine that replaces these steps, and [`corpus/`](corpus/) its manifests: `shapes.tsv` (each input shape and where its bytes come from), `sets.tsv` (sets of small independent items), and `encoders.tsv` (which pinned peer writes each format's decode inputs, and each format's anchor). Everything it makes (built inputs, zipir builds, results and the result store) goes to the ignored `data/bench/`, or to the directory named by `ZIPIR_BENCH_DATA`.

```sh
python3 -I bench/lib/build.py build --tier bench     # build and check the inputs a tier needs
python3 -I bench/lib/measure.py plan --plan publish  # what would be timed, and an estimate from earlier measurements
python3 -I bench/lib/measure.py run --plan publish   # check every command, then time it
```

- `--plan publish` times every tool fresh on the public core shapes: lanes, one level between each pair of lanes, the size ladders of gzip, BGZF and zstd for zipir and one anchor, and small items for zlib, raw DEFLATE and zstd. `run` refuses a tree with uncommitted changes and any tool without a passing `tools/qualify.sh` receipt for the levels and modes it times.
- `--plan dev` times only what the store lacks for this host: a new zipir build and, in every batch, its anchor; peers whose binary and input are unchanged are read back from the store. A few stored peer subjects (`--sentinels`, 6 by default) are timed again, so the run reports how far this machine has moved since they were stored.
- A stopped run continues with `--resume RUN` and repeats no finished batch. Every subject that is not timed is listed in the run's `missing.tsv`, and the run exits with status 1.

A single command that runs the whole publication set (install, qualify, bench, checks, report) will replace these steps; until then, `tools/README.md` has the commands and their run times.
