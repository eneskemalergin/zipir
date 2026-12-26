<!-- markdownlint-disable MD013 MD033 MD041 -->

# zipir on linux-x86-avx2

zipir's seven codecs against pinned peers on one core, every tool timed in the same run: each preset against one fixed comparator per codec, then decompression, memory, input size, and small items.

- `zipir`: *built with `zig build -Doptimize=ReleaseFast` from the `src/` and `build.zig` of the commit that publishes this report, and every peer from that commit's adapters in `tools/`*
- `machine`: *AMD Ryzen 9 3950X 16-Core Processor, Linux x86-64; one pinned core; other work ran beside it (load average 7.5 to 42.1 on 32 threads)*
- `runner`: *Zebrac 0.7.0; [`../lib/report_data.py`](../lib/report_data.py) in this commit writes `measurements.tsv` and `run.tsv` from the run and builds `report.json` from them (`report_data.py --tsv`), and [`../lib/report_readme.py`](../lib/report_readme.py) writes this page from `report.json`*
- `data`:
  - **Shapes**: *16 public inputs ([`../corpus/shapes.tsv`](../corpus/shapes.tsv)); 14 compressible ones carry every median, and `compressed` and `random`, which no encoder can shrink, are shown apart*
  - **Sizes**: *prefixes of four inputs from 1 MiB up, for scaling*
  - **Small items**: *five sets of independent items ([`../corpus/sets.tsv`](../corpus/sets.tsv))*
- `results`: *[`measurements.tsv`](measurements.tsv) holds every measured row and [`run.tsv`](run.tsv) the run's checks and provenance, the data this report is built from; `report.json`, which `report_data.py --tsv` builds from them, is not kept in the repository; [`dashboard.html`](dashboard.html) shows the same report shape by shape, as a page to open in a browser*

## Findings

- In gzip, zlib and raw DEFLATE, zlib-ng 5 and zlib-ng 7 take 1.47x to 1.66x zipir's time against even and dense; at zipir's speed zlib-ng would write 7.9% to 10.1% more (ahead) at even and 1.6% to 1.8% more (level) at dense.
- In BGZF, bgzip+libdeflate 5 and bgzip -l 8 (libdeflate 10) take 1.39x to 5.64x zipir's time against even and dense; at zipir's speed bgzip+libdeflate would write 0.4% more (level) at even and 0.1% more (level) at dense.
- In zstd, libzstd 6 and libzstd 11 take 2.48x to 3.12x zipir's time against even and dense; at zipir's speed libzstd would write 1.1% more (level) at even and 0.9% more (level) at dense.
- In LZ4, fastcompress 2 and fastcompress 8 take 1.04x to 1.21x zipir's time against even and dense; at zipir's speed fastcompress would write 6.3% more (ahead) at even and 1.0% more (level) at dense.
- In Snappy, klauspost 2 and klauspost 3 take 1.21x to 1.22x zipir's time against even and dense; at zipir's speed klauspost would write 2.1% more (level) at even and 3.8% more (level) at dense.
- Fast is faster than zlib-ng 1 in zlib and raw DEFLATE, lz4rip 1 in LZ4 and Google snappy 1 in Snappy, which take 1.22x to 1.42x its time and write 6.2% less to 24.2% more, and slower than igzip 0, bgzip+zlib-ng 1 and structured-zstd 1 in gzip, BGZF and zstd, which take 0.78x to 0.92x its time and write 0.8% to 30.3% more.
- Against each codec's fastest streaming decoder, zipir decodes faster than it in gzip, zlib, raw DEFLATE, zstd and LZ4 (igzip 1.32x, zlib-ng 1.45x, zlib-ng 1.45x, libzstd 1.09x, AOCL 1.70x), and level with it in BGZF and Snappy (bgzip+libdeflate 1.02x, snipsnap 1.04x), each its time over zipir's.
- In every format but zstd zipir's whole process peaks at 0.71 to 1.12 MiB and the comparators' at 2.4x to 12.8x that, much of it their program and libraries; in zstd, zipir dense peaks at 5.08 MiB and libzstd 11 at 26.72 MiB.
- At the input sizes timed, 1 to 64 MiB, against fast: igzip 0 0.76x to 1.06x zipir fast's time in gzip, bgzip+zlib-ng 1 0.66x to 1.45x in BGZF, structured-zstd 1 0.81x to 1.22x in zstd, lz4rip 1 1.01x to 1.47x in LZ4 and Google snappy 1 0.94x to 1.60x in Snappy.
- At the input sizes timed, 1 to 64 MiB, against even: zlib-ng 5 1.34x to 1.74x zipir even's time in gzip, bgzip+libdeflate 5 1.29x to 1.44x in BGZF, libzstd 6 2.17x to 3.45x in zstd, fastcompress 2 0.74x to 3.66x in LZ4 and klauspost 2 1.07x to 2.68x in Snappy.
- At the input sizes timed, 1 to 64 MiB, against dense: zlib-ng 7 1.30x to 2.21x zipir dense's time in gzip, bgzip -l 8 (libdeflate 10) 6.63x to 9.47x in BGZF, libzstd 11 2.28x to 5.95x in zstd, fastcompress 8 1.13x to 2.83x in LZ4 and klauspost 3 0.69x to 2.41x in Snappy.
- One small item at a time, the comparator takes 1.49x to 1.68x and 1.20x to 1.34x zipir's time per item, compressing and decompressing, in zlib (zlib-ng), 1.39x to 1.67x and 1.29x to 1.35x in raw DEFLATE (zlib-ng), 2.22x to 2.62x and 0.85x to 1.00x in zstd (libzstd), 1.16x to 1.55x and 0.87x to 1.08x in LZ4 (fastcompress) and 1.52x to 1.86x and 1.11x to 1.23x in Snappy (klauspost).
- On incompressible input zipir stores the data, while some fast comparators encode it and write up to 23.2% more (igzip 0 on `compressed` in gzip).

