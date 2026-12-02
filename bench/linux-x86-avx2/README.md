<!-- markdownlint-disable MD013 MD033 MD041 -->

# zipir on linux-x86-avx2
> <sub>zipir's five codecs against pinned peers on one core, every tool timed in the same run: each preset against one fixed comparator per codec, then decompression, memory, input size, and small items.</sub>

- `zipir`: *built with `zig build -Doptimize=ReleaseFast` from the `src/` and `build.zig` of the commit that publishes this report, and every peer from that commit's adapters in `tools/`*
- `machine`: *AMD Ryzen 9 3950X 16-Core Processor, Linux x86-64; one pinned core; other work ran beside it (load average 7.4 to 20.5 on 32 threads)*
- `runner`: *Zebrac 0.6.2; [`../lib/report_data.py`](../lib/report_data.py) in this commit writes `report.json` and `measurements.tsv` from the run, and [`../lib/report_readme.py`](../lib/report_readme.py) this page from `report.json`*
- `data`:
  - **Shapes**: *16 public inputs ([`../corpus/shapes.tsv`](../corpus/shapes.tsv)); 14 compressible ones carry every median, and `compressed` and `random`, which no encoder can shrink, are shown apart*
  - **Sizes**: *prefixes of three inputs from 1 MiB up, for scaling*
  - **Small items**: *five sets of independent items ([`../corpus/sets.tsv`](../corpus/sets.tsv))*
- `results`: *[`measurements.tsv`](measurements.tsv) holds every measured row; [`report.json`](report.json) what this page and its figures are drawn from*

## Findings

