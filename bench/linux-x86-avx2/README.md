<!-- markdownlint-disable MD013 MD033 MD041 -->

# zipir on linux-x86-avx2

zipir's five codecs against pinned peers on one core, every tool timed in the same run: each preset against one fixed comparator per codec, then decompression, memory, input size, and small items.

- `zipir`: *built with `zig build -Doptimize=ReleaseFast` from the `src/` and `build.zig` of the commit that publishes this report, and every peer from that commit's adapters in `tools/`*
- `machine`: *AMD Ryzen 9 3950X 16-Core Processor, Linux x86-64; one pinned core; other work ran beside it (load average 2.4 to 17.2 on 32 threads)*
- `runner`: *Zebrac 0.6.2; [`../lib/report_data.py`](../lib/report_data.py) in this commit writes `measurements.tsv` and `run.tsv` from the run and builds `report.json` from them (`report_data.py --tsv`), and [`../lib/report_readme.py`](../lib/report_readme.py) writes this page from `report.json`*
- `data`:
  - **Shapes**: *16 public inputs ([`../corpus/shapes.tsv`](../corpus/shapes.tsv)); 14 compressible ones carry every median, and `compressed` and `random`, which no encoder can shrink, are shown apart*
  - **Sizes**: *prefixes of four inputs from 1 MiB up, for scaling*
  - **Small items**: *five sets of independent items ([`../corpus/sets.tsv`](../corpus/sets.tsv))*
- `results`: *[`measurements.tsv`](measurements.tsv) holds every measured row and [`run.tsv`](run.tsv) the run's checks and provenance, the data this report is built from; `report.json`, which `report_data.py --tsv` builds from them, is not kept in the repository; [`dashboard.html`](dashboard.html) shows the same report shape by shape, as a page to open in a browser*

## Findings

- In gzip, zlib and raw DEFLATE, zlib-ng 5 and zlib-ng 7 take 1.41x to 1.66x zipir's time against even and dense; at zipir's speed zlib-ng would write 8.0% to 8.2% more (ahead) at even and 1.7% to 1.9% more (level in gzip and raw DEFLATE, ahead in zlib) at dense.
- In BGZF, bgzip+libdeflate 5 and bgzip -l 8 (libdeflate 10) take 1.45x to 7.68x zipir's time against even and dense; at zipir's speed bgzip+libdeflate would write 2.6% more (ahead) at even and 0.4% more (level) at dense.
- In zstd, libzstd 6 and libzstd 11 take 2.44x to 2.89x zipir's time against even and dense; at zipir's speed libzstd would write 0.8% more (level) at even and 0.9% more (level) at dense.
- Fast is faster than zlib-ng 1 in zlib and raw DEFLATE, which take 1.39x its time and write 24.2% more, and slower than igzip 0, bgzip+zlib-ng 1 and structured-zstd 1 in gzip, BGZF and zstd, which take 0.79x to 0.91x its time and write 0.8% to 30.3% more.
- Against each codec's fastest streaming decoder, zipir decodes faster than it in gzip, zlib, raw DEFLATE, BGZF and zstd (igzip 1.25x, zlib-ng 1.39x, zlib-ng 1.41x, bgzip+libdeflate 1.08x, libzstd 1.04x), each its time over zipir's.
- In the DEFLATE formats zipir's whole process peaks at 0.62 to 0.77 MiB and the comparators' at 3.0x to 5.8x that, most of it their program and libraries; in zstd, zipir dense peaks at 4.83 MiB and libzstd 11 at 26.58 MiB.
- At every input size from 1 MiB up, against fast: igzip 0 0.76x to 1.14x zipir fast's time in gzip, bgzip+zlib-ng 1 0.74x to 1.38x in BGZF and structured-zstd 1 0.80x to 1.25x in zstd.
- At every input size from 1 MiB up, against even: zlib-ng 5 1.37x to 1.61x zipir even's time in gzip, bgzip+libdeflate 5 1.28x to 1.57x in BGZF and libzstd 6 1.95x to 3.10x in zstd.
- At every input size from 1 MiB up, against dense: zlib-ng 7 1.22x to 2.26x zipir dense's time in gzip, bgzip -l 8 (libdeflate 10) 7.94x to 10.02x in BGZF and libzstd 11 2.30x to 4.17x in zstd.
- One small item at a time, the comparator takes 1.32x to 1.48x and 1.07x to 1.17x zipir's time per item, compressing and decompressing, in zlib (zlib-ng), 1.30x to 1.51x and 1.07x to 1.13x in raw DEFLATE (zlib-ng) and 2.16x to 2.40x and 0.77x to 0.95x in zstd (libzstd).
- On incompressible input zipir stores the data, while some fast comparators encode it and write up to 23.2% more (igzip 0 on `compressed` in gzip).

