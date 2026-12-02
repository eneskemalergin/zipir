<!-- markdownlint-disable MD013 MD033 MD041 -->

# zipir on linux-x86-avx2

zipir's five codecs against pinned peers on one core, every tool timed in the same run: each preset against one fixed comparator per codec, then decompression, memory, input size, and small items.

- `zipir`: *built with `zig build -Doptimize=ReleaseFast` from the `src/` and `build.zig` of the commit that publishes this report, and every peer from that commit's adapters in `tools/`*
- `machine`: *AMD Ryzen 9 3950X 16-Core Processor, Linux x86-64; one pinned core; other work ran beside it (load average 7.4 to 20.5 on 32 threads)*
- `runner`: *Zebrac 0.6.2; [`../lib/report_data.py`](../lib/report_data.py) in this commit writes `measurements.tsv` and `run.tsv` from the run and builds `report.json` from them (`report_data.py --tsv`), and [`../lib/report_readme.py`](../lib/report_readme.py) writes this page from `report.json`*
- `data`:
  - **Shapes**: *16 public inputs ([`../corpus/shapes.tsv`](../corpus/shapes.tsv)); 14 compressible ones carry every median, and `compressed` and `random`, which no encoder can shrink, are shown apart*
  - **Sizes**: *prefixes of four inputs from 1 MiB up, for scaling*
  - **Small items**: *five sets of independent items ([`../corpus/sets.tsv`](../corpus/sets.tsv))*
- `results`: *[`measurements.tsv`](measurements.tsv) holds every measured row and [`run.tsv`](run.tsv) the run's checks and provenance, the data this report is built from; `report.json`, which `report_data.py --tsv` builds from them, is not kept in the repository; [`dashboard.html`](dashboard.html) shows the same report shape by shape, as a page to open in a browser*

## Findings

- In gzip, zlib and raw DEFLATE, zlib-ng 5 and zlib-ng 7 take 1.42x to 1.64x zipir's time against even and dense; at zipir's speed zlib-ng would write 8.6% to 11.1% more (ahead) at even and 1.5% to 1.8% more (level) at dense.
- In BGZF, bgzip+libdeflate 5 and bgzip -l 8 (libdeflate 10) take 1.40x to 7.39x zipir's time against even and dense; at zipir's speed bgzip+libdeflate would write 2.5% more (level) at even and 0.4% more (level) at dense.
- In zstd, libzstd 6 and libzstd 11 take 2.49x to 3.25x zipir's time against even and dense; at zipir's speed libzstd would write 0.9% more (level) at even and 1.0% more (level) at dense.
- Fast is faster than zlib-ng 1 in zlib and raw DEFLATE, which take 1.39x to 1.41x its time and write 24.2% more, and slower than igzip 0, bgzip+zlib-ng 1 and structured-zstd 1 in gzip, BGZF and zstd, which take 0.78x to 0.89x its time and write 0.8% to 30.3% more.
- Against each codec's fastest streaming decoder, zipir decodes faster than it in gzip, zlib, raw DEFLATE and BGZF (igzip 1.26x, zlib-ng 1.39x, zlib-ng 1.39x, bgzip+libdeflate 1.07x), and level with it in zstd (libzstd 1.05x), each its time over zipir's.
- In the DEFLATE formats zipir's whole process peaks at 0.61 to 0.77 MiB and the comparators' at 3.1x to 5.6x that, most of it their program and libraries; in zstd, zipir dense peaks at 4.83 MiB and libzstd 11 at 26.59 MiB.
- At every input size from 1 MiB up, the even comparator takes 1.41x to 1.65x zipir even's time in gzip (zlib-ng 5), 1.29x to 2.17x in BGZF (bgzip+libdeflate 5) and 1.89x to 3.15x in zstd (libzstd 6).
- One small item at a time, the comparator takes 1.27x to 1.50x and 1.10x to 1.19x zipir's time per item, compressing and decompressing, in zlib (zlib-ng), 1.35x to 1.71x and 1.12x to 1.18x in raw DEFLATE (zlib-ng) and 2.09x to 2.37x and 0.78x to 0.97x in zstd (libzstd).
- On incompressible input zipir stores the data, while some fast comparators encode it and write up to 23.2% more (igzip 0 on `compressed` in gzip).

