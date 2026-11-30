# Benchmarking

The published report is [bench/linux-x86-avx2](https://github.com/eneskemalergin/zipir/blob/main/bench/linux-x86-avx2/README.md). It compares zipir with the fastest single-threaded tools on one Linux x86-64 host (AMD Ryzen 9 3950X, AVX2), on sequencing, mass spectrometry, and general corpus files, for gzip, zlib, raw DEFLATE, and BGZF. zstd is not in it yet.

## What it measures

- **Whole commands.** Each sample is a complete process: start-up, reading the input, and writing the output. This is what a user running the command sees, not a library inner loop.
- **Matched rounds.** Every tool for one file and operation runs in the same interleaved rounds, so load on the machine slows all of them alike. Times are medians of 25 rounds.
- **Correctness before timing.** Every tool is checked against an independent decoder before it is timed, and every compressed output is decoded again during the run.
- **Speed and size together.** A faster compressor often writes larger files, so every compression result shows both.
- **Memory.** Peak resident memory of the whole process.

![Peak memory of zipir and every peer for each format and operation](https://raw.githubusercontent.com/eneskemalergin/zipir/main/bench/linux-x86-avx2/figures/memory-summary-light.svg)

zipir holds each stream in one fixed workspace, so its peak stays near 0.6 MiB on every gzip, zlib, raw DEFLATE, and BGZF path and every file. The Zig standard library, also a static Zig program, lands at the same place but takes 2.5 to 11 times as long; part of the gap to the C tools is their libc runtime, not only their codec state.

## Peers

zlib-ng, ISA-L igzip, the Zig standard library, htslib `bgzip` built with libdeflate and with zlib-ng, and zflate for BGZF, each single-threaded, at the levels the report lists. zflate's adapter holds the whole input in memory, so its rows are reported but it is never ranked as the fastest peer.

## This release

The report measures 0.4.0: zipir at commit `d04ecd8` and every peer, timed together in the same rounds on one pinned core, in one run. BGZF on the Silesia tar is not in it; the report's limits say why, and its noise section names the batches where other work shared the core.

## Run it yourself

The comparison tools live in [`tools/`](https://github.com/eneskemalergin/zipir/tree/main/tools): installing the peers, fetching the corpus, checking every peer's output, and timing with [Zebrac](https://github.com/eneskemalergin/zebrac) 0.6.2. Their README gives the commands and how long each run takes. Timing needs Linux x86-64.