## At a glance

**Figure 1. zipir against each codec's comparator**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/summary-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/summary-light.png">
  <img src="figures/summary-light.png" alt="Dot rows for each codec's fast, even, dense and decode against the comparator, as multiples of zipir's time and size; right of the 1x line zipir is ahead. Fast's comparators take 0.79x to 1.39x zipir's time." width="100%">
</picture>

Each dot is the comparator's time or size over zipir's, the median over 14 compressible shapes, and its line the 10th to 90th percentile; right of the dashed 1x line zipir is ahead. Even's and dense's size is the comparator's at zipir's speed, the hollow ring its size at its own level.

| Codec | Preset | zipir MB/s | Comparator | Median | p10 | p90 | Standing | Time | Memory |
| --- | --- | ---: | --- | ---: | ---: | ---: | --- | ---: | ---: |
| gzip | fast | 375 | igzip 0 | 0.79x | 0.73x | 0.83x | behind | 0.79x | 5.0x |
| gzip | even | 131 | zlib-ng 5 | 1.08x | 1.04x | 1.20x | ahead | 1.42x | 3.3x |
| gzip | dense | 82 | zlib-ng 7 | 1.02x | 1.00x | 1.12x | level | 1.66x | 3.3x |
| gzip | decode | 884 | igzip | 1.25x | 1.17x | 1.40x | ahead | 1.25x | 5.8x |
| zlib | fast | 380 | zlib-ng 1 | 1.39x | 1.22x | 2.05x | ahead | 1.39x | 3.0x |
| zlib | even | 129 | zlib-ng 5 | 1.08x | 1.04x | 1.20x | ahead | 1.41x | 3.1x |
| zlib | dense | 82 | zlib-ng 7 | 1.02x | 1.00x | 1.12x | ahead | 1.56x | 3.1x |
| zlib | decode | 945 | zlib-ng | 1.39x | 1.32x | 1.51x | ahead | 1.39x | 2.6x |
| raw DEFLATE | fast | 384 | zlib-ng 1 | 1.39x | 1.22x | 2.06x | ahead | 1.39x | 3.1x |
| raw DEFLATE | even | 128 | zlib-ng 5 | 1.08x | 1.04x | 1.20x | ahead | 1.41x | 3.0x |
| raw DEFLATE | dense | 82 | zlib-ng 7 | 1.02x | 1.00x | 1.12x | level | 1.62x | 3.1x |
| raw DEFLATE | decode | 968 | zlib-ng | 1.41x | 1.34x | 1.51x | ahead | 1.41x | 2.7x |
| BGZF | fast | 232 | bgzip+zlib-ng 1 | 0.81x | 0.76x | 1.53x | behind | 0.81x | 3.9x |
| BGZF | even | 122 | bgzip+libdeflate 5 | 1.03x | 0.99x | 1.08x | ahead | 1.45x | 3.9x |
| BGZF | dense | 94 | bgzip -l 8 (libdeflate 10) | 1.00x | 0.99x | 1.02x | level | 7.68x | 5.8x |
| BGZF | decode | 786 | bgzip+libdeflate | 1.08x | 1.03x | 1.20x | ahead | 1.08x | 4.2x |
| zstd | fast | 375 | structured-zstd 1 | 0.91x | 0.83x | 1.05x | behind | 0.91x | 3.1x |
| zstd | even | 207 | libzstd 6 | 1.01x | 0.97x | 1.04x | level | 2.44x | 2.0x |
| zstd | dense | 73 | libzstd 11 | 1.01x | 0.98x | 1.04x | level | 2.89x | 5.5x |
| zstd | decode | 878 | libzstd | 1.04x | 0.98x | 1.08x | ahead | 1.04x | 1.6x |

fast and decode: the comparator's time over zipir's; even and dense: its size at zipir's speed.