- In gzip, zlib and raw DEFLATE, even and dense write the same bytes as zlib-ng 5 and zlib-ng 7 (within 0.1%), and zipir takes 30% to 39% less time. At zipir's speed, zlib-ng would write 8.6% to 11.1% more at even and 1.5% to 1.8% more at dense, the dense margin inside the measurement's noise.
- In BGZF, bgzip+libdeflate 5 and bgzip -l 8 (libdeflate 10) write 0.9% and 3.5% less than even and dense at their own levels, but take 1.40x and 7.39x zipir's time. At zipir's speed the two are level: bgzip+libdeflate would write 2.5% more at even and 0.4% more at dense, inside the measurement's noise.
- In zstd, libzstd 6 and libzstd 11 write 5.0% and 3.7% less than even and dense at their own levels, but take 2.49x and 3.25x zipir's time. At zipir's speed the two are level: libzstd would write 0.9% more at even and 1.0% more at dense, inside the measurement's noise.
- Fast is ahead in zlib and raw DEFLATE, where zlib-ng 1 takes 1.41x and 1.39x zipir's time and writes 24.2% more. It is behind in gzip, BGZF and zstd: igzip 0 takes 0.78x zipir's time but writes 15.1% more; bgzip+zlib-ng 1 takes 0.81x zipir's time but writes 30.3% more; structured-zstd 1 takes 0.89x zipir's time but writes 0.8% more.
- zipir decodes faster than the fastest streaming peer in raw DEFLATE, zlib, gzip and BGZF, which takes 1.39x zipir's time in raw DEFLATE (zlib-ng), 1.39x in zlib (zlib-ng), 1.26x in gzip (igzip), 1.07x in BGZF (bgzip+libdeflate). It is level with it in zstd (libzstd 1.05x, inside the measurement's noise).
- In the DEFLATE formats zipir's whole process peaks at 0.61 to 0.77 MiB and the comparators' at 3.1x to 5.6x that, most of the difference being their program and libraries (1.63 to 2.69 MiB before any input, against zipir's 0.61 MiB, which is linked statically). zipir's workspace is 428,632 bytes compressing and about 175 KB decoding, allocated before any input as the peers allocate their own state; beyond that start-up the peers grow by 0.04 to 2.03 MiB with the input, and zipir by nothing. In zstd, zipir dense peaks at 4.83 MiB and libzstd 11 at 26.59 MiB, 24.76 MiB of it beyond start-up.
- Against the anchor timed beside it at every input size from 1 MiB up, zlib-ng 5 takes 1.41x to 1.65x zipir even's time in gzip; bgzip+libdeflate 5 takes 1.29x to 2.17x zipir even's time in BGZF; libzstd 6 takes 1.89x to 3.15x zipir even's time in zstd; the fast and dense rungs were timed without an anchor, so this page makes no claim about how they scale.
- Small items, one at a time, the median per set over its item sizes and input levels: in zlib, zlib-ng takes 1.27x to 1.50x zipir's time per item compressing at even, and zlib-ng 1.10x to 1.19x decompressing; in raw DEFLATE, zlib-ng takes 1.35x to 1.71x zipir's time per item compressing at even, and zlib-ng 1.12x to 1.18x decompressing; in zstd, libzstd takes 2.09x to 2.37x zipir's time per item compressing at even, and libzstd 0.78x to 0.97x decompressing, so zipir is slower at decoding small items in every set; zrip compresses them faster than zipir in some sets, at 0.66x to 0.85x.
- On incompressible input (`compressed` and `random`) zipir stores the data; some fast comparators encode it instead and write up to 23.2% more (igzip 0 on `compressed` in gzip), taking 0.77x to 12.04x zipir's time. These shapes enter no median; they have their own table.

Each figure is the median over the 14 compressible shapes of a ratio between two tools timed in the same batch, with the 10th to 90th percentile over shapes beside it in the tables. A position is level when its median is within its pair's within-batch noise of 1.

## At a glance

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/summary-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/summary-light.png">
    <img src="figures/summary-light.png" alt="For each codec and preset, the comparator's time and size as multiples of zipir's, median and 10th to 90th percentile over the compressible shapes" width="100%">
  </picture>
</p>
<p align="center"><sub><b>Figure 1.</b> The comparator's time and size as multiples of zipir's, the median shape's with the 10th to 90th percentile over shapes; right of 1x the comparator is behind.</sub></p>

| Codec | Preset | Comparator | Time | Time p10 | Time p90 | Size | Size at zipir's speed | Memory | Standing |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| gzip | fast | igzip 0 | 0.78x | 0.71x | 0.85x | 1.151 | - | 5.0x | behind |
| gzip | even | zlib-ng 5 | 1.45x | 1.32x | 1.76x | 1.000 | 1.111 | 3.4x | ahead |
| gzip | dense | zlib-ng 7 | 1.54x | 1.26x | 2.09x | 1.001 | 1.018 | 3.3x | level |
| zlib | fast | zlib-ng 1 | 1.41x | 1.10x | 2.05x | 1.242 | - | 3.1x | ahead |
| zlib | even | zlib-ng 5 | 1.43x | 1.34x | 1.75x | 1.000 | 1.087 | 3.1x | ahead |
| zlib | dense | zlib-ng 7 | 1.64x | 1.26x | 2.14x | 1.001 | 1.018 | 3.1x | level |
| raw DEFLATE | fast | zlib-ng 1 | 1.39x | 1.20x | 1.93x | 1.242 | - | 3.1x | ahead |
| raw DEFLATE | even | zlib-ng 5 | 1.42x | 1.31x | 1.74x | 1.000 | 1.086 | 3.1x | ahead |
| raw DEFLATE | dense | zlib-ng 7 | 1.62x | 1.24x | 2.08x | 1.001 | 1.015 | 3.1x | level |
| BGZF | fast | bgzip+zlib-ng 1 | 0.81x | 0.76x | 1.54x | 1.303 | - | 3.8x | behind |
| BGZF | even | bgzip+libdeflate 5 | 1.40x | 1.33x | 1.54x | 0.991 | 1.025 | 4.0x | level |
| BGZF | dense | bgzip -l 8 (libdeflate 10) | 7.39x | 2.93x | 10.17x | 0.965 | 1.004 | 5.6x | level |
| zstd | fast | structured-zstd 1 | 0.89x | 0.82x | 1.07x | 1.008 | - | 3.1x | behind |
| zstd | even | libzstd 6 | 2.49x | 2.12x | 3.02x | 0.950 | 1.009 | 2.0x | level |
| zstd | dense | libzstd 11 | 3.25x | 2.44x | 5.70x | 0.963 | 1.010 | 5.5x | level |

- Every column is a multiple of zipir's figure: time and memory above 1x and size above 1 put zipir ahead. Time and size are the median shape's; p10 and p90 bound the middle 80% of shapes.
- Size at zipir's speed is the comparator's output read from all its measured levels at zipir's speed, over the shapes where two of its levels bracket zipir's speed; where zipir is faster or slower than every level, the shape is named under the preset's figure instead. Memory is whole-process peak RSS, the program and its libraries included: about 0.6 MiB for statically linked zipir on an empty input, 1.6 to 2.7 MiB for the dynamically linked peers. zipir allocates its fixed workspace before it reads any input, so subtracting the empty-input run would remove its working memory and not the peers'; this page does not subtract it.
- Standing is fast's time and even's and dense's size at zipir's speed, each level when its median is within the pair's within-batch noise of 1x.

zipir's own speed and ratio, as context: absolute speeds move with the load beside the run. The same command timed in two batches of this run differs by 3.4% at the median, 38% at the 90th percentile, because other work slowed whole batches; the ratios above compare tools inside one batch, which share that load.

| Codec | Preset | zipir MB/s | p10 | p90 | zipir ratio |
| --- | --- | ---: | ---: | ---: | ---: |
| gzip | fast | 352 | 250 | 516 | 2.76 |
| gzip | even | 114 | 84 | 178 | 2.96 |
| gzip | dense | 72 | 49 | 101 | 2.99 |
| zlib | fast | 327 | 225 | 528 | 2.76 |
| zlib | even | 126 | 86 | 180 | 2.96 |
| zlib | dense | 76 | 50 | 98 | 2.99 |
| raw DEFLATE | fast | 379 | 252 | 534 | 2.76 |
| raw DEFLATE | even | 130 | 90 | 176 | 2.96 |
| raw DEFLATE | dense | 72 | 56 | 104 | 2.99 |
| BGZF | fast | 227 | 147 | 356 | 2.69 |
| BGZF | even | 120 | 91 | 178 | 2.80 |
| BGZF | dense | 83 | 62 | 106 | 2.85 |
| zstd | fast | 365 | 211 | 557 | 3.01 |
| zstd | even | 194 | 102 | 266 | 3.13 |
| zstd | dense | 66 | 44 | 112 | 3.25 |

## Presets against the comparators

- gzip, over the compressible shapes: fast against igzip 0: time from 0.70x (`pride-xml`) to 1.12x (`float32-mzml`); even against zlib-ng 5: time from 1.28x (`fastq-public`) to 1.98x (`float32-mzml`), size at zipir's speed from 2.4% more (`float64-pride`) to 21.4% more (`image-xray`); dense against zlib-ng 7: time from 1.23x (`bam`) to 2.34x (`float64-pride`), size at zipir's speed from 0.1% more (`bam`) to 17.3% more (`image-xray`).
- zlib, over the compressible shapes: fast against zlib-ng 1: time from 1.09x (`fastq-public`) to 4.13x (`float32-mzml`); even against zlib-ng 5: time from 1.32x (`xml`) to 2.05x (`float32-mzml`), size at zipir's speed from 1.8% more (`float64-pride`) to 20.9% more (`mzml`); dense against zlib-ng 7: time from 1.26x (`bam`) to 2.45x (`float64-pride`), size at zipir's speed from 0.1% more (`source-tree`) to 16.5% more (`image-xray`).
- raw DEFLATE, over the compressible shapes: fast against zlib-ng 1: time from 1.10x (`xml`) to 4.35x (`float32-mzml`); even against zlib-ng 5: time from 1.27x (`fastq-public`) to 1.98x (`float32-mzml`), size at zipir's speed from 2.2% more (`float64-pride`) to 21.1% more (`mzml`); dense against zlib-ng 7: time from 1.24x (`bam`) to 2.41x (`float64-pride`), size at zipir's speed from 0.1% more (`bam`) to 12.3% more (`image-xray`).
- BGZF, over the compressible shapes: fast against bgzip+zlib-ng 1: time from 0.66x (`fastq-synthetic`) to 2.78x (`float32-mzml`); even against bgzip+libdeflate 5: time from 1.33x (`database`) to 1.57x (`fastq-synthetic`), size at zipir's speed from 2.6% less (`image-xray`) to 7.9% more (`vcf`); dense against bgzip -l 8 (libdeflate 10): time from 2.75x (`float32-mzml`) to 12.27x (`xml`), size at zipir's speed from 4.0% less (`image-xray`) to 2.8% more (`mzml`).
- zstd, over the compressible shapes: fast against structured-zstd 1: time from 0.82x (`fastq-public`) to 1.14x (`fastq-synthetic`); even against libzstd 6: time from 2.10x (`mzml`) to 3.13x (`fastq-synthetic`), size at zipir's speed from 5.8% less (`image-xray`) to 4.0% more (`fastq-public`); dense against libzstd 11: time from 2.37x (`fastq-synthetic`) to 6.55x (`image-xray`), size at zipir's speed from 4.9% less (`image-xray`) to 4.4% more (`xml`).

Every tool's levels as speed relative to zipir's even preset against compression ratio, the median over the compressible shapes. A comparator level's speed is read against zipir in its own batch and carried to zipir even through zipir's presets timed together in the shape's curve batch.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/presets-gzip-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/presets-gzip-light.png">
    <img src="figures/presets-gzip-light.png" alt="gzip compression ratio against speed relative to zipir even, every tool and level" width="100%">
  </picture>
</p>
<p align="center"><sub><b>Figure 2.</b> gzip: at zipir's speed, zlib-ng would write 11.1% more at even (+4.1% to +21.1% over the shapes where its levels bracket zipir's speed) and 1.8% more at dense.</sub></p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/presets-zlib-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/presets-zlib-light.png">
    <img src="figures/presets-zlib-light.png" alt="zlib compression ratio against speed relative to zipir even, every tool and level" width="100%">
  </picture>