## At a glance

**Figure 1. zipir against each codec's comparator**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/summary-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/summary-light.png">
  <img src="figures/summary-light.png" alt="Dot rows for each codec's fast, even, dense and decode against the comparator, as multiples of zipir's time and size; right of the 1x line zipir is ahead. Fast's comparators take 0.78x to 1.41x zipir's time." width="100%">
</picture>

Each dot is the comparator's time or size over zipir's, the median over 14 compressible shapes, and its line the 10th to 90th percentile; right of the dashed 1x line zipir is ahead. Even's and dense's size is the comparator's at zipir's speed, the hollow ring its size at its own level.

| Codec | Preset | zipir MB/s | Comparator | Median | p10 | p90 | Standing | Time | Memory |
| --- | --- | ---: | --- | ---: | ---: | ---: | --- | ---: | ---: |
| gzip | fast | 352 | igzip 0 | 0.78x | 0.71x | 0.85x | behind | 0.78x | 5.0x |
| gzip | even | 114 | zlib-ng 5 | 1.11x | 1.04x | 1.21x | ahead | 1.45x | 3.4x |
| gzip | dense | 72 | zlib-ng 7 | 1.02x | 1.00x | 1.13x | level | 1.54x | 3.3x |
| gzip | decode | 891 | igzip | 1.26x | 1.17x | 1.37x | ahead | 1.26x | 5.8x |
| zlib | fast | 327 | zlib-ng 1 | 1.41x | 1.10x | 2.05x | ahead | 1.41x | 3.1x |
| zlib | even | 126 | zlib-ng 5 | 1.09x | 1.04x | 1.21x | ahead | 1.43x | 3.1x |
| zlib | dense | 76 | zlib-ng 7 | 1.02x | 1.00x | 1.12x | level | 1.64x | 3.1x |
| zlib | decode | 938 | zlib-ng | 1.39x | 1.28x | 1.50x | ahead | 1.39x | 2.7x |
| raw DEFLATE | fast | 379 | zlib-ng 1 | 1.39x | 1.20x | 1.93x | ahead | 1.39x | 3.1x |
| raw DEFLATE | even | 130 | zlib-ng 5 | 1.09x | 1.04x | 1.19x | ahead | 1.42x | 3.1x |
| raw DEFLATE | dense | 72 | zlib-ng 7 | 1.02x | 1.00x | 1.10x | level | 1.62x | 3.1x |
| raw DEFLATE | decode | 938 | zlib-ng | 1.39x | 1.29x | 1.52x | ahead | 1.39x | 2.7x |
| BGZF | fast | 227 | bgzip+zlib-ng 1 | 0.81x | 0.76x | 1.54x | behind | 0.81x | 3.8x |
| BGZF | even | 120 | bgzip+libdeflate 5 | 1.03x | 0.99x | 1.08x | level | 1.40x | 4.0x |
| BGZF | dense | 83 | bgzip -l 8 (libdeflate 10) | 1.00x | 0.99x | 1.02x | level | 7.39x | 5.6x |
| BGZF | decode | 845 | bgzip+libdeflate | 1.07x | 1.01x | 1.20x | ahead | 1.07x | 4.2x |
| zstd | fast | 365 | structured-zstd 1 | 0.89x | 0.82x | 1.07x | behind | 0.89x | 3.1x |
| zstd | even | 194 | libzstd 6 | 1.01x | 0.97x | 1.04x | level | 2.49x | 2.0x |
| zstd | dense | 66 | libzstd 11 | 1.01x | 0.98x | 1.04x | level | 3.25x | 5.5x |
| zstd | decode | 824 | libzstd | 1.05x | 0.95x | 1.10x | level | 1.05x | 1.6x |

fast and decode: the comparator's time over zipir's; even and dense: its size at zipir's speed.