- Every multiple is the comparator's figure over zipir's: above 1x, zipir is ahead. Median, p10 and p90 are the claim's over the compressible shapes; Time is the comparator's time at its own level.
- Standing is the claim's: level when its median lies within that pair's own measured noise (the median spread of the two tools' rounds inside one batch), so two near-equal figures can read differently when their pairs' noise differs: here gzip dense at 1.019x reads level (noise ±2.6%) and zlib dense at 1.018x reads ahead (noise ±1.5%). The dashboard and `report.json` give the noise for every position.
- Memory is the whole process's peak, its program and libraries included: about 0.6 MiB for statically linked zipir on an empty input, 1.6 to 2.7 MiB for the dynamically linked peers.

## How the numbers are taken

Every ratio sets two tools against each other inside one batch, whose rounds interleave, so both run under the same load. Each figure is the median over the 14 compressible shapes, with the 10th to 90th percentile over shapes beside it. A standing is level when the median is within its pair's within-batch noise of 1x; absolute speeds move by 0.7% at the median between two batches of the same command, so no claim rests on them.

## Presets against the comparators

Each figure draws every tool's levels as compression ratio against speed relative to zipir even, the median over the compressible shapes; up is smaller output, right is faster.

**Figure 2. gzip: the presets against igzip and zlib-ng**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/presets-gzip-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/presets-gzip-light.png">
  <img src="figures/presets-gzip-light.png" alt="gzip compression ratio against speed for zipir's presets and every peer's levels; at zipir's speed zlib-ng would write 8.0% more at even." width="100%">
</picture>

At zipir's speed, zlib-ng would write 8.0% more at even (ahead) and 1.9% more at dense (level). Read from its three lane levels alone, even gives +15.1%, because a line between widely spaced levels cuts across a bending curve.

**Figure 3. zlib: the presets against zlib-ng**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/presets-zlib-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/presets-zlib-light.png">
  <img src="figures/presets-zlib-light.png" alt="zlib compression ratio against speed for zipir's presets and every peer's levels; at zipir's speed zlib-ng would write 8.2% more at even." width="100%">
</picture>

At zipir's speed, zlib-ng would write 8.2% more at even (ahead) and 1.8% more at dense (ahead). Read from its three lane levels alone, even gives +14.3%, because a line between widely spaced levels cuts across a bending curve.

**Figure 4. raw DEFLATE: the presets against zlib-ng**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/presets-deflate-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/presets-deflate-light.png">
  <img src="figures/presets-deflate-light.png" alt="raw DEFLATE compression ratio against speed for zipir's presets and every peer's levels; at zipir's speed zlib-ng would write 8.1% more at even." width="100%">
</picture>

At zipir's speed, zlib-ng would write 8.1% more at even (ahead) and 1.7% more at dense (level). Read from its three lane levels alone, even gives +14.7%, because a line between widely spaced levels cuts across a bending curve.

**Figure 5. BGZF: the presets against bgzip+zlib-ng and bgzip+libdeflate**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/presets-bgzf-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/presets-bgzf-light.png">
  <img src="figures/presets-bgzf-light.png" alt="BGZF compression ratio against speed for zipir's presets and every peer's levels; at zipir's speed bgzip+libdeflate would write 2.6% more at even." width="100%">
</picture>

At zipir's speed, bgzip+libdeflate would write 2.6% more at even (ahead) and 0.4% more at dense (level).

**Figure 6. zstd: the presets against structured-zstd and libzstd**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/presets-zstd-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/presets-zstd-light.png">
  <img src="figures/presets-zstd-light.png" alt="zstd compression ratio against speed for zipir's presets and every peer's levels; at zipir's speed libzstd would write 0.8% more at even." width="100%">
</picture>

At zipir's speed, libzstd would write 0.8% more at even (level) and 0.9% more at dense (level). Read from its three lane levels alone, even gives +3.2%, because a line between widely spaced levels cuts across a bending curve.

Where each preset's claim is lowest and highest over the compressible shapes:

| Codec | Preset | Claim | Lowest | Shape | Highest | Shape |
| --- | --- | --- | ---: | --- | ---: | --- |
| gzip | fast | time | 0.72x | `image-xray` | 1.12x | `float32-mzml` |
| gzip | even | size | 1.02x | `float64-pride` | 1.20x | `image-xray` |
| gzip | dense | size | 1.00x | `bam` | 1.17x | `image-xray` |
| zlib | fast | time | 1.17x | `xml` | 4.12x | `float32-mzml` |
| zlib | even | size | 1.02x | `float64-pride` | 1.20x | `image-xray` |
| zlib | dense | size | 1.00x | `bam` | 1.17x | `image-xray` |
| raw DEFLATE | fast | time | 1.18x | `xml` | 4.16x | `float32-mzml` |
| raw DEFLATE | even | size | 1.02x | `float64-pride` | 1.21x | `mzml` |
| raw DEFLATE | dense | size | 1.00x | `bam` | 1.16x | `image-xray` |
| BGZF | fast | time | 0.76x | `bam` | 2.82x | `float32-mzml` |
| BGZF | even | size | 0.97x | `image-xray` | 1.10x | `xml` |
| BGZF | dense | size | 0.96x | `image-xray` | 1.02x | `mzml` |
| zstd | fast | time | 0.82x | `mzml` | 1.08x | `fastq-synthetic` |
| zstd | even | size | 0.94x | `image-xray` | 1.04x | `fastq-public` |
| zstd | dense | size | 0.95x | `image-xray` | 1.04x | `fastq-public` |

Shapes where zipir is faster or slower than every level of the comparator have no size at equal speed and enter no median; the comparator's nearest level there:

| Codec | Preset | Shape | zipir is | Its time | Its size |
| --- | --- | --- | --- | ---: | ---: |
| gzip | even | `float32-mzml` | faster | 1.07x | 1.13x |
| zlib | even | `float32-mzml` | faster | 1.07x | 1.13x |
| raw DEFLATE | even | `float32-mzml` | faster | 1.06x | 1.13x |

## Decompression

Every decoder reads the same compressed files in one batch, written by each codec's encoders at their levels, and each peer's time is set against zipir's there.

**Figure 7. every decoder against zipir**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/decode-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/decode-light.png">
  <img src="figures/decode-light.png" alt="Dot rows of each decoder's time over zipir's, grouped by codec; the fastest streaming decoder takes 1.04x to 1.41x zipir's time." width="100%">
</picture>

Each dot is a decoder's time over zipir's, the median over the compressible shapes and input files, and its line the 10th to 90th percentile; right of the dashed 1x line zipir is faster. A hollow dot holds the whole input instead of streaming it.

## Peak memory

Peak resident memory of the whole process, its program and libraries included; zipir allocates its fixed workspace before it reads any input, so an empty-input run already holds it and nothing is subtracted.

**Figure 8. every tool's peak memory**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/memory-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/memory-light.png">
  <img src="figures/memory-light.png" alt="Dot rows of each tool's peak memory in MiB, one dot per level, grouped by codec; zipir peaks at 0.62 to 0.77 MiB in the DEFLATE formats." width="100%">
</picture>

Each filled dot is the peak at one compression level and the square the peak decoding, the median over the compressible shapes. The numbers on the right are the largest compressing peak and the decoding peak, in MiB.

zipir's fixed workspace in bytes, and the dense preset's peaks against its comparator's:

| Codec | Compress | Decode | zipir dense | Comparator | Its peak | Its growth |
| --- | ---: | ---: | ---: | --- | ---: | ---: |
| gzip | 428,632 | 175,296 | 0.63 MiB | zlib-ng 7 | 2.10 MiB | 0.24 MiB |
| zlib | 428,632 | 175,160 | 0.62 MiB | zlib-ng 7 | 1.90 MiB | 0.17 MiB |
| raw DEFLATE | 428,632 | 175,152 | 0.62 MiB | zlib-ng 7 | 1.90 MiB | 0.07 MiB |
| BGZF | 657,552 | 175,520 | 0.77 MiB | bgzip -l 8 (libdeflate 10) | 4.49 MiB | 2.11 MiB |
| zstd | 5,013,952 | 8,808,832 | 4.83 MiB | libzstd 11 | 26.58 MiB | 24.81 MiB |

- Its growth is the comparator's peak less its empty-input peak: the memory it adds as the input arrives.

## Scaling with input size

Prefixes of four inputs from 1 MiB up. At each size, each preset (fast, even and dense) is timed in its own batch beside its comparator, so the claim is that comparator's time over zipir's at each size.

**Figure 9. gzip: each preset against its comparator as the input grows**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/scaling-gzip-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/scaling-gzip-light.png">
  <img src="figures/scaling-gzip-light.png" alt="A grid of a row per shape and a column per preset, each the comparator's time over zipir's at each input size: fast against igzip 0, 0.76x to 1.14x; even against zlib-ng 5, 1.37x to 1.61x; dense against zlib-ng 7, 1.22x to 2.26x." width="100%">
</picture>

Each column is one preset against the comparator named over it, the comparator's time over zipir's at each size: fast against igzip 0, 0.76x to 1.14x; even against zlib-ng 5, 1.37x to 1.61x; dense against zlib-ng 7, 1.22x to 2.26x. A flat line keeps its standing whatever the input's size; under each size, zipir's own MB/s in that preset.

**Figure 10. BGZF: each preset against its comparator as the input grows**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/scaling-bgzf-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/scaling-bgzf-light.png">
  <img src="figures/scaling-bgzf-light.png" alt="A grid of a row per shape and a column per preset, each the comparator's time over zipir's at each input size: fast against bgzip+zlib-ng 1, 0.74x to 1.38x; even against bgzip+libdeflate 5, 1.28x to 1.57x; dense against bgzip -l 8 (libdeflate 10), 7.94x to 10.02x." width="100%">
</picture>

Each column is one preset against the comparator named over it, the comparator's time over zipir's at each size: fast against bgzip+zlib-ng 1, 0.74x to 1.38x; even against bgzip+libdeflate 5, 1.28x to 1.57x; dense against bgzip -l 8 (libdeflate 10), 7.94x to 10.02x. A flat line keeps its standing whatever the input's size; under each size, zipir's own MB/s in that preset.

**Figure 11. zstd: each preset against its comparator as the input grows**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/scaling-zstd-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/scaling-zstd-light.png">
  <img src="figures/scaling-zstd-light.png" alt="A grid of a row per shape and a column per preset, each the comparator's time over zipir's at each input size: fast against structured-zstd 1, 0.80x to 1.25x; even against libzstd 6, 1.95x to 3.10x; dense against libzstd 11, 2.30x to 4.17x." width="100%">
</picture>

Each column is one preset against the comparator named over it, the comparator's time over zipir's at each size: fast against structured-zstd 1, 0.80x to 1.25x; even against libzstd 6, 1.95x to 3.10x; dense against libzstd 11, 2.30x to 4.17x. A flat line keeps its standing whatever the input's size; under each size, zipir's own MB/s in that preset.

## Small items

Each item is compressed or decompressed on its own, with a 4-byte length before it that no ratio counts; zipir initializes its compressor or decompressor again for every item, while the C adapters reset one context between items.

**Figure 12. small items against each codec's comparator**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/items-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/items-light.png">
  <img src="figures/items-light.png" alt="Dot rows per item set, compressing and decompressing, the comparator's time per item over zipir's; compressing it takes 1.30x to 2.40x zipir's time." width="100%">
</picture>

Each dot is the comparator's time per item over zipir's, the median over the set's item sizes and input levels, with the 10th to 90th percentile; right of the dashed 1x line zipir is faster, and a triangle marks zrip where it compresses faster than zipir.

| Codec | Set | Compress | p10 | p90 | Decompress | p10 | p90 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| zlib | `bam-pieces` | 1.45x | 1.37x | 1.90x | 1.15x | 1.02x | 1.31x |
| zlib | `canterbury` | 1.32x | 1.32x | 1.32x | 1.17x | 1.17x | 1.22x |
| zlib | `fastq-public-pieces` | 1.35x | 1.28x | 2.01x | 1.13x | 1.02x | 1.24x |
| zlib | `kernel-sources` | 1.41x | 1.41x | 1.41x | 1.07x | 1.06x | 1.08x |
| zlib | `text-english-pieces` | 1.48x | 1.35x | 1.75x | 1.14x | 1.04x | 1.25x |
| raw DEFLATE | `bam-pieces` | 1.44x | 1.34x | 1.91x | 1.13x | 1.01x | 1.34x |
| raw DEFLATE | `canterbury` | 1.30x | 1.30x | 1.30x | 1.09x | 1.09x | 1.19x |
| raw DEFLATE | `fastq-public-pieces` | 1.35x | 1.28x | 1.99x | 1.12x | 1.02x | 1.26x |
| raw DEFLATE | `kernel-sources` | 1.40x | 1.40x | 1.40x | 1.07x | 1.07x | 1.08x |
| raw DEFLATE | `text-english-pieces` | 1.51x | 1.32x | 1.75x | 1.13x | 0.97x | 1.22x |
| zstd | `bam-pieces` | 2.20x | 1.59x | 2.60x | 0.77x | 0.74x | 0.95x |
| zstd | `canterbury` | 2.25x | 2.25x | 2.25x | 0.95x | 0.94x | 0.97x |
| zstd | `fastq-public-pieces` | 2.16x | 1.59x | 2.48x | 0.81x | 0.75x | 0.86x |
| zstd | `kernel-sources` | 2.40x | 2.40x | 2.40x | 0.86x | 0.82x | 0.90x |
| zstd | `text-english-pieces` | 2.18x | 1.74x | 2.88x | 0.79x | 0.75x | 0.89x |

- A dash is a set whose pairs were all flagged: a row whose start-up is half its wall time or more, whose rounds spread by half their median or more, or whose net time is not positive is set against nothing.

## Incompressible input

`compressed` and `random` cannot be shrunk: an encoder can only store them, or encode them and write more than it read. They enter no median; here is each preset's comparator on them, its time and size over zipir's.

| Codec | Preset | Shape | Time | Size |
| --- | --- | --- | ---: | ---: |
| gzip | fast | `compressed` | 2.75x | 1.23x |
| gzip | fast | `random` | 3.12x | 1.23x |
| gzip | even | `compressed` | 7.02x | 1.00x |
| gzip | even | `random` | 10.14x | 1.00x |
| gzip | dense | `compressed` | 6.19x | 1.00x |
| gzip | dense | `random` | 9.70x | 1.00x |
| zlib | fast | `compressed` | 10.55x | 1.06x |
| zlib | fast | `random` | 12.06x | 1.05x |
| zlib | even | `compressed` | 7.08x | 1.00x |
| zlib | even | `random` | 10.39x | 1.00x |
| zlib | dense | `compressed` | 6.47x | 1.00x |
| zlib | dense | `random` | 9.88x | 1.00x |
| raw DEFLATE | fast | `compressed` | 10.73x | 1.06x |
| raw DEFLATE | fast | `random` | 12.34x | 1.05x |
| raw DEFLATE | even | `compressed` | 7.14x | 1.00x |
| raw DEFLATE | even | `random` | 10.62x | 1.00x |
| raw DEFLATE | dense | `compressed` | 6.61x | 1.00x |
| raw DEFLATE | dense | `random` | 10.03x | 1.00x |
| BGZF | fast | `compressed` | 4.45x | 1.00x |
| BGZF | fast | `random` | 4.83x | 1.00x |
| BGZF | even | `compressed` | 6.05x | 1.00x |
| BGZF | even | `random` | 6.68x | 1.00x |
| BGZF | dense | `compressed` | 11.06x | 1.00x |
| BGZF | dense | `random` | 12.73x | 1.00x |
| zstd | fast | `compressed` | 0.79x | 1.00x |
| zstd | fast | `random` | 0.77x | 1.00x |
| zstd | even | `compressed` | 1.69x | 1.00x |
| zstd | even | `random` | 1.38x | 1.00x |
| zstd | dense | `compressed` | 3.96x | 1.00x |
| zstd | dense | `random` | 3.52x | 1.00x |

## Method

- **Comparators.** Fixed per codec from this run: fast meets the streaming peer whose first timed level is fastest, even and dense the streaming peer whose sweet spot writes the least, at its middle and sweet-spot levels. A peer that holds the whole input (zflate) is shown but is never a comparator. Levels below a peer's first lane (zrip's negative levels, zlib-ng 0, which stores) are not timed.
- **Ratios.** Every time ratio is between two tools in the same batch, whose rounds interleave, so both share the load of that moment. Equal speed reads each comparator level against zipir in its own batch, carried to the preset through zipir's three presets timed together in the shape's curve batch.
- **Timing.** Every command is first run once and its output decoded by the format's reference decoder and compared with the input. Then every subject of a batch runs in interleaved rounds (5 to 10, scaled to about 3 s a batch), beside a start-up twin, the same command on an empty input, whose median is subtracted. 24% of the main rows had 5 rounds, and the widest gaps between batches are among them.
- **Peers.** The prime tier of [`tools/peers.tsv`](../../tools/peers.tsv), each engine once, at its three lanes and one level between each pair of lanes; every peer was built from the same commit and passed `tools/qualify.sh` at every level before it was timed.

## Limits

- One host and one core: other CPUs, and several threads, are not measured here.
- Other work ran beside the run. Ratios inside a batch hold; absolute speeds differ by 0.7% at the median between two batches of the same command and up to 2% at the 90th percentile, so no claim here rests on an absolute speed.
- Levels above each peer's sweet spot are not run, and zstd levels 12 and up are not compared.
- Small items are timed for zlib, raw DEFLATE, and zstd only; gzip and BGZF have no small-item mode.

How the numbers are made, and how to run it again: [`../README.md`](../README.md).