</p>
<p align="center"><sub><b>Figure 3.</b> zlib: at zipir's speed, zlib-ng would write 8.7% more at even (+4.0% to +20.9% over the shapes where its levels bracket zipir's speed) and 1.8% more at dense. On `float32-mzml`, zipir even is faster than every level of the comparator, so no size at equal speed exists there and those shapes enter no median; its fastest level takes 1.07x zipir's time and writes 12.9% more respectively. Read from its three lane levels alone, even gives +13.2%: a line between widely spaced levels cuts across a curve that bends, so the reading on every measured level is the one given.</sub></p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/presets-deflate-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/presets-deflate-light.png">
    <img src="figures/presets-deflate-light.png" alt="raw DEFLATE compression ratio against speed relative to zipir even, every tool and level" width="100%">
  </picture>
</p>
<p align="center"><sub><b>Figure 4.</b> raw DEFLATE: at zipir's speed, zlib-ng would write 8.6% more at even (+4.1% to +18.9% over the shapes where its levels bracket zipir's speed) and 1.5% more at dense. On `float32-mzml`, zipir even is faster than every level of the comparator, so no size at equal speed exists there and those shapes enter no median; its fastest level takes 1.13x zipir's time and writes 12.9% more respectively. On `float32-mzml`, zipir dense is faster than every level of the comparator, so no size at equal speed exists there and those shapes enter no median; its fastest level takes 1.02x zipir's time and writes 12.9% more respectively. Read from its three lane levels alone, even gives +13.2%: a line between widely spaced levels cuts across a curve that bends, so the reading on every measured level is the one given.</sub></p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/presets-bgzf-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/presets-bgzf-light.png">
    <img src="figures/presets-bgzf-light.png" alt="BGZF compression ratio against speed relative to zipir even, every tool and level" width="100%">
  </picture>