- Every multiple is the comparator's figure over zipir's: above 1x, zipir is ahead. Median, p10 and p90 are the claim's over the compressible shapes; Time is the comparator's time at its own level.
- Standing is the claim's: level when its median is within the pair's within-batch noise of 1x.
- Memory is the whole process's peak, its program and libraries included: about 0.6 MiB for statically linked zipir on an empty input, 1.6 to 2.7 MiB for the dynamically linked peers.

## How the numbers are taken

Every ratio sets two tools against each other inside one batch, whose rounds interleave, so both run under the same load. Each figure is the median over the 14 compressible shapes, with the 10th to 90th percentile over shapes beside it. A standing is level when the median is within its pair's within-batch noise of 1x; absolute speeds move by 3.4% at the median between two batches of the same command, so no claim rests on them.

## Presets against the comparators

Each figure draws every tool's levels as compression ratio against speed relative to zipir even, the median over the compressible shapes; up is smaller output, right is faster.

**Figure 2. gzip: the presets against igzip and zlib-ng**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/presets-gzip-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/presets-gzip-light.png">
  <img src="figures/presets-gzip-light.png" alt="gzip compression ratio against speed for zipir's presets and every peer's levels; at zipir's speed zlib-ng would write 11.1% more at even." width="100%">
</picture>

At zipir's speed, zlib-ng would write 11.1% more at even (ahead) and 1.8% more at dense (level).

**Figure 3. zlib: the presets against zlib-ng**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/presets-zlib-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/presets-zlib-light.png">
  <img src="figures/presets-zlib-light.png" alt="zlib compression ratio against speed for zipir's presets and every peer's levels; at zipir's speed zlib-ng would write 8.7% more at even." width="100%">
</picture>

At zipir's speed, zlib-ng would write 8.7% more at even (ahead) and 1.8% more at dense (level). Read from its three lane levels alone, even gives +13.2%, because a line between widely spaced levels cuts across a bending curve.

**Figure 4. raw DEFLATE: the presets against zlib-ng**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/presets-deflate-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/presets-deflate-light.png">
  <img src="figures/presets-deflate-light.png" alt="raw DEFLATE compression ratio against speed for zipir's presets and every peer's levels; at zipir's speed zlib-ng would write 8.6% more at even." width="100%">
</picture>

At zipir's speed, zlib-ng would write 8.6% more at even (ahead) and 1.5% more at dense (level). Read from its three lane levels alone, even gives +13.2%, because a line between widely spaced levels cuts across a bending curve.

**Figure 5. BGZF: the presets against bgzip+zlib-ng and bgzip+libdeflate**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/presets-bgzf-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/presets-bgzf-light.png">
  <img src="figures/presets-bgzf-light.png" alt="BGZF compression ratio against speed for zipir's presets and every peer's levels; at zipir's speed bgzip+libdeflate would write 2.5% more at even." width="100%">
</picture>

At zipir's speed, bgzip+libdeflate would write 2.5% more at even (level) and 0.4% more at dense (level).

**Figure 6. zstd: the presets against structured-zstd and libzstd**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/presets-zstd-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/presets-zstd-light.png">
  <img src="figures/presets-zstd-light.png" alt="zstd compression ratio against speed for zipir's presets and every peer's levels; at zipir's speed libzstd would write 0.9% more at even." width="100%">
</picture>

At zipir's speed, libzstd would write 0.9% more at even (level) and 1.0% more at dense (level).

Where each preset's claim is lowest and highest over the compressible shapes:

| Codec | Preset | Claim | Lowest | Shape | Highest | Shape |
| --- | --- | --- | ---: | --- | ---: | --- |
| gzip | fast | time | 0.70x | `pride-xml` | 1.12x | `float32-mzml` |
| gzip | even | size | 1.02x | `float64-pride` | 1.21x | `image-xray` |
| gzip | dense | size | 1.00x | `bam` | 1.17x | `image-xray` |
| zlib | fast | time | 1.09x | `fastq-public` | 4.13x | `float32-mzml` |
| zlib | even | size | 1.02x | `float64-pride` | 1.21x | `mzml` |
| zlib | dense | size | 1.00x | `source-tree` | 1.16x | `image-xray` |
| raw DEFLATE | fast | time | 1.10x | `xml` | 4.35x | `float32-mzml` |
| raw DEFLATE | even | size | 1.02x | `float64-pride` | 1.21x | `mzml` |
| raw DEFLATE | dense | size | 1.00x | `bam` | 1.12x | `image-xray` |
| BGZF | fast | time | 0.66x | `fastq-synthetic` | 2.78x | `float32-mzml` |
| BGZF | even | size | 0.97x | `image-xray` | 1.08x | `vcf` |
| BGZF | dense | size | 0.96x | `image-xray` | 1.03x | `mzml` |
| zstd | fast | time | 0.82x | `fastq-public` | 1.14x | `fastq-synthetic` |
| zstd | even | size | 0.94x | `image-xray` | 1.04x | `fastq-public` |
| zstd | dense | size | 0.95x | `image-xray` | 1.04x | `xml` |

