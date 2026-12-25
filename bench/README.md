# zipir benchmarks

A report here answers one question for every codec and preset: against the tool that preset is measured with, does zipir take less time, write fewer bytes, or hold less memory, and by how much? Each answer is one signed figure with its spread over the inputs, and every figure can be traced back to the rows that produced it.

One target is measured so far: `linux-x86-avx2`, an AMD Ryzen 9 3950X (Zen 2) running Linux, with every tool on one pinned core. Its [report](linux-x86-avx2/README.md) gives the findings, figures, method and limits, and [`dashboard.html`](linux-x86-avx2/dashboard.html) shows the same numbers input by input, as a page to download and open in a browser.

## What a report folder holds

- `README.md`: the findings, one figure per question, the method and the limits.
- `figures/`: the PNGs the README shows, in light and dark.
- `dashboard.html`: the same report as one page that works offline.
- `measurements.tsv`: every measured row, one per tool, input and batch, with its median, quartiles, start-up time, cycles and peak memory. This is the evidence; the rest is drawn from it.
- `run.tsv`: how the run was checked and what ran it: how many outputs decoded back, zipir's and every tool's, and the run's provenance (commit, engine hash, host, every input's SHA-256, every tool's binary).
- `report.json`, not kept in the repository: the numbers the README, figures and page are drawn from (positions, spreads, standings), built from `measurements.tsv` by `report_data.py --tsv`, so all three say the same thing.

## Why the numbers hold

Nothing is timed before it is shown to be correct. Every command runs once, and its output is decoded by the format's reference decoder (GNU gzip, Python's zlib, `zstd -d`, `lz4 -d`, or `snzip -d`) and compared with the input. A tool is timed only on the inputs it got right.

Two tools are compared only when they ran side by side. The machine runs other work, whose load moves the time of one command from batch to batch. So zipir and its comparator run in the same batch, in interleaved rounds that share whatever load there is, each beside the same command on an empty input, whose time is subtracted. No position compares across batches or runs, and absolute speeds are given only as context.

Every position uses one statistic: the median over the compressible inputs, with the 10th to 90th percentile beside it. Random and already-compressed inputs are reported apart, since an encoder can only store them or make them larger. A median within the pair's own noise of 1x is called level, not a win.

## Run it yourself

The inputs are pinned in [`corpus/`](corpus/), the peers are pinned and checked by [`tools/`](../tools/README.md), and the engine is [`lib/`](lib/). Everything a run makes (built inputs, zipir builds, results and the result store) goes to the ignored `data/bench/`, or to `ZIPIR_BENCH_DATA` if it is set.

```sh
python3 -I bench/lib/build.py build --tier dev,bench    # build the inputs and check every one
python3 -I bench/lib/measure.py plan --plan publish     # what would be timed, and for how long
python3 -I bench/lib/measure.py run --plan publish      # check every command, then time it
python3 -I bench/lib/peaks.py RUN                       # count the peak memory of every command of that run
python3 -I bench/lib/report_data.py --run RUN --out DIR/report.json   # DIR/measurements.tsv and run.tsv, then report.json
python3 -I bench/lib/report_readme.py DIR
python3 -I bench/figures/figures.py --png DIR/report.json DIR/figures
python3 -I bench/dashboard/dashboard.py DIR/report.json --public --out DIR/dashboard.html
```

A published report folder keeps `measurements.tsv` and `run.tsv`; `python3 -I bench/lib/report_data.py --tsv DIR` rebuilds its `report.json` from them alone, with no result store, and the README, figures and page follow from that.

`build.py` cuts each input in [`corpus/shapes.tsv`](corpus/shapes.tsv) to its sizes, compresses it with the encoders in [`corpus/encoders.tsv`](corpus/encoders.tsv), and decodes every file back before it is used; [`corpus/sets.tsv`](corpus/sets.tsv) lists the sets of small items. `plan` prices a run from batch times measured earlier on this host and times nothing, so you know how long a run takes before it starts. `run` refuses any input missing from the catalogue. For a published plan it also refuses a tree with uncommitted changes to the sources, the tools or the engine, and any peer that was not built from the same sources and qualified by `tools/qualify.sh`; other runs record such a tree as dirty. `peaks.py` runs each command of the run again, untimed, and counts its resident memory page by page at every moment where it can fall; Zebrac's own reading is the peak that Linux keeps, which is rounded and can be several hundred KB too low. The last four commands write the report's data, its README, its figures and its page, all from one `report.json`; `--public` names the CPU rather than the machine and keeps only file names from local paths.

`--plan publish` times every tool fresh, with at least 5 rounds a batch: each peer at its three lane levels and one level between each pair, small items for zlib, raw DEFLATE, zstd, LZ4 and Snappy, and the size ladders of gzip, BGZF, zstd, LZ4 and Snappy up to 64 MiB, where every rung holds zipir beside the comparator of each preset. It takes about an hour of measuring. Each curve batch also holds the comparator at every level a position reads, so the size at zipir's speed comes from levels timed together with zipir. `--plan dev` times a new zipir build beside its comparators, one batch per input: zipir's three presets, the comparator of `even` and `dense` at every level a position reads it at, the one of `fast`, and in each decode batch the fastest streaming decoder; every other peer comes from the store, as context only, so every position is still read inside one batch. It also re-times a few stored peers (`--sentinels`, 6 by default) to show how far the machine has moved since. A stopped run continues with `--resume RUN` and repeats no finished batch; anything not timed is listed in the run's `missing.tsv`, and the run exits with status 1. Both plans take a format's comparators from the fullest publish run in the store. A format that has none there is timed beside its reference encoder (`anchor` in `encoders.tsv`) and named in a warning, so time a new format with `--plan publish-check` first. Every run records the commit, each input's SHA-256, each tool's binary, and the engine's own files by hash.

[`tools/bench.sh`](../tools/README.md) times one peer quickly while it is being added; it makes no published number.