</p>
<p align="center"><sub><b>Figure 5.</b> BGZF: at zipir's speed, bgzip+libdeflate would write 2.5% more at even (-0.7% to +7.7% over the shapes where its levels bracket zipir's speed) and 0.4% more at dense.</sub></p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/presets-zstd-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/presets-zstd-light.png">
    <img src="figures/presets-zstd-light.png" alt="zstd compression ratio against speed relative to zipir even, every tool and level" width="100%">
  </picture>
</p>
<p align="center"><sub><b>Figure 6.</b> zstd: at zipir's speed, libzstd would write 0.9% more at even (-2.7% to +3.6% over the shapes where its levels bracket zipir's speed) and 1.0% more at dense.</sub></p>

## Incompressible input

`random` and `compressed` cannot be shrunk; an encoder can only store them, or encode them and write more than it read. The fast preset's ratio there is the comparator's time over zipir's in the same batch.

| Codec | Preset | Shape | Time | Size |
| --- | --- | --- | ---: | ---: |
| gzip | fast | `compressed` | 2.83x | 1.232 |
| gzip | fast | `random` | 3.07x | 1.229 |
| gzip | even | `compressed` | 7.38x | 1.000 |
| gzip | even | `random` | 10.44x | 1.000 |
| gzip | dense | `compressed` | 6.69x | 1.000 |
| gzip | dense | `random` | 9.76x | 1.000 |
| zlib | fast | `compressed` | 10.32x | 1.056 |
| zlib | fast | `random` | 12.04x | 1.054 |
| zlib | even | `compressed` | 7.06x | 1.000 |
| zlib | even | `random` | 10.32x | 1.000 |
| zlib | dense | `compressed` | 6.50x | 1.000 |
| zlib | dense | `random` | 9.73x | 1.000 |
| raw DEFLATE | fast | `compressed` | 9.77x | 1.056 |
| raw DEFLATE | fast | `random` | 11.69x | 1.054 |
| raw DEFLATE | even | `compressed` | 7.04x | 1.000 |
| raw DEFLATE | even | `random` | 10.57x | 1.000 |
| raw DEFLATE | dense | `compressed` | 6.66x | 1.000 |
| raw DEFLATE | dense | `random` | 9.82x | 1.000 |
| BGZF | fast | `compressed` | 4.21x | 1.000 |
| BGZF | fast | `random` | 4.69x | 1.000 |
| BGZF | even | `compressed` | 6.07x | 1.000 |
| BGZF | even | `random` | 6.54x | 1.000 |
| BGZF | dense | `compressed` | 10.97x | 1.000 |
| BGZF | dense | `random` | 12.55x | 1.000 |
| zstd | fast | `compressed` | 0.77x | 1.000 |
| zstd | fast | `random` | 0.78x | 1.000 |
| zstd | even | `compressed` | 1.70x | 1.000 |
| zstd | even | `random` | 1.35x | 1.000 |
| zstd | dense | `compressed` | 4.40x | 1.000 |
| zstd | dense | `random` | 3.62x | 1.000 |