Shapes where zipir is faster or slower than every level of the comparator have no size at equal speed and enter no median; the comparator's nearest level there:

| Codec | Preset | Shape | zipir is | Its time | Its size |
| --- | --- | --- | --- | ---: | ---: |
| zlib | even | `float32-mzml` | faster | 1.07x | 1.13x |
| raw DEFLATE | even | `float32-mzml` | faster | 1.13x | 1.13x |
| raw DEFLATE | dense | `float32-mzml` | faster | 1.02x | 1.13x |

## Decompression

Every decoder reads the same compressed files in one batch, written by each codec's encoders at their levels, and each peer's time is set against zipir's there.

**Figure 7. every decoder against zipir**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/decode-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/decode-light.png">
  <img src="figures/decode-light.png" alt="Dot rows of each decoder's time over zipir's, grouped by codec; the fastest streaming decoder takes 1.05x to 1.39x zipir's time." width="100%">
</picture>

Each dot is a decoder's time over zipir's, the median over the compressible shapes and input files, and its line the 10th to 90th percentile; right of the dashed 1x line zipir is faster. A hollow dot holds the whole input instead of streaming it.

## Peak memory

Peak resident memory of the whole process, its program and libraries included; zipir allocates its fixed workspace before it reads any input, so an empty-input run already holds it and nothing is subtracted.

**Figure 8. every tool's peak memory**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/memory-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/memory-light.png">
  <img src="figures/memory-light.png" alt="Dot rows of each tool's peak memory in MiB, one dot per level, grouped by codec; zipir peaks at 0.61 to 0.77 MiB in the DEFLATE formats." width="100%">
</picture>

Each filled dot is the peak at one compression level and the square the peak decoding, the median over the compressible shapes. The numbers on the right are the largest compressing peak and the decoding peak, in MiB.

zipir's fixed workspace in bytes, and the dense preset's peaks against its comparator's:

| Codec | Compress | Decode | zipir dense | Comparator | Its peak | Its growth |
| --- | ---: | ---: | ---: | --- | ---: | ---: |
| gzip | 428,632 | 175,296 | 0.63 MiB | zlib-ng 7 | 2.10 MiB | 0.25 MiB |
| zlib | 428,632 | 175,160 | 0.61 MiB | zlib-ng 7 | 1.90 MiB | 0.09 MiB |
| raw DEFLATE | 428,632 | 175,152 | 0.61 MiB | zlib-ng 7 | 1.90 MiB | 0.21 MiB |
| BGZF | 657,552 | 175,520 | 0.77 MiB | bgzip -l 8 (libdeflate 10) | 4.33 MiB | 2.03 MiB |
| zstd | 5,013,952 | 8,808,832 | 4.83 MiB | libzstd 11 | 26.59 MiB | 24.76 MiB |

- Its growth is the comparator's peak less its empty-input peak: the memory it adds as the input arrives.

## Scaling with input size

Prefixes of four inputs from 1 MiB up, each size one batch holding zipir even and the codec's even comparator, so the claim is the comparator's time over zipir's at each size; the fast and dense presets were timed without a comparator here.

**Figure 9. gzip: zlib-ng 5 against zipir even as the input grows**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/scaling-gzip-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/scaling-gzip-light.png">
  <img src="figures/scaling-gzip-light.png" alt="One panel per shape: zlib-ng 5's time over zipir even's at each input size, 1.41x to 1.65x over every shape and size." width="100%">