## At a glance

**Figure 1. zipir against each codec's comparator**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/summary-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/summary-light.png">
  <img src="figures/summary-light.png" alt="Dot rows for each codec's fast, even, dense and decode against the comparator, as multiples of zipir's time and size; right of the 1x line zipir is ahead. Fast's comparators take 0.78x to 1.42x zipir's time." width="100%">
</picture>

Each dot is the comparator's time or size over zipir's, the median over 14 compressible shapes, and its line the 10th to 90th percentile; right of the dashed 1x line zipir is ahead. Even's and dense's size is the comparator's at zipir's speed, the hollow ring its size at its own level.

| Codec | Preset | zipir MB/s | Comparator | Median | p10 | p90 | Standing | Time | Memory |
| --- | --- | ---: | --- | ---: | ---: | ---: | --- | ---: | ---: |
| gzip | fast | 402 | igzip 0 | 0.78x | 0.73x | 0.83x | behind | 0.78x | 4.4x |
| gzip | even | 148 | zlib-ng 5 | 1.10x | 1.03x | 1.22x | ahead | 1.50x | 2.7x |
| gzip | dense | 93 | zlib-ng 7 | 1.02x | 1.00x | 1.12x | level | 1.66x | 2.7x |
| gzip | decode | 998 | igzip | 1.32x | 1.18x | 1.43x | ahead | 1.32x | 5.2x |
| zlib | fast | 421 | zlib-ng 1 | 1.38x | 1.22x | 2.10x | ahead | 1.38x | 2.8x |
| zlib | even | 152 | zlib-ng 5 | 1.08x | 1.04x | 1.21x | ahead | 1.48x | 2.4x |
| zlib | dense | 90 | zlib-ng 7 | 1.02x | 1.00x | 1.15x | level | 1.63x | 2.4x |
| zlib | decode | 1039 | zlib-ng | 1.45x | 1.30x | 1.69x | ahead | 1.45x | 2.7x |
| raw DEFLATE | fast | 405 | zlib-ng 1 | 1.42x | 1.24x | 1.94x | ahead | 1.42x | 2.8x |
| raw DEFLATE | even | 150 | zlib-ng 5 | 1.10x | 1.04x | 1.24x | ahead | 1.47x | 2.4x |
| raw DEFLATE | dense | 90 | zlib-ng 7 | 1.02x | 1.00x | 1.12x | level | 1.59x | 2.4x |
| raw DEFLATE | decode | 1061 | zlib-ng | 1.45x | 1.36x | 1.69x | ahead | 1.45x | 2.7x |
| BGZF | fast | 245 | bgzip+zlib-ng 1 | 0.84x | 0.75x | 1.65x | behind | 0.84x | 2.9x |
| BGZF | even | 143 | bgzip+libdeflate 5 | 1.00x | 0.99x | 1.10x | level | 1.39x | 3.1x |
| BGZF | dense | 100 | bgzip -l 8 (libdeflate 10) | 1.00x | 0.98x | 1.01x | level | 5.64x | 4.2x |
| BGZF | decode | 861 | bgzip+libdeflate | 1.02x | 0.98x | 1.05x | level | 1.02x | 3.7x |
| zstd | fast | 393 | structured-zstd 1 | 0.92x | 0.80x | 1.06x | behind | 0.92x | 3.1x |
| zstd | even | 223 | libzstd 6 | 1.01x | 0.97x | 1.04x | level | 2.48x | 1.9x |
| zstd | dense | 78 | libzstd 11 | 1.01x | 0.98x | 1.04x | level | 3.12x | 5.3x |
| zstd | decode | 971 | libzstd | 1.09x | 1.03x | 1.18x | ahead | 1.09x | 1.7x |
| LZ4 | fast | 933 | lz4rip 1 | 1.29x | 1.09x | 1.45x | ahead | 1.29x | 3.6x |
| LZ4 | even | 292 | fastcompress 2 | 1.06x | 1.02x | 1.11x | ahead | 1.04x | 9.0x |
| LZ4 | dense | 59 | fastcompress 8 | 1.01x | 1.00x | 1.04x | level | 1.21x | 9.2x |
| LZ4 | decode | 2441 | AOCL | 1.70x | 1.46x | 2.13x | ahead | 1.70x | 10.4x |
| Snappy | fast | 1012 | Google snappy 1 | 1.22x | 1.05x | 1.61x | ahead | 1.22x | 5.9x |
| Snappy | even | 445 | klauspost 2 | 1.02x | 0.99x | 1.05x | level | 1.21x | 4.6x |
| Snappy | dense | 68 | klauspost 3 | 1.04x | 1.01x | 1.08x | level | 1.22x | 12.8x |
| Snappy | decode | 2632 | snipsnap | 1.04x | 0.97x | 1.26x | level | 1.04x | 3.4x |