## Decompression

- gzip: igzip takes from 1.08x zipir's time (`image-xray`, libdeflate-gzip 10) to 1.49x (`vcf`, zlib-ng 5).
- zlib: zlib-ng takes from 1.25x zipir's time (`xml`, zlib-ng-zlib 1) to 1.54x (`database`, zlib-ng-zlib 7).
- raw DEFLATE: zlib-ng takes from 1.13x zipir's time (`elf`, zlib-ng-deflate 1) to 1.56x (`database`, zlib-ng-deflate 7).
- BGZF: bgzip+libdeflate takes from 0.96x zipir's time (`xml`, bgzip-libdeflate 1) to 1.26x (`vcf`, bgzip-libdeflate 5).
- zstd: libzstd takes from 0.85x zipir's time (`image-xray`, zstd-cli 1) to 1.20x (`source-tree`, zstd-cli 6).

Every decoder reads the same compressed file in one batch; each peer's time is set against zipir's there, the median over the compressible shapes and every input file. A hollow bar is a peer that holds the whole input instead of streaming it.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/decode-gzip-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/decode-gzip-light.png">
    <img src="figures/decode-gzip-light.png" alt="gzip decompression time of every decoder against zipir's" width="100%">
  </picture>
</p>
<p align="center"><sub><b>Figure 7.</b> gzip: inputs written by igzip 1, libdeflate-gzip 10, zlib-ng 1, zlib-ng 5, zlib-ng 7. The fastest streaming peer, igzip, takes 1.26x zipir's time (1.17x to 1.37x over shapes and inputs).</sub></p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/decode-zlib-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/decode-zlib-light.png">
    <img src="figures/decode-zlib-light.png" alt="zlib decompression time of every decoder against zipir's" width="100%">
  </picture>