</picture>

zlib-ng 5 takes 1.41x to 1.65x zipir even's time over every shape and size; a flat line keeps its standing whatever the input's size. Under each size, zipir even's own speed there.

**Figure 10. BGZF: bgzip+libdeflate 5 against zipir even as the input grows**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/scaling-bgzf-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/scaling-bgzf-light.png">
  <img src="figures/scaling-bgzf-light.png" alt="One panel per shape: bgzip+libdeflate 5's time over zipir even's at each input size, 1.29x to 2.17x over every shape and size." width="100%">
</picture>

bgzip+libdeflate 5 takes 1.29x to 2.17x zipir even's time over every shape and size; a flat line keeps its standing whatever the input's size. Under each size, zipir even's own speed there.

**Figure 11. zstd: libzstd 6 against zipir even as the input grows**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/scaling-zstd-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/scaling-zstd-light.png">
  <img src="figures/scaling-zstd-light.png" alt="One panel per shape: libzstd 6's time over zipir even's at each input size, 1.89x to 3.15x over every shape and size." width="100%">
</picture>

libzstd 6 takes 1.89x to 3.15x zipir even's time over every shape and size; a flat line keeps its standing whatever the input's size. Under each size, zipir even's own speed there.

## Small items

Each item is compressed or decompressed on its own, with a 4-byte length before it that no ratio counts; zipir initializes its compressor or decompressor again for every item, while the C adapters reset one context between items.

**Figure 12. small items against each codec's comparator**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="figures/items-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="figures/items-light.png">
  <img src="figures/items-light.png" alt="Dot rows per item set, compressing and decompressing, the comparator's time per item over zipir's; compressing it takes 1.27x to 2.37x zipir's time." width="100%">
</picture>

Each dot is the comparator's time per item over zipir's, the median over the set's item sizes and input levels, with the 10th to 90th percentile; right of the dashed 1x line zipir is faster, and a triangle marks zrip where it compresses faster than zipir.

| Codec | Set | Compress | p10 | p90 | Decompress | p10 | p90 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| zlib | `bam-pieces` | 1.44x | 1.36x | 1.92x | 1.19x | 1.05x | 1.30x |
| zlib | `canterbury` | 1.27x | 1.27x | 1.27x | 1.15x | 1.06x | 1.15x |
| zlib | `fastq-public-pieces` | 1.36x | 1.29x | 2.02x | 1.14x | 1.01x | 1.27x |
| zlib | `kernel-sources` | 1.38x | 1.38x | 1.38x | 1.10x | 1.02x | 1.11x |
| zlib | `text-english-pieces` | 1.50x | 1.33x | 1.76x | 1.14x | 1.00x | 1.22x |
| raw DEFLATE | `bam-pieces` | 1.46x | 1.34x | 1.96x | 1.18x | 1.01x | 1.29x |
| raw DEFLATE | `canterbury` | 1.35x | 1.35x | 1.35x | 1.12x | 1.05x | 1.14x |
| raw DEFLATE | `fastq-public-pieces` | 1.36x | 1.23x | 2.01x | 1.13x | 1.02x | 1.22x |
| raw DEFLATE | `kernel-sources` | 1.43x | 1.43x | 1.43x | 1.12x | 1.07x | 1.15x |
| raw DEFLATE | `text-english-pieces` | 1.71x | 1.39x | 1.78x | 1.12x | 0.95x | 1.23x |
| zstd | `bam-pieces` | 2.18x | 1.56x | 2.56x | 0.84x | 0.75x | 0.95x |
| zstd | `canterbury` | - | - | - | 0.97x | 0.97x | 0.97x |
| zstd | `fastq-public-pieces` | 2.09x | 1.55x | 2.39x | 0.78x | 0.73x | 0.86x |
| zstd | `kernel-sources` | 2.37x | 2.37x | 2.37x | 0.82x | 0.79x | 0.83x |
| zstd | `text-english-pieces` | 2.15x | 1.72x | 2.83x | 0.79x | 0.75x | 0.88x |

