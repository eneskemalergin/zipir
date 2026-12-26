# Benchmarking

The published report, [bench/linux-x86-avx2](https://github.com/eneskemalergin/zipir/blob/main/bench/linux-x86-avx2/README.md), answers one question for every codec and preset: against the one tool a preset is meant to be measured with, is zipir faster, smaller, and lighter? It covers gzip, zlib, raw DEFLATE, BGZF, zstd, LZ4, and Snappy on one Linux x86-64 host (AMD Ryzen 9 3950X), with every tool on one pinned core.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/eneskemalergin/zipir/main/bench/linux-x86-avx2/figures/summary-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="https://raw.githubusercontent.com/eneskemalergin/zipir/main/bench/linux-x86-avx2/figures/summary-light.png">
    <img alt="For each codec and preset, the comparator's time, size and memory as multiples of zipir's; to the right of 1x zipir is ahead." src="https://raw.githubusercontent.com/eneskemalergin/zipir/main/bench/linux-x86-avx2/figures/summary-light.png">
  </picture>
</p>
<p align="center"><sub><b>Figure 1.</b> Each row is one codec and preset, set against its comparator. A mark right of 1x means the comparator needs more time, writes more bytes, or holds more memory than zipir; for <code>even</code> and <code>dense</code> the size is read at zipir's speed, so a faster zipir is not credited with the comparator's slower, smaller setting.</sub></p>

## Which tool a preset is measured against

Each preset has one comparator per codec, chosen by a rule rather than by the result, so a reader can predict it:

- `fast` against the tool whose first level is the fastest, on time.
- `dense` against the highest level that still buys about 1% of size per doubling of time (the [Presets](Presets) page says how that level is found), on size at zipir's speed. Of the tools, it is the one whose such level writes the least.
- `even` against the middle level of the same tool, on size at zipir's speed.

The comparator always streams, as zipir does. A tool that reads the whole input into memory first, such as zflate, is shown in the report's figures and interactive page but is never a comparator: it does a different job from a reader and writer that work in fixed memory. libdeflate is such a tool too: it is measured in BGZF, inside `bgzip`, where each block is a whole input, and not in gzip, zlib, or raw DEFLATE. Decoding is set against the fastest streaming decoder of the format.

## How the numbers are taken

- **Correctness first.** Before anything is timed, every command runs once and its output is decoded by an independent decoder (GNU gzip, Python's zlib, `zstd -d`, `lz4 -d`, or `snzip -d`) and compared with the input. A tool is timed only on the inputs it got right; in the published run all 5,658 checks passed, those of the other tools included.
- **Two tools, one batch.** Every tool for one input and operation runs in the same interleaved rounds, and each process is timed beside the same command on an empty input, whose time is subtracted. A position is the comparator's time over zipir's inside that batch, so load on the machine slows both alike. Absolute speeds are only context: other work ran beside the published run, and the same command timed in two of its batches differs by 16% at the median and by 68% at the 90th percentile.
- **One figure per preset.** Each position is the median over the 14 compressible inputs, with its 10th to 90th percentile beside it. Random and already-compressed inputs, which an encoder can only store or enlarge, are reported apart and enter no median. A position within its pair's own noise of 1x is called level.
- **Size and speed together.** A faster compressor often writes larger files, so `even` and `dense` are also read at equal speed: the comparator's size where its levels reach zipir's speed.
- **Memory** is the peak resident memory of the whole process, its program and libraries included. It is counted page by page in runs of their own, because the peak that Linux keeps for a process is rounded and can be several hundred KB too low. Before any input, statically linked zipir holds about 0.5 MiB and the dynamically linked peers 1.9 to 4.3 MiB, so most of a DEFLATE peer's multiple over zipir is its libraries; the report gives both figures.
- **Inputs** are 16 public shapes, from sequencing reads and mass spectrometry files to source trees, databases, and random bytes, each pinned by its source and checksum or made by a seeded generator, so the run can be repeated. The report lists them, and [`measurements.tsv`](https://github.com/eneskemalergin/zipir/blob/main/bench/linux-x86-avx2/measurements.tsv) holds every measured row.

## Run it yourself

The engine is in [`bench/`](https://github.com/eneskemalergin/zipir/tree/main/bench): it builds the pinned inputs, prints what a run will time and how long it will take, checks every command, times it, and writes the report. Its [README](https://github.com/eneskemalergin/zipir/blob/main/bench/README.md) gives the commands. The peers are built by [`tools/install.sh`](https://github.com/eneskemalergin/zipir/tree/main/tools), those in C and C++ each with the compiler that makes it faster, GCC or Clang, and timing uses [Zebrac](https://github.com/eneskemalergin/zebrac) 0.6.2 to 0.7.x on Linux x86-64. The published set takes about 70 minutes of measuring on this host, plus a few minutes to build the tools once per commit.