</p>
<p align="center"><sub><b>Figure 8.</b> zlib: inputs written by zlib-ng-zlib 1, zlib-ng-zlib 5, zlib-ng-zlib 7. The fastest streaming peer, zlib-ng, takes 1.39x zipir's time (1.28x to 1.50x over shapes and inputs).</sub></p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/decode-deflate-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/decode-deflate-light.png">
    <img src="figures/decode-deflate-light.png" alt="raw DEFLATE decompression time of every decoder against zipir's" width="100%">
  </picture>
</p>
<p align="center"><sub><b>Figure 9.</b> raw DEFLATE: inputs written by zlib-ng-deflate 1, zlib-ng-deflate 5, zlib-ng-deflate 7. The fastest streaming peer, zlib-ng, takes 1.39x zipir's time (1.29x to 1.52x over shapes and inputs).</sub></p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/decode-bgzf-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/decode-bgzf-light.png">
    <img src="figures/decode-bgzf-light.png" alt="BGZF decompression time of every decoder against zipir's" width="100%">
  </picture>
</p>
<p align="center"><sub><b>Figure 10.</b> BGZF: inputs written by bgzip-libdeflate 1, bgzip-libdeflate 5, bgzip-libdeflate 8. The fastest streaming peer, bgzip+libdeflate, takes 1.07x zipir's time (1.01x to 1.20x over shapes and inputs).</sub></p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/decode-zstd-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/decode-zstd-light.png">
    <img src="figures/decode-zstd-light.png" alt="zstd decompression time of every decoder against zipir's" width="100%">
  </picture>
</p>
<p align="center"><sub><b>Figure 11.</b> zstd: inputs written by zstd-cli 1, zstd-cli 11, zstd-cli 3, zstd-cli 6. The fastest streaming peer, libzstd, takes 1.05x zipir's time (0.95x to 1.10x over shapes and inputs).</sub></p>

## Peak memory

- gzip: zipir's workspace is 428,632 bytes compressing and 175,296 decoding; at dense its whole process peaks at 0.63 MiB, and zlib-ng 7's at 2.10 MiB, 0.25 MiB of it beyond start-up.
- zlib: zipir's workspace is 428,632 bytes compressing and 175,160 decoding; at dense its whole process peaks at 0.61 MiB, and zlib-ng 7's at 1.90 MiB, 0.09 MiB of it beyond start-up.
- raw DEFLATE: zipir's workspace is 428,632 bytes compressing and 175,152 decoding; at dense its whole process peaks at 0.61 MiB, and zlib-ng 7's at 1.90 MiB, 0.21 MiB of it beyond start-up.
- BGZF: zipir's workspace is 657,552 bytes compressing and 175,520 decoding; at dense its whole process peaks at 0.77 MiB, and bgzip -l 8 (libdeflate 10)'s at 4.33 MiB, 2.03 MiB of it beyond start-up.
- zstd: zipir's workspace is 5,013,952 bytes compressing and 8,808,832 decoding; at dense its whole process peaks at 4.83 MiB, and libzstd 11's at 26.59 MiB, 24.76 MiB of it beyond start-up.

Peak resident memory of the whole process, the median over the compressible shapes. It includes the program and its libraries, which are smaller for statically linked zipir; zipir's fixed workspace is allocated before any input is read, so an empty-input run already holds it and is not subtracted.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/memory-gzip-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/memory-gzip-light.png">
    <img src="figures/memory-gzip-light.png" alt="gzip peak memory of every tool, whole-process and net of start-up" width="100%">
  </picture>
</p>
<p align="center"><sub><b>Figure 12.</b> gzip: zipir fast 0.63 MiB against igzip 0's 3.15 MiB; even 0.63 MiB against zlib-ng 5's 2.11 MiB; dense 0.63 MiB against zlib-ng 7's 2.10 MiB.</sub></p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/memory-zlib-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/memory-zlib-light.png">
    <img src="figures/memory-zlib-light.png" alt="zlib peak memory of every tool, whole-process and net of start-up" width="100%">
  </picture>