- A dash is a set whose pairs were all flagged: a row whose start-up is half its wall time or more, whose rounds spread by half their median or more, or whose net time is not positive is set against nothing.

## Incompressible input

`compressed` and `random` cannot be shrunk: an encoder can only store them, or encode them and write more than it read. They enter no median; here is each preset's comparator on them, its time and size over zipir's.

| Codec | Preset | Shape | Time | Size |
| --- | --- | --- | ---: | ---: |
| gzip | fast | `compressed` | 2.83x | 1.23x |
| gzip | fast | `random` | 3.07x | 1.23x |
| gzip | even | `compressed` | 7.38x | 1.00x |
| gzip | even | `random` | 10.44x | 1.00x |
| gzip | dense | `compressed` | 6.69x | 1.00x |
| gzip | dense | `random` | 9.76x | 1.00x |
| zlib | fast | `compressed` | 10.32x | 1.06x |
| zlib | fast | `random` | 12.04x | 1.05x |
| zlib | even | `compressed` | 7.06x | 1.00x |
| zlib | even | `random` | 10.32x | 1.00x |
| zlib | dense | `compressed` | 6.50x | 1.00x |
| zlib | dense | `random` | 9.73x | 1.00x |
| raw DEFLATE | fast | `compressed` | 9.77x | 1.06x |
| raw DEFLATE | fast | `random` | 11.69x | 1.05x |
| raw DEFLATE | even | `compressed` | 7.04x | 1.00x |
| raw DEFLATE | even | `random` | 10.57x | 1.00x |
| raw DEFLATE | dense | `compressed` | 6.66x | 1.00x |
| raw DEFLATE | dense | `random` | 9.82x | 1.00x |
| BGZF | fast | `compressed` | 4.21x | 1.00x |
| BGZF | fast | `random` | 4.69x | 1.00x |
| BGZF | even | `compressed` | 6.07x | 1.00x |
| BGZF | even | `random` | 6.54x | 1.00x |
| BGZF | dense | `compressed` | 10.97x | 1.00x |
| BGZF | dense | `random` | 12.55x | 1.00x |
| zstd | fast | `compressed` | 0.77x | 1.00x |
| zstd | fast | `random` | 0.78x | 1.00x |
| zstd | even | `compressed` | 1.70x | 1.00x |
| zstd | even | `random` | 1.35x | 1.00x |
| zstd | dense | `compressed` | 4.40x | 1.00x |
| zstd | dense | `random` | 3.62x | 1.00x |

## Method

- **Comparators.** Fixed per codec from this run: fast meets the streaming peer whose first timed level is fastest, even and dense the streaming peer whose sweet spot writes the least, at its middle and sweet-spot levels. A peer that holds the whole input (zflate) is shown but is never a comparator. Levels below a peer's first lane (zrip's negative levels, zlib-ng 0, which stores) are not timed.
- **Ratios.** Every time ratio is between two tools in the same batch, whose rounds interleave, so both share the load of that moment. Equal speed reads each comparator level against zipir in its own batch, carried to the preset through zipir's three presets timed together in the shape's curve batch.
- **Timing.** Every command is first run once and its output decoded by the format's reference decoder and compared with the input. Then every subject of a batch runs in interleaved rounds (3 to 10, scaled to about 3 s a batch), beside a start-up twin, the same command on an empty input, whose median is subtracted. 14% of the main rows had 3 rounds, and the widest gaps between batches are among them.
- **Peers.** The prime tier of [`tools/peers.tsv`](../../tools/peers.tsv), each engine once, at its three lanes and one level between each pair of lanes; every peer was built from the same commit and passed `tools/qualify.sh` at every level before it was timed.

## Limits

- One host and one core: other CPUs, and several threads, are not measured here.
- Other work ran beside the run. Ratios inside a batch hold; absolute speeds differ by 3.4% at the median between two batches of the same command and up to 38% at the 90th percentile, so no claim here rests on an absolute speed.
- Levels above each peer's sweet spot are not run, and zstd levels 12 and up are not compared.
- Small items are timed for zlib, raw DEFLATE, and zstd only; gzip and BGZF have no small-item mode.

How the numbers are made, and how to run it again: [`../README.md`](../README.md).
