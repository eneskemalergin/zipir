# zipir benchmarks

Published benchmark reports for users, one directory per measured target. Each report states its host, build, inputs, method, and limits, and ships every measured row as TSV next to its figures. The inputs are pinned (`corpus/`), the peers are pinned and checked (`tools/`), and the engine that times them is here (`lib/`), so anyone can rebuild the inputs and run it again.

- **Target `linux-x86-avx2`:** AMD Ryzen 9 3950X (Zen 2), Linux x86-64; zipir and every peer built from the sources the report is published with and timed in the same run. Report: [linux-x86-avx2/README.md](linux-x86-avx2/README.md).

## How the numbers are made

One engine makes every number, in four steps. Everything it makes (built inputs, zipir builds, results, and the result store) goes to the ignored `data/bench/`, or to the directory named by `ZIPIR_BENCH_DATA`.

```sh
python3 -I bench/lib/build.py build --tier dev,bench          # 1. build and check the inputs
python3 -I bench/lib/measure.py plan --plan publish           # 2. what would be timed, and how long
python3 -I bench/lib/measure.py run --plan publish            # 3. check every command, then time it
python3 -I bench/lib/report_data.py --run RUN --out DIR/report.json  # 4. the report's data, text, figures and page
python3 -I bench/lib/report_readme.py DIR
python3 -I bench/figures/figures.py --png DIR/report.json DIR/figures
python3 -I bench/dashboard/dashboard.py DIR/report.json --run-dir RESULTS/RUN --public --out DIR/dashboard.html
```

1. **Inputs.** [`corpus/`](corpus/) lists them: `shapes.tsv` (each input shape and where its bytes come from: a pinned download, a pinned toolchain file, or a seeded generator), `sets.tsv` (sets of small independent items), and `encoders.tsv` (which pinned peer writes each format's decode inputs, and each format's anchor, the tool timed in every batch). [`lib/build.py`](lib/build.py) cuts each shape to its sizes, compresses it with every encoder, and decodes every compressed file again with the format's reference decoder before it is used.
2. **Plan.** [`lib/measure.py`](lib/measure.py) `plan` prints the batches, their rounds, and the time they will take, priced from earlier measurements on this host, and the preparation a published run still needs. It times nothing.
3. **Run.** Every command runs once outside the timer and its output is decoded by the format's reference decoder and compared with the input; a command that fails is listed and not timed. Then Zebrac times matched batches on one pinned CPU: every subject of a batch runs in the same interleaved rounds, each beside a start-up twin (the same command on an empty input) whose median is subtracted for net figures.
4. **Report.** [`lib/report_data.py`](lib/report_data.py) turns one run into `report.json` and `measurements.tsv` through [`lib/aggregate.py`](lib/aggregate.py): every position pairs zipir and its comparator timed in the same batch, and each figure is the median over the compressible shapes with its 10th to 90th percentile, the incompressible shapes apart. [`lib/report_readme.py`](lib/report_readme.py) writes the report's README from `report.json`, [`figures/figures.py`](figures/figures.py) draws its figures (an SVG each and, with `--png`, the PNG the README shows), and [`dashboard/dashboard.py`](dashboard/dashboard.py) writes one self-contained HTML page from the same file, so text, figures and page carry the same numbers. `--public` names the CPU rather than the machine and keeps only file names from local paths.

### Plans

- `--plan publish` times every tool fresh on the public core shapes: each peer at its three lanes and one level between each pair of lanes, the size ladders of gzip, BGZF, and zstd for zipir and the anchor, and small items for zlib, raw DEFLATE, and zstd. `run` refuses a tree with uncommitted changes to the sources, the tools, or the engine, and any peer that was not installed from the same sources and qualified by `tools/qualify.sh` for the levels and modes it is timed at.
- `--plan dev` times only what the result store lacks for this host: a new zipir build and, in every batch, the anchor; a peer whose binary and input are unchanged is read back from the store. A few stored peer subjects (`--sentinels`, 6 by default) are timed again, so a run reports how far this machine has moved since they were stored.
- A stopped run continues with `--resume RUN` and repeats no finished batch. Every subject that is not timed is listed in the run's `missing.tsv`, and the run exits with status 1.

Every run records the commit, each input's SHA-256, each tool's binary, and the engine's own files by hash, with a copy beside the results.

`tools/bench.sh` remains for timing one peer quickly while adding it (see [`tools/README.md`](../tools/README.md)); it makes no published number.