</p>
<p align="center"><sub><b>Figure 13.</b> zlib: zipir fast 0.61 MiB against zlib-ng 1's 1.88 MiB; even 0.61 MiB against zlib-ng 5's 1.90 MiB; dense 0.61 MiB against zlib-ng 7's 1.90 MiB.</sub></p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/memory-deflate-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/memory-deflate-light.png">
    <img src="figures/memory-deflate-light.png" alt="raw DEFLATE peak memory of every tool, whole-process and net of start-up" width="100%">
  </picture>
</p>
<p align="center"><sub><b>Figure 14.</b> raw DEFLATE: zipir fast 0.61 MiB against zlib-ng 1's 1.89 MiB; even 0.61 MiB against zlib-ng 5's 1.89 MiB; dense 0.61 MiB against zlib-ng 7's 1.90 MiB.</sub></p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/memory-bgzf-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/memory-bgzf-light.png">
    <img src="figures/memory-bgzf-light.png" alt="BGZF peak memory of every tool, whole-process and net of start-up" width="100%">
  </picture>
</p>
<p align="center"><sub><b>Figure 15.</b> BGZF: zipir fast 0.77 MiB against bgzip+zlib-ng 1's 2.93 MiB; even 0.77 MiB against bgzip+libdeflate 5's 3.11 MiB; dense 0.77 MiB against bgzip -l 8 (libdeflate 10)'s 4.33 MiB.</sub></p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/memory-zstd-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/memory-zstd-light.png">
    <img src="figures/memory-zstd-light.png" alt="zstd peak memory of every tool, whole-process and net of start-up" width="100%">
  </picture>
</p>
<p align="center"><sub><b>Figure 16.</b> zstd: zipir fast 1.45 MiB against structured-zstd 1's 4.64 MiB; even 3.58 MiB against libzstd 6's 7.08 MiB; dense 4.83 MiB against libzstd 11's 26.59 MiB.</sub></p>

## Scaling with input size

- gzip on `bam`: zlib-ng 5 takes 1.50x zipir even's time at 1 MiB and 1.43x at 64 MiB.
- gzip on `fastq-synthetic`: zlib-ng 5 takes 1.47x zipir even's time at 1 MiB and 1.47x at 256 MiB.
- gzip on `mzml`: zlib-ng 5 takes 1.65x zipir even's time at 1 MiB and 1.55x at 256 MiB.
- gzip on `source-tree`: zlib-ng 5 takes 1.43x zipir even's time at 1 MiB and 1.47x at 256 MiB.
- BGZF on `bam`: bgzip+libdeflate 5 takes 1.52x zipir even's time at 1 MiB and 1.45x at 64 MiB.
- BGZF on `fastq-synthetic`: bgzip+libdeflate 5 takes 1.57x zipir even's time at 1 MiB and 1.57x at 256 MiB.
- BGZF on `mzml`: bgzip+libdeflate 5 takes 1.31x zipir even's time at 1 MiB and 1.31x at 256 MiB.
- BGZF on `source-tree`: bgzip+libdeflate 5 takes 1.48x zipir even's time at 1 MiB and 1.46x at 256 MiB.
- zstd on `bam`: libzstd 6 takes 2.65x zipir even's time at 1 MiB and 2.97x at 64 MiB.
- zstd on `fastq-synthetic`: libzstd 6 takes 2.79x zipir even's time at 1 MiB and 3.01x at 256 MiB.
- zstd on `mzml`: libzstd 6 takes 2.26x zipir even's time at 1 MiB and 1.89x at 256 MiB.
- zstd on `source-tree`: libzstd 6 takes 2.44x zipir even's time at 1 MiB and 2.43x at 256 MiB.

Prefixes of three inputs from 1 MiB up. Each rung is one batch holding zipir and, at the middle lane, the codec's anchor, so the comparison the run supports is the anchor's time over zipir's at each rung; zipir's own MB/s is drawn faintly as context. The fast and dense rungs timed zipir alone.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/scaling-gzip-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/scaling-gzip-light.png">
    <img src="figures/scaling-gzip-light.png" alt="gzip time of the anchor over zipir's at each input size, and zipir's speed as context" width="100%">
  </picture>