fast and decode: the comparator's time over zipir's; even and dense: its size at zipir's speed.

- Every multiple is the comparator's figure over zipir's: above 1x, zipir is ahead. Median, p10 and p90 are the claim's over the compressible shapes; Time is the comparator's time at its own level.
- Standing is the claim's: level when its median lies within that pair's own measured noise (the median spread of the two tools' rounds inside one batch), so two near-equal figures can read differently when their pairs' noise differs. The dashboard and `report.json` give the noise for every position.
- Memory is the whole process's peak, its program and libraries included: 0.48 to 0.55 MiB for statically linked zipir on an empty input, 2.05 to 2.86 MiB for the comparators, 3.12 MiB for structured-zstd, 3.05 MiB for fastcompress and 4.30 MiB for Google snappy.

## How the numbers are taken

Every ratio sets two tools against each other inside one batch, whose rounds interleave, so both run under the same load. Each figure is the median over the 14 compressible shapes, with the 10th to 90th percentile over shapes beside it. A standing is level when the median is within its pair's within-batch noise of 1x; absolute speeds move by 16.1% at the median between two batches of the same command, so no claim rests on them.

## Presets against the comparators

Each figure draws every tool's levels as compression ratio against speed relative to zipir even, the median over the compressible shapes; up is smaller output, right is faster.

**Figure 2. gzip: the presets against igzip and zlib-ng**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/presets-gzip-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/presets-gzip-light.png">
  <img src="figures/presets-gzip-light.png" alt="gzip compression ratio against speed for zipir's presets and every peer's levels; at zipir's speed zlib-ng would write 10.1% more at even." width="100%">
</picture>

At zipir's speed, zlib-ng would write 10.1% more at even (ahead) and 1.6% more at dense (level).

**Figure 3. zlib: the presets against zlib-ng**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/presets-zlib-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/presets-zlib-light.png">
  <img src="figures/presets-zlib-light.png" alt="zlib compression ratio against speed for zipir's presets and every peer's levels; at zipir's speed zlib-ng would write 7.9% more at even." width="100%">
</picture>

At zipir's speed, zlib-ng would write 7.9% more at even (ahead) and 1.6% more at dense (level).

**Figure 4. raw DEFLATE: the presets against zlib-ng**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/presets-deflate-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/presets-deflate-light.png">
  <img src="figures/presets-deflate-light.png" alt="raw DEFLATE compression ratio against speed for zipir's presets and every peer's levels; at zipir's speed zlib-ng would write 9.7% more at even." width="100%">
</picture>

At zipir's speed, zlib-ng would write 9.7% more at even (ahead) and 1.8% more at dense (level).

**Figure 5. BGZF: the presets against bgzip+zlib-ng and bgzip+libdeflate**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/presets-bgzf-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/presets-bgzf-light.png">
  <img src="figures/presets-bgzf-light.png" alt="BGZF compression ratio against speed for zipir's presets and every peer's levels; at zipir's speed bgzip+libdeflate would write 0.4% more at even." width="100%">
</picture>

At zipir's speed, bgzip+libdeflate would write 0.4% more at even (level) and 0.1% more at dense (level).

**Figure 6. zstd: the presets against structured-zstd and libzstd**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/presets-zstd-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/presets-zstd-light.png">
  <img src="figures/presets-zstd-light.png" alt="zstd compression ratio against speed for zipir's presets and every peer's levels; at zipir's speed libzstd would write 1.1% more at even." width="100%">
</picture>

At zipir's speed, libzstd would write 1.1% more at even (level) and 0.9% more at dense (level).

**Figure 7. LZ4: the presets against lz4rip and fastcompress**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/presets-lz4-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/presets-lz4-light.png">
  <img src="figures/presets-lz4-light.png" alt="LZ4 compression ratio against speed for zipir's presets and every peer's levels; at zipir's speed fastcompress would write 6.3% more at even." width="100%">
</picture>

At zipir's speed, fastcompress would write 6.3% more at even (ahead) and 1.0% more at dense (level). Every LZ4 peer writes blocks that stand alone, of 64 KiB at its first level and of 4 MiB above it; zipir's hold 64 KiB, alone at fast and each referring to the one before at even and dense.

**Figure 8. Snappy: the presets against Google snappy and klauspost**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/presets-snappy-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/presets-snappy-light.png">
  <img src="figures/presets-snappy-light.png" alt="Snappy compression ratio against speed for zipir's presets and every peer's levels; at zipir's speed klauspost would write 2.1% more at even." width="100%">
</picture>

At zipir's speed, klauspost would write 2.1% more at even (level) and 3.8% more at dense (level).

Where each preset's claim is lowest and highest over the compressible shapes:

| Codec | Preset | Claim | Lowest | Shape | Highest | Shape |
| --- | --- | --- | ---: | --- | ---: | --- |
| gzip | fast | time | 0.73x | `image-xray` | 1.11x | `float32-mzml` |
| gzip | even | size | 1.00x | `float64-pride` | 1.24x | `mzml` |
| gzip | dense | size | 1.00x | `source-tree` | 1.20x | `image-xray` |
| zlib | fast | time | 1.16x | `xml` | 4.18x | `float32-mzml` |
| zlib | even | size | 1.03x | `float64-pride` | 1.24x | `image-xray` |
| zlib | dense | size | 1.00x | `bam` | 1.22x | `image-xray` |
| raw DEFLATE | fast | time | 1.19x | `xml` | 4.25x | `float32-mzml` |
| raw DEFLATE | even | size | 1.03x | `pride-xml` | 1.27x | `fastq-public` |
| raw DEFLATE | dense | size | 1.00x | `bam` | 1.16x | `image-xray` |
| BGZF | fast | time | 0.72x | `fastq-synthetic` | 3.44x | `float32-mzml` |
| BGZF | even | size | 0.97x | `image-xray` | 1.10x | `vcf` |
| BGZF | dense | size | 0.96x | `image-xray` | 1.03x | `mzml` |
| zstd | fast | time | 0.80x | `float64-pride` | 1.15x | `fastq-synthetic` |
| zstd | even | size | 0.97x | `image-xray` | 1.08x | `xml` |
| zstd | dense | size | 0.95x | `image-xray` | 1.04x | `xml` |
| LZ4 | fast | time | 1.00x | `float32-mzml` | 1.48x | `text-english` |
| LZ4 | even | size | 1.00x | `float32-mzml` | 1.22x | `xml` |
| LZ4 | dense | size | 1.00x | `image-xray` | 1.11x | `fastq-synthetic` |
| Snappy | fast | time | 0.85x | `fastq-synthetic` | 1.90x | `float64-pride` |
| Snappy | even | size | 0.96x | `text-english` | 1.06x | `bam` |
| Snappy | dense | size | 0.96x | `image-xray` | 1.13x | `xml` |

Shapes where zipir is faster or slower than every level of the comparator have no size at equal speed and enter no median; the comparator's nearest level there:

| Codec | Preset | Shape | zipir is | Its time | Its size |
| --- | --- | --- | --- | ---: | ---: |
| gzip | even | `float32-mzml` | faster | 1.13x | 1.13x |
| gzip | even | `image-xray` | faster | 1.17x | 1.25x |
| zlib | even | `float32-mzml` | faster | 1.02x | 1.13x |
| raw DEFLATE | even | `float32-mzml` | faster | 1.08x | 1.13x |
| BGZF | even | `mzml` | faster | 1.08x | 1.04x |
| LZ4 | dense | `float64-pride` | slower | 0.91x | 1.00x |
| LZ4 | dense | `pride-xml` | slower | 0.95x | 1.00x |
| Snappy | even | `float32-mzml` | faster | 1.17x | 1.00x |
| Snappy | even | `mzml` | faster | 1.04x | 1.00x |
| Snappy | even | `xml` | faster | 1.15x | 1.00x |
| Snappy | dense | `fastq-public` | slower | 0.92x | 1.10x |
| Snappy | dense | `fastq-synthetic` | slower | 0.63x | 1.06x |
| Snappy | dense | `float32-mzml` | slower | 0.83x | 1.00x |
| Snappy | dense | `vcf` | slower | 0.83x | 1.09x |

## Decompression

Every decoder reads the same compressed files in one batch, written by each codec's encoders at their levels, and each peer's time is set against zipir's there.

**Figure 9. every decoder against zipir**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/decode-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/decode-light.png">
  <img src="figures/decode-light.png" alt="Dot rows of each decoder's time over zipir's, grouped by codec; the fastest streaming decoder takes 1.02x to 1.70x zipir's time." width="100%">
</picture>

Each dot is a decoder's time over zipir's, the median over the compressible shapes and input files, and its line the 10th to 90th percentile; right of the dashed 1x line zipir is faster. A hollow dot holds the whole input instead of streaming it.

An LZ4 peer decodes into memory for whole blocks of up to 4 MiB. Taking that memory costs the same for every larger file, so the peer's time comes closer to zipir's as the input grows: AOCL takes 2.35x zipir's time at 1 MiB and 1.22x at 64 MiB.

## Peak memory

Peak resident memory of the whole process, its program and libraries included; nothing is subtracted. It is counted page by page in runs of their own ([`../lib/peaks.py`](../lib/peaks.py)), since the peak that Linux keeps for a process is rounded and can be several hundred KB too low. zipir allocates its fixed workspace before it reads any input and nothing after that; memory counts from the moment it is used, so a small input or a quick preset stays below the workspace's size.

**Figure 10. every tool's peak memory**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/memory-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/memory-light.png">
  <img src="figures/memory-light.png" alt="Dot rows of each tool's peak memory in MiB, one dot per level, grouped by codec; zipir peaks at 0.71 to 1.12 MiB in every format but zstd." width="100%">
</picture>

Each filled dot is the peak at one compression level and the square the peak decoding, the median over the compressible shapes. The numbers on the right are the largest compressing peak and the decoding peak, in MiB.

zipir's fixed workspace in bytes, and the dense preset's peaks against its comparator's:

| Codec | Compress | Decode | zipir dense | Comparator | Its peak | Its growth |
| --- | ---: | ---: | ---: | --- | ---: | ---: |
| gzip | 428,624 | 175,296 | 0.93 MiB | zlib-ng 7 | 2.51 MiB | 0.38 MiB |
| zlib | 428,624 | 175,288 | 0.93 MiB | zlib-ng 7 | 2.28 MiB | 0.22 MiB |
| raw DEFLATE | 428,616 | 175,280 | 0.93 MiB | zlib-ng 7 | 2.28 MiB | 0.22 MiB |
| BGZF | 657,544 | 175,640 | 1.12 MiB | bgzip -l 8 (libdeflate 10) | 4.69 MiB | 1.87 MiB |
| zstd | 5,013,952 | 8,939,904 | 5.08 MiB | libzstd 11 | 26.72 MiB | 24.58 MiB |
| LZ4 | 427,072 | 174,432 | 0.97 MiB | fastcompress 8 | 8.89 MiB | 5.84 MiB |
| Snappy | 427,776 | 146,240 | 0.98 MiB | klauspost 3 | 12.65 MiB | 9.83 MiB |

- Its growth is the comparator's peak less its empty-input peak: the memory it adds as the input arrives.

## Scaling with input size

Prefixes of four inputs from 1 MiB up. At each size, each preset (fast, even and dense) is timed in its own batch beside its comparator, so the claim is that comparator's time over zipir's at each size. A size has no point where one of the two spent half its time or more starting up, or where the middle half of its rounds lie half the median apart.

**Figure 11. gzip: each preset against its comparator as the input grows**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/scaling-gzip-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/scaling-gzip-light.png">
  <img src="figures/scaling-gzip-light.png" alt="A grid of a row per shape and a column per preset, each the comparator's time over zipir's at each input size: fast against igzip 0, 0.76x to 1.06x; even against zlib-ng 5, 1.34x to 1.74x; dense against zlib-ng 7, 1.30x to 2.21x." width="100%">
</picture>

Each column is one preset against the comparator named over it, the comparator's time over zipir's at each size: fast against igzip 0, 0.76x to 1.06x; even against zlib-ng 5, 1.34x to 1.74x; dense against zlib-ng 7, 1.30x to 2.21x. A flat line keeps its standing whatever the input's size; under each size, zipir's own MB/s in that preset.

**Figure 12. BGZF: each preset against its comparator as the input grows**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/scaling-bgzf-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/scaling-bgzf-light.png">
  <img src="figures/scaling-bgzf-light.png" alt="A grid of a row per shape and a column per preset, each the comparator's time over zipir's at each input size: fast against bgzip+zlib-ng 1, 0.66x to 1.45x; even against bgzip+libdeflate 5, 1.29x to 1.44x; dense against bgzip -l 8 (libdeflate 10), 6.63x to 9.47x." width="100%">
</picture>

Each column is one preset against the comparator named over it, the comparator's time over zipir's at each size: fast against bgzip+zlib-ng 1, 0.66x to 1.45x; even against bgzip+libdeflate 5, 1.29x to 1.44x; dense against bgzip -l 8 (libdeflate 10), 6.63x to 9.47x. A flat line keeps its standing whatever the input's size; under each size, zipir's own MB/s in that preset.

**Figure 13. zstd: each preset against its comparator as the input grows**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/scaling-zstd-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/scaling-zstd-light.png">
  <img src="figures/scaling-zstd-light.png" alt="A grid of a row per shape and a column per preset, each the comparator's time over zipir's at each input size: fast against structured-zstd 1, 0.81x to 1.22x; even against libzstd 6, 2.17x to 3.45x; dense against libzstd 11, 2.28x to 5.95x." width="100%">
</picture>

Each column is one preset against the comparator named over it, the comparator's time over zipir's at each size: fast against structured-zstd 1, 0.81x to 1.22x; even against libzstd 6, 2.17x to 3.45x; dense against libzstd 11, 2.28x to 5.95x. A flat line keeps its standing whatever the input's size; under each size, zipir's own MB/s in that preset.

**Figure 14. LZ4: each preset against its comparator as the input grows**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/scaling-lz4-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/scaling-lz4-light.png">
  <img src="figures/scaling-lz4-light.png" alt="A grid of a row per shape and a column per preset, each the comparator's time over zipir's at each input size: fast against lz4rip 1, 1.01x to 1.47x; even against fastcompress 2, 0.74x to 3.66x; dense against fastcompress 8, 1.13x to 2.83x." width="100%">
</picture>

Each column is one preset against the comparator named over it, the comparator's time over zipir's at each size: fast against lz4rip 1, 1.01x to 1.47x; even against fastcompress 2, 0.74x to 3.66x; dense against fastcompress 8, 1.13x to 2.83x. A flat line keeps its standing whatever the input's size; under each size, zipir's own MB/s in that preset.

**Figure 15. Snappy: each preset against its comparator as the input grows**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/scaling-snappy-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/scaling-snappy-light.png">
  <img src="figures/scaling-snappy-light.png" alt="A grid of a row per shape and a column per preset, each the comparator's time over zipir's at each input size: fast against Google snappy 1, 0.94x to 1.60x; even against klauspost 2, 1.07x to 2.68x; dense against klauspost 3, 0.69x to 2.41x." width="100%">
</picture>

Each column is one preset against the comparator named over it, the comparator's time over zipir's at each size: fast against Google snappy 1, 0.94x to 1.60x; even against klauspost 2, 1.07x to 2.68x; dense against klauspost 3, 0.69x to 2.41x. A flat line keeps its standing whatever the input's size; under each size, zipir's own MB/s in that preset.

## Small items

Each item is compressed or decompressed on its own, with a 4-byte length before it that no ratio counts; zipir initializes its compressor or decompressor again for every item, while the peers' adapters reset one context between items.

**Figure 16. small items against each codec's comparator**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/items-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/items-light.png">
  <img src="figures/items-light.png" alt="Dot rows per item set, compressing and decompressing, the comparator's time per item over zipir's; compressing it takes 1.16x to 2.62x zipir's time." width="100%">
</picture>

Each dot is the comparator's time per item over zipir's, the median over the set's item sizes and input levels, with the 10th to 90th percentile; right of the dashed 1x line zipir is faster, and the grey shapes mark AOCL, Google snappy, liblz4, lz4rip and zrip where they compress faster than zipir.

| Codec | Set | Compress | p10 | p90 | Decompress | p10 | p90 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| zlib | `bam-pieces` | 1.65x | 1.51x | 2.39x | 1.34x | 1.24x | 1.44x |
| zlib | `canterbury` | 1.49x | 1.49x | 1.49x | 1.25x | 1.14x | 1.37x |
| zlib | `fastq-public-pieces` | 1.55x | 1.40x | 2.31x | 1.28x | 1.08x | 1.40x |
| zlib | `kernel-sources` | 1.50x | 1.50x | 1.50x | 1.20x | 1.13x | 1.22x |
| zlib | `text-english-pieces` | 1.68x | 1.40x | 2.09x | 1.34x | 1.18x | 1.44x |
| raw DEFLATE | `bam-pieces` | 1.62x | 1.51x | 2.41x | 1.35x | 1.24x | 1.48x |
| raw DEFLATE | `canterbury` | 1.39x | 1.39x | 1.39x | 1.32x | 1.19x | 1.37x |
| raw DEFLATE | `fastq-public-pieces` | 1.49x | 1.39x | 2.35x | 1.29x | 1.20x | 1.44x |
| raw DEFLATE | `kernel-sources` | 1.51x | 1.51x | 1.51x | 1.30x | 1.20x | 1.36x |
| raw DEFLATE | `text-english-pieces` | 1.67x | 1.47x | 2.08x | 1.31x | 1.20x | 1.43x |
| zstd | `bam-pieces` | 2.62x | 2.35x | 3.18x | 1.00x | 0.96x | 1.05x |
| zstd | `canterbury` | 2.22x | 2.22x | 2.22x | 0.85x | 0.85x | 0.85x |
| zstd | `fastq-public-pieces` | 2.55x | 2.32x | 2.87x | 0.88x | 0.80x | 0.97x |
| zstd | `kernel-sources` | 2.57x | 2.57x | 2.57x | 0.97x | 0.85x | 1.20x |
| zstd | `text-english-pieces` | 2.58x | 2.17x | 3.38x | 0.99x | 0.87x | 1.21x |
| LZ4 | `bam-pieces` | 1.24x | 1.08x | 1.94x | 0.87x | 0.84x | 1.00x |
| LZ4 | `canterbury` | 1.16x | 1.16x | 1.16x | - | - | - |
| LZ4 | `fastq-public-pieces` | 1.30x | 1.13x | 2.02x | 0.93x | 0.85x | 1.00x |
| LZ4 | `kernel-sources` | 1.26x | 1.26x | 1.26x | 1.07x | 1.00x | 1.11x |
| LZ4 | `text-english-pieces` | 1.55x | 1.11x | 2.08x | 1.08x | 0.97x | 1.22x |
| Snappy | `bam-pieces` | 1.76x | 1.46x | 1.88x | 1.12x | 0.98x | 1.33x |
| Snappy | `canterbury` | 1.68x | 1.68x | 1.68x | - | - | - |
| Snappy | `fastq-public-pieces` | 1.86x | 1.81x | 1.94x | 1.11x | 1.09x | 1.13x |
| Snappy | `kernel-sources` | 1.52x | 1.52x | 1.52x | 1.13x | 1.13x | 1.13x |
| Snappy | `text-english-pieces` | 1.67x | 1.32x | 1.75x | 1.23x | 1.07x | 1.39x |

- A dash is a set whose pairs were all flagged: a row whose start-up is half its wall time or more, whose rounds spread by half their median or more, or whose net time is not positive is set against nothing.

## Incompressible input

`compressed` and `random` cannot be shrunk: an encoder can only store them, or encode them and write more than it read. They enter no median; here is each preset's comparator on them, its time and size over zipir's.

| Codec | Preset | Shape | Time | Size |
| --- | --- | --- | ---: | ---: |
| gzip | fast | `compressed` | 3.10x | 1.23x |
| gzip | fast | `random` | 2.80x | 1.23x |
| gzip | even | `compressed` | 8.68x | 1.00x |
| gzip | even | `random` | 12.13x | 1.00x |
| gzip | dense | `compressed` | 7.19x | 1.00x |
| gzip | dense | `random` | 12.11x | 1.00x |
| zlib | fast | `compressed` | 8.76x | 1.06x |
| zlib | fast | `random` | 11.73x | 1.05x |
| zlib | even | `compressed` | 8.35x | 1.00x |
| zlib | even | `random` | 12.53x | 1.00x |
| zlib | dense | `compressed` | 6.75x | 1.00x |
| zlib | dense | `random` | 12.34x | 1.00x |
| raw DEFLATE | fast | `compressed` | 11.67x | 1.06x |
| raw DEFLATE | fast | `random` | 9.94x | 1.05x |
| raw DEFLATE | even | `compressed` | 8.40x | 1.00x |
| raw DEFLATE | even | `random` | 13.39x | 1.00x |
| raw DEFLATE | dense | `compressed` | 6.91x | 1.00x |
| raw DEFLATE | dense | `random` | 12.66x | 1.00x |
| BGZF | fast | `compressed` | 5.50x | 1.00x |
| BGZF | fast | `random` | 6.81x | 1.00x |
| BGZF | even | `compressed` | 7.07x | 1.00x |
| BGZF | even | `random` | 7.55x | 1.00x |
| BGZF | dense | `compressed` | 12.45x | 1.00x |
| BGZF | dense | `random` | 14.76x | 1.00x |
| zstd | fast | `compressed` | 0.79x | 1.00x |
| zstd | fast | `random` | 0.76x | 1.00x |
| zstd | even | `compressed` | 1.90x | 1.00x |
| zstd | even | `random` | 1.37x | 1.00x |
| zstd | dense | `compressed` | 4.85x | 1.00x |
| zstd | dense | `random` | 3.99x | 1.00x |
| LZ4 | fast | `compressed` | 0.92x | 1.00x |
| LZ4 | fast | `random` | 0.97x | 1.00x |
| LZ4 | even | `compressed` | 2.53x | 1.00x |
| LZ4 | even | `random` | 2.13x | 1.00x |
| LZ4 | dense | `compressed` | 62.55x | 1.00x |
| LZ4 | dense | `random` | 63.00x | 1.00x |
| Snappy | fast | `compressed` | 1.09x | 1.00x |
| Snappy | fast | `random` | 1.28x | 1.00x |
| Snappy | even | `compressed` | 1.92x | 1.00x |
| Snappy | even | `random` | 1.81x | 1.00x |
| Snappy | dense | `compressed` | 4.96x | 1.00x |
| Snappy | dense | `random` | 4.89x | 1.00x |

## Method

- **Comparators.** Fixed per codec from this run: fast meets the streaming peer whose first timed level is fastest, even and dense the streaming peer whose sweet spot writes the least, at its middle and sweet-spot levels. A peer that holds the whole input (zflate) is shown but is never a comparator. libdeflate, which does so too, is timed in BGZF alone, inside bgzip, where a block is a whole input. Levels below a peer's first lane (zrip's negative levels, zlib-ng 0, which stores) are not timed.
- **Ratios.** Every time ratio is between two tools in the same batch, whose rounds interleave, so both share the load of that moment. Equal speed reads the comparator's levels beside zipir's preset in one batch, the shape's curve batch.
- **Timing.** Every command is first run once and its output decoded by the format's reference decoder and compared with the input. Then every subject of a batch runs in interleaved rounds (5 to 10, scaled to about 3 s a batch), beside a start-up twin, the same command on an empty input, whose median is subtracted. 21% of the rows at each peer's three lanes had 5 rounds, and 88% of those in the curve batches.
- **Peers.** The prime tier of [`tools/peers.tsv`](../../tools/peers.tsv), each engine once, at its three lanes and one level between each pair of lanes; every peer was built from the same commit and passed `tools/qualify.sh` at every level before it was timed. Each C and C++ peer was built with the compiler that makes it faster: clang 23.1.8 for AOCL, Google snappy, bgzip+libdeflate, bgzip+zlib-ng, igzip, and libzstd; gcc 16.2.1 for liblz4 and zlib-ng.

## Limits

- One host and one core: other CPUs, and several threads, are not measured here.
- Other work ran beside the run. Ratios inside a batch hold; absolute speeds differ by 16.1% at the median between two batches of the same command and up to 68% at the 90th percentile, so no claim here rests on an absolute speed.
- Levels above each peer's sweet spot are not run, and zstd levels 12 and up are not compared.
- libdeflate's own gzip, zlib and raw DEFLATE are not run. Its highest levels write less than zipir's dense, in several times the time and with the whole input in memory.
- Small items are timed for zlib, raw DEFLATE, zstd, LZ4, and Snappy only; gzip and BGZF have no small-item mode.

How the numbers are made, and how to run it again: [`../README.md`](../README.md).