</p>
<p align="center"><sub><b>Figure 17.</b> gzip: on `bam`, zlib-ng 5 takes 1.50x zipir even's time at 1 MiB and 1.43x at 64 MiB; on `fastq-synthetic`, zlib-ng 5 takes 1.47x zipir even's time at 1 MiB and 1.47x at 256 MiB; on `mzml`, zlib-ng 5 takes 1.65x zipir even's time at 1 MiB and 1.55x at 256 MiB; on `source-tree`, zlib-ng 5 takes 1.43x zipir even's time at 1 MiB and 1.47x at 256 MiB.</sub></p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/scaling-bgzf-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/scaling-bgzf-light.png">
    <img src="figures/scaling-bgzf-light.png" alt="BGZF time of the anchor over zipir's at each input size, and zipir's speed as context" width="100%">
  </picture>
</p>
<p align="center"><sub><b>Figure 18.</b> BGZF: on `bam`, bgzip+libdeflate 5 takes 1.52x zipir even's time at 1 MiB and 1.45x at 64 MiB; on `fastq-synthetic`, bgzip+libdeflate 5 takes 1.57x zipir even's time at 1 MiB and 1.57x at 256 MiB; on `mzml`, bgzip+libdeflate 5 takes 1.31x zipir even's time at 1 MiB and 1.31x at 256 MiB; on `source-tree`, bgzip+libdeflate 5 takes 1.48x zipir even's time at 1 MiB and 1.46x at 256 MiB.</sub></p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/scaling-zstd-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/scaling-zstd-light.png">
    <img src="figures/scaling-zstd-light.png" alt="zstd time of the anchor over zipir's at each input size, and zipir's speed as context" width="100%">
  </picture>
</p>
<p align="center"><sub><b>Figure 19.</b> zstd: on `bam`, libzstd 6 takes 2.65x zipir even's time at 1 MiB and 2.97x at 64 MiB; on `fastq-synthetic`, libzstd 6 takes 2.79x zipir even's time at 1 MiB and 3.01x at 256 MiB; on `mzml`, libzstd 6 takes 2.26x zipir even's time at 1 MiB and 1.89x at 256 MiB; on `source-tree`, libzstd 6 takes 2.44x zipir even's time at 1 MiB and 2.43x at 256 MiB.</sub></p>

## Small items

The comparator's time per item over zipir's, per set: compressing at even, the codec's even comparator (zlib-ng 5 in zlib and raw DEFLATE, libzstd 6 in zstd); decompressing, the fastest streaming decoder; the median over the set's item sizes and input levels, with p10 and p90. A dash is a set whose pairs were all flagged.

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

Each item is compressed or decompressed on its own, with a 4-byte length before it that no ratio counts. zipir initializes its compressor or decompressor again for every item; the C adapters reset one context between items. A row whose start-up is half its wall time or more, whose rounds spread by half their median or more, or whose net time is not positive, is flagged in `report.json` and set against nothing. Ranges run over every set, item size and input level.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/items-zlib-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/items-zlib-light.png">
    <img src="figures/items-zlib-light.png" alt="zlib time per item of every tool as a multiple of zipir's, over item sizes" width="100%">
  </picture>
</p>
<p align="center"><sub><b>Figure 20.</b> zlib: compressing at even, the peers take 1.27x (zlib-ng) to 2.02x (zlib-ng) zipir's time per item; decompressing, 0.93x (zlib-ng) to 3.66x (Zig std).</sub></p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/items-deflate-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/items-deflate-light.png">
    <img src="figures/items-deflate-light.png" alt="raw DEFLATE time per item of every tool as a multiple of zipir's, over item sizes" width="100%">
  </picture>
</p>
<p align="center"><sub><b>Figure 21.</b> raw DEFLATE: compressing at even, the peers take 1.23x (zlib-ng) to 2.01x (zlib-ng) zipir's time per item; decompressing, 0.86x (zlib-ng) to 1.29x (zlib-ng).</sub></p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/items-zstd-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/items-zstd-light.png">
    <img src="figures/items-zstd-light.png" alt="zstd time per item of every tool as a multiple of zipir's, over item sizes" width="100%">
  </picture>
</p>
<p align="center"><sub><b>Figure 22.</b> zstd: compressing at even, the peers take 0.58x (zrip) to 2.83x (libzstd) zipir's time per item; decompressing, 0.67x (libzstd) to 24.58x (Zig std).</sub></p>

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
