# zipir benchmark: linux-x86-avx2

zipir `d04ecd8d7828` (clean tree), measured on 2026-11-29. One host: AMD Ryzen 9 3950X, Linux 7.3.6-200.fc44.x86_64 x86_64.

This report shows where zipir stands against the fastest single-threaded tools on the same machine, on every format zipir writes and reads. Compression is a trade-off between speed and output size, so compression results always show both; decompression output is identical across tools, so speed and memory are the whole story there.

## Summary

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/summary-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="figures/summary-light.svg">
    <img src="figures/summary-light.svg" alt="zipir against the fastest peer on every path" width="100%">
  </picture>
</p>

Each row compares zipir with every peer on the same path and names the fastest one; its marker sits left of 1.0 when the peer is faster. For compression, the fastest peer is often fast because it writes larger output, so a hollow marker shows the fastest peer whose output is no larger than zipir's (within 1%). "Level 1" compares each tool's fast level, "5" balanced, and "9" dense, on each tool's own scale ([Levels](#levels)).

| Path | Level | Fastest peer | Peer time / zipir (range) | Its output | Fastest peer no larger than zipir | zipir MB/s |
| --- | ---: | --- | ---: | ---: | --- | ---: |
| gzip decompress |  | ISA-L igzip | 1.26 (1.15 to 1.69) |  |  | 760 to 1419 |
| zlib decompress |  | zlib-ng | 1.40 (1.35 to 1.44) |  |  | 639 to 1318 |
| raw DEFLATE decompress |  | zlib-ng | 1.37 (1.17 to 1.45) |  |  | 265 to 1357 |
| BGZF decompress |  | bgzip + libdeflate | 1.17 (1.08 to 1.37) |  |  | 334 to 1282 |
| gzip compress | 1 | ISA-L igzip 0 | 0.83 (0.72 to 1.02) | +20% size | none | 260 to 470 |
| gzip compress | 5 | ISA-L igzip 1 | 0.35 (0.27 to 0.53) | +15% size | none | 83 to 185 |
| gzip compress | 9 | ISA-L igzip 2 | 0.21 (0.14 to 0.43) | +15% size | none | 41 to 126 |
| zlib compress | 1 | zlib-ng 1 | 1.39 (1.23 to 1.51) | +32% size | none | 261 to 466 |
| zlib compress | 5 | zlib-ng 5 | 1.44 (1.31 to 1.59) | +1.1% size | none | 83 to 183 |
| zlib compress | 9 | zlib-ng 9 | 3.24 (1.76 to 7.00) | +2% size | none | 40 to 120 |
| raw DEFLATE compress | 1 | zlib-ng 1 | 1.34 (1.20 to 1.49) | +32% size | none | 132 to 461 |
| raw DEFLATE compress | 5 | zlib-ng 5 | 1.43 (1.29 to 1.61) | +1.1% size | none | 64 to 188 |
| raw DEFLATE compress | 9 | zlib-ng 9 | 3.21 (1.76 to 6.94) | +2% size | none | 39 to 110 |
| BGZF compress | 1 | bgzip + zlib-ng 1 | 0.86 (0.76 to 1.02) | +40% size | bgzip + libdeflate 1: 1.03 | 93 to 272 |
| BGZF compress | 5 | bgzip + zlib-ng 5 | 1.33 (1.26 to 1.51) | +2% size | bgzip + libdeflate 5: 1.43 | 56 to 160 |
| BGZF compress | 9 | bgzip + zlib-ng 9 | 2.57 (1.67 to 5.88) | +3% size | bgzip + libdeflate 9: 24.79 | 36 to 122 |

### Reading the summary

- Decompression: zipir is the fastest tool on gzip, zlib, raw DEFLATE and BGZF.
- Compression level 1 (fast): no peer reaches zipir's output size on gzip, zlib and raw DEFLATE; no peer with output no larger than zipir's is faster on BGZF; the fastest peer at any size is ISA-L igzip 0, 1.2x faster with 20% larger output.
- Compression level 5 (balanced): no peer reaches zipir's output size on gzip, zlib and raw DEFLATE; no peer with output no larger than zipir's is faster on BGZF; the fastest peer at any size is ISA-L igzip 1, 2.9x faster with 15% larger output.
- Compression level 9 (dense): no peer reaches zipir's output size on gzip, zlib and raw DEFLATE; no peer with output no larger than zipir's is faster on BGZF; the fastest peer at any size is ISA-L igzip 2, 4.7x faster with 15% larger output.
- Memory: zipir peaks at 0.54 to 0.76 MiB on every path; the C tools peak at 1.6 to 5.1 MiB; zflate, which holds the whole input, peaks at 2.4 to 89.1 MiB (whole process, see [Memory](#memory)).

## Compression: speed against ratio

A single level says little about a compressor: a faster tool can simply be writing more bytes. These figures place every tool's fast, balanced, and dense levels on speed and compression ratio together. zlib and raw DEFLATE use the same engine as gzip in every tool here, so their curves follow gzip's; their figures and tables are in the folded sections below. zlib and raw DEFLATE have no ISA-L or Zig std compressor in this run.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/tradeoff-gzip-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="figures/tradeoff-gzip-light.svg">
    <img src="figures/tradeoff-gzip-light.svg" alt="gzip compression speed against compression ratio" width="100%">
  </picture>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/tradeoff-bgzf-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="figures/tradeoff-bgzf-light.svg">
    <img src="figures/tradeoff-bgzf-light.svg" alt="BGZF compression speed against compression ratio" width="100%">
  </picture>
</p>

Each cell: MB/s, compression ratio. Peer cells add their time relative to zipir at the same level (below 1x is faster) and their output size relative to zipir's (+ is larger).

### gzip compression

| Tool | Level | FASTQ, 57.2 MB | FASTQ, 20.2 MB | PRIDE XML, 48.0 MB | mzIdentML, 1.2 MB | Silesia tar, 211.9 MB | Canterbury tar, 2.8 MB |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **zipir** | 1 | 260.0 MB/s, 2.346 | 449.6 MB/s, 4.684 | 469.8 MB/s, 4.119 | 337.9 MB/s, 4.307 | 330.8 MB/s, 2.734 | 321.0 MB/s, 3.336 |
| **zipir** | 5 | 83.0 MB/s, 2.574 | 184.5 MB/s, 6.084 | 182.6 MB/s, 4.483 | 168.4 MB/s, 4.859 | 127.8 MB/s, 3.030 | 116.6 MB/s, 3.853 |
| **zipir** | 9 | 40.9 MB/s, 2.623 | 88.5 MB/s, 6.360 | 112.0 MB/s, 4.565 | 125.9 MB/s, 4.978 | 78.2 MB/s, 3.071 | 72.5 MB/s, 3.885 |
| zlib-ng | 1 | 194.1 MB/s, 1.677, 1.34x, +40% | 365.4 MB/s, 3.648, 1.23x, +28% | 322.9 MB/s, 3.332, 1.46x, +24% | 225.7 MB/s, 3.008, 1.50x, +43% | 219.6 MB/s, 2.252, 1.51x, +21% | 244.4 MB/s, 2.449, 1.31x, +36% |
| zlib-ng | 5 | 52.9 MB/s, 2.589, 1.57x, -0.6% | 130.1 MB/s, 5.999, 1.42x, +1.4% | 141.3 MB/s, 4.482, 1.29x, ±0% | 112.6 MB/s, 4.662, 1.50x, +4% | 82.6 MB/s, 3.061, 1.55x, -1.0% | 90.3 MB/s, 3.759, 1.29x, +2% |
| zlib-ng | 9 | 6.3 MB/s, 2.648, 6.53x, -0.9% | 44.2 MB/s, 6.256, 2.00x, +2% | 63.4 MB/s, 4.511, 1.77x, +1.2% | 49.0 MB/s, 4.521, 2.57x, +10% | 27.5 MB/s, 3.136, 2.85x, -2% | 10.3 MB/s, 3.847, 7.03x, +1.0% |
| ISA-L igzip | 0 | 330.5 MB/s, 2.095, 0.79x, +12% | 573.1 MB/s, 4.106, 0.78x, +14% | 651.2 MB/s, 3.231, 0.72x, +27% | 329.7 MB/s, 2.965, 1.02x, +45% | 424.8 MB/s, 2.421, 0.78x, +13% | 351.4 MB/s, 2.957, 0.91x, +13% |
| ISA-L igzip | 1 | 304.2 MB/s, 2.371, 0.27x, +9% | 536.8 MB/s, 4.877, 0.34x, +25% | 596.7 MB/s, 4.054, 0.31x, +11% | 314.9 MB/s, 4.293, 0.53x, +13% | 391.4 MB/s, 2.714, 0.33x, +12% | 319.1 MB/s, 3.225, 0.37x, +19% |
| ISA-L igzip | 2 | 289.4 MB/s, 2.399, 0.14x, +9% | 516.9 MB/s, 4.917, 0.17x, +29% | 576.4 MB/s, 4.184, 0.19x, +9% | 295.7 MB/s, 4.362, 0.43x, +14% | 373.5 MB/s, 2.768, 0.21x, +11% | 312.9 MB/s, 3.282, 0.23x, +18% |
| Zig std | 1 | 60.6 MB/s, 2.367, 4.29x, -0.9% | 90.8 MB/s, 4.486, 4.95x, +4% | 83.9 MB/s, 3.922, 5.60x, +5% | 82.8 MB/s, 3.970, 4.08x, +8% | 71.1 MB/s, 2.768, 4.65x, -1.2% | 77.2 MB/s, 3.302, 4.16x, +1.0% |
| Zig std | 5 | 26.1 MB/s, 2.516, 3.19x, +2% | 64.2 MB/s, 5.540, 2.88x, +10% | 70.1 MB/s, 4.366, 2.61x, +3% | 47.4 MB/s, 4.296, 3.55x, +13% | 43.0 MB/s, 3.041, 2.97x, ±0% | 42.2 MB/s, 3.688, 2.76x, +4% |
| Zig std | 9 | 4.3 MB/s, 2.648, 9.57x, -0.9% | 18.9 MB/s, 6.213, 4.70x, +2% | 16.1 MB/s, 4.499, 6.96x, +1.5% | 37.1 MB/s, 4.477, 3.39x, +11% | 12.3 MB/s, 3.120, 6.35x, -2% | 6.8 MB/s, 3.802, 10.73x, +2% |

<details><summary><b>zlib compression</b> (same engines as gzip)</summary>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/tradeoff-zlib-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="figures/tradeoff-zlib-light.svg">
    <img src="figures/tradeoff-zlib-light.svg" alt="zlib compression speed against compression ratio" width="100%">
  </picture>
</p>

| Tool | Level | FASTQ, 57.2 MB | FASTQ, 20.2 MB | PRIDE XML, 48.0 MB | mzIdentML, 1.2 MB | Silesia tar, 211.9 MB | Canterbury tar, 2.8 MB |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **zipir** | 1 | 260.7 MB/s, 2.346 | 455.5 MB/s, 4.684 | 465.9 MB/s, 4.119 | 334.2 MB/s, 4.307 | 336.3 MB/s, 2.734 | 324.0 MB/s, 3.336 |
| **zipir** | 5 | 83.1 MB/s, 2.574 | 183.4 MB/s, 6.084 | 181.5 MB/s, 4.483 | 166.5 MB/s, 4.859 | 129.8 MB/s, 3.030 | 117.9 MB/s, 3.853 |
| **zipir** | 9 | 40.0 MB/s, 2.623 | 88.2 MB/s, 6.360 | 109.1 MB/s, 4.565 | 119.7 MB/s, 4.978 | 79.1 MB/s, 3.071 | 71.4 MB/s, 3.885 |
| zlib-ng | 1 | 191.6 MB/s, 1.677, 1.36x, +40% | 370.0 MB/s, 3.648, 1.23x, +28% | 317.7 MB/s, 3.332, 1.47x, +24% | 220.8 MB/s, 3.008, 1.51x, +43% | 227.6 MB/s, 2.252, 1.48x, +21% | 246.8 MB/s, 2.449, 1.31x, +36% |
| zlib-ng | 5 | 52.3 MB/s, 2.589, 1.59x, -0.6% | 130.1 MB/s, 5.999, 1.41x, +1.4% | 138.5 MB/s, 4.482, 1.31x, ±0% | 112.7 MB/s, 4.662, 1.48x, +4% | 84.0 MB/s, 3.061, 1.55x, -1.0% | 89.5 MB/s, 3.760, 1.32x, +2% |
| zlib-ng | 9 | 6.2 MB/s, 2.648, 6.42x, -0.9% | 43.8 MB/s, 6.256, 2.01x, +2% | 62.0 MB/s, 4.511, 1.76x, +1.2% | 47.8 MB/s, 4.521, 2.50x, +10% | 27.5 MB/s, 3.136, 2.88x, -2% | 10.2 MB/s, 3.847, 7.00x, +1.0% |

</details>

<details><summary><b>raw DEFLATE compression</b> (same engines as gzip)</summary>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/tradeoff-deflate-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="figures/tradeoff-deflate-light.svg">
    <img src="figures/tradeoff-deflate-light.svg" alt="raw DEFLATE compression speed against compression ratio" width="100%">
  </picture>
</p>

| Tool | Level | FASTQ, 57.2 MB | FASTQ, 20.2 MB | PRIDE XML, 48.0 MB | mzIdentML, 1.2 MB | Silesia tar, 211.9 MB | Canterbury tar, 2.8 MB |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **zipir** | 1 | 262.4 MB/s, 2.346 | 460.6 MB/s, 4.684 | 460.6 MB/s, 4.119 | 132.3 MB/s, 4.307 | 167.0 MB/s, 2.734 | 325.7 MB/s, 3.336 |
| **zipir** | 5 | 83.9 MB/s, 2.574 | 187.6 MB/s, 6.084 | 179.5 MB/s, 4.483 | 78.0 MB/s, 4.859 | 64.1 MB/s, 3.030 | 116.6 MB/s, 3.853 |
| **zipir** | 9 | 40.5 MB/s, 2.623 | 88.7 MB/s, 6.360 | 109.5 MB/s, 4.565 | 58.2 MB/s, 4.979 | 38.7 MB/s, 3.071 | 71.2 MB/s, 3.885 |
| zlib-ng | 1 | 194.3 MB/s, 1.677, 1.35x, +40% | 373.6 MB/s, 3.648, 1.23x, +28% | 318.3 MB/s, 3.332, 1.45x, +24% | 109.9 MB/s, 3.008, 1.20x, +43% | 112.1 MB/s, 2.252, 1.49x, +21% | 244.8 MB/s, 2.449, 1.33x, +36% |
| zlib-ng | 5 | 52.0 MB/s, 2.589, 1.61x, -0.6% | 131.3 MB/s, 5.999, 1.43x, +1.4% | 139.0 MB/s, 4.482, 1.29x, ±0% | 55.3 MB/s, 4.662, 1.41x, +4% | 41.3 MB/s, 3.061, 1.55x, -1.0% | 89.8 MB/s, 3.760, 1.30x, +2% |
| zlib-ng | 9 | 6.2 MB/s, 2.648, 6.49x, -0.9% | 44.3 MB/s, 6.256, 2.00x, +2% | 62.1 MB/s, 4.511, 1.76x, +1.2% | 24.3 MB/s, 4.521, 2.40x, +10% | 13.5 MB/s, 3.136, 2.86x, -2% | 10.3 MB/s, 3.847, 6.94x, +1.0% |

</details>

### BGZF compression

| Tool | Level | BAM, 76.2 MB | VCF, 11.5 MB | PRIDE XML, 48.0 MB | mzIdentML, 1.2 MB | Canterbury tar, 2.8 MB |
| --- | --- | --- | --- | --- | --- | --- |
| **zipir** | 1 | 271.8 MB/s, 5.179 | 219.9 MB/s, 3.966 | 144.1 MB/s, 3.950 | 218.8 MB/s, 4.309 | 92.7 MB/s, 3.498 |
| **zipir** | 5 | 144.9 MB/s, 5.781 | 126.7 MB/s, 4.794 | 89.0 MB/s, 4.213 | 159.7 MB/s, 4.699 | 56.2 MB/s, 3.737 |
| **zipir** | 9 | 80.3 MB/s, 5.907 | 68.3 MB/s, 5.025 | 56.0 MB/s, 4.263 | 122.0 MB/s, 4.762 | 35.8 MB/s, 3.757 |
| bgzip + libdeflate | 1 | 280.5 MB/s, 5.283, 0.97x, -2% | 238.6 MB/s, 3.986, 0.92x, -0.5% | 127.5 MB/s, 4.020, 1.13x, -2% | 175.0 MB/s, 4.254, 1.25x, +1.3% | 101.4 MB/s, 3.472, 0.91x, +0.8% |
| bgzip + libdeflate | 5 | 98.5 MB/s, 5.850, 1.47x, -1.2% | 87.8 MB/s, 4.849, 1.44x, -1.1% | 68.0 MB/s, 4.238, 1.31x, -0.6% | 108.2 MB/s, 4.666, 1.48x, +0.7% | 38.8 MB/s, 3.786, 1.45x, -1.3% |
| bgzip + libdeflate | 9 | 2.9 MB/s, 6.296, 27.58x, -6% | 2.9 MB/s, 5.390, 23.47x, -7% | 2.4 MB/s, 4.359, 23.53x, -2% | 2.7 MB/s, 4.928, 44.94x, -3% | 2.6 MB/s, 4.032, 13.69x, -7% |
| bgzip + zlib-ng | 1 | 358.8 MB/s, 3.712, 0.76x, +40% | 263.2 MB/s, 2.688, 0.84x, +48% | 170.8 MB/s, 3.191, 0.84x, +24% | 214.0 MB/s, 2.921, 1.02x, +48% | 110.5 MB/s, 2.415, 0.84x, +45% |
| bgzip + zlib-ng | 5 | 109.8 MB/s, 5.758, 1.32x, ±0% | 98.7 MB/s, 4.667, 1.28x, +3% | 70.4 MB/s, 4.197, 1.26x, ±0% | 106.1 MB/s, 4.501, 1.51x, +4% | 42.9 MB/s, 3.660, 1.31x, +2% |
| bgzip + zlib-ng | 9 | 31.5 MB/s, 5.944, 2.55x, -0.6% | 36.9 MB/s, 4.777, 1.85x, +5% | 33.5 MB/s, 4.202, 1.67x, +1.5% | 50.1 MB/s, 4.300, 2.44x, +11% | 6.1 MB/s, 3.745, 5.88x, ±0% |
| zflate (full buffer) | 1 | 221.0 MB/s, 5.287, 1.23x, -2% | 184.3 MB/s, 3.988, 1.19x, -0.6% | 117.2 MB/s, 4.032, 1.23x, -2% | 158.5 MB/s, 4.264, 1.38x, +1.1% | 83.7 MB/s, 3.477, 1.11x, +0.6% |
| zflate (full buffer) | 6 | 93.9 MB/s, 5.850, 1.54x, -1.2% | 85.0 MB/s, 4.846, 1.49x, -1.1% | 64.2 MB/s, 4.240, 1.39x, -0.6% | 105.1 MB/s, 4.673, 1.52x, +0.6% | 36.7 MB/s, 3.786, 1.53x, -1.3% |
| zflate (full buffer) | 12 | 2.9 MB/s, 6.297, 27.36x, -6% | 3.1 MB/s, 5.385, 22.22x, -7% | 2.1 MB/s, 4.363, 26.93x, -2% | 2.6 MB/s, 4.939, 47.05x, -4% | 2.5 MB/s, 4.033, 14.10x, -7% |

## Decompression

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/decode-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="figures/decode-light.svg">
    <img src="figures/decode-light.svg" alt="Decompression throughput on the medium files" width="100%">
  </picture>
</p>

Each cell: MB/s of decoded output; peer cells add their time relative to zipir (below 1x is faster).

### gzip decompression

| Tool | FASTQ, 57.2 MB | FASTQ, 20.2 MB | PRIDE XML, 48.0 MB | mzIdentML, 1.2 MB | Silesia tar, 211.9 MB | Canterbury tar, 2.8 MB |
| --- | --- | --- | --- | --- | --- | --- |
| **zipir** | 774 MB/s | 1419 MB/s | 1087 MB/s | 760 MB/s | 842 MB/s | 760 MB/s |
| zlib-ng | 476 MB/s, 1.63x | 920 MB/s, 1.54x | 828 MB/s, 1.31x | 444 MB/s, 1.71x | 630 MB/s, 1.34x | 601 MB/s, 1.27x |
| ISA-L igzip | 670 MB/s, 1.16x | 1128 MB/s, 1.26x | 946 MB/s, 1.15x | 450 MB/s, 1.69x | 731 MB/s, 1.15x | 604 MB/s, 1.26x |
| Zig std | 212 MB/s, 3.64x | 463 MB/s, 3.07x | 381 MB/s, 2.85x | 272 MB/s, 2.79x | 265 MB/s, 3.18x | 292 MB/s, 2.61x |

### zlib decompression

| Tool | FASTQ, 57.2 MB | FASTQ, 20.2 MB | PRIDE XML, 48.0 MB | mzIdentML, 1.2 MB | Silesia tar, 211.9 MB | Canterbury tar, 2.8 MB |
| --- | --- | --- | --- | --- | --- | --- |
| **zipir** | 639 MB/s | 1318 MB/s | 1157 MB/s | 667 MB/s | 876 MB/s | 779 MB/s |
| zlib-ng | 443 MB/s, 1.44x | 926 MB/s, 1.42x | 825 MB/s, 1.40x | 476 MB/s, 1.40x | 621 MB/s, 1.41x | 578 MB/s, 1.35x |
| Zig std | 199 MB/s, 3.21x | 417 MB/s, 3.16x | 343 MB/s, 3.38x | 266 MB/s, 2.51x | 250 MB/s, 3.51x | 260 MB/s, 3.00x |

### raw DEFLATE decompression

| Tool | FASTQ, 57.2 MB | FASTQ, 20.2 MB | PRIDE XML, 48.0 MB | mzIdentML, 1.2 MB | Silesia tar, 211.9 MB | Canterbury tar, 2.8 MB |
| --- | --- | --- | --- | --- | --- | --- |
| **zipir** | 326 MB/s | 1357 MB/s | 1176 MB/s | 265 MB/s | 891 MB/s | 747 MB/s |
| zlib-ng | 225 MB/s, 1.45x | 951 MB/s, 1.43x | 846 MB/s, 1.39x | 226 MB/s, 1.17x | 628 MB/s, 1.42x | 540 MB/s, 1.38x |

### BGZF decompression

| Tool | BAM, 76.2 MB | VCF, 11.5 MB | PRIDE XML, 48.0 MB | mzIdentML, 1.2 MB | Canterbury tar, 2.8 MB |
| --- | --- | --- | --- | --- | --- |
| **zipir** | 1282 MB/s | 1106 MB/s | 531 MB/s | 661 MB/s | 334 MB/s |
| bgzip + libdeflate | 1184 MB/s, 1.08x | 934 MB/s, 1.18x | 481 MB/s, 1.10x | 482 MB/s, 1.37x | 298 MB/s, 1.12x |
| bgzip + zlib-ng | 931 MB/s, 1.38x | 765 MB/s, 1.45x | 405 MB/s, 1.31x | 445 MB/s, 1.48x | 261 MB/s, 1.28x |
| zflate (full buffer) | 1134 MB/s, 1.13x | 889 MB/s, 1.24x | 476 MB/s, 1.12x | 480 MB/s, 1.38x | 270 MB/s, 1.24x |

## Memory

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/memory-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="figures/memory-light.svg">
    <img src="figures/memory-light.svg" alt="Peak memory of the whole process by tool" width="100%">
  </picture>
</p>

| Tool | Decompression peak RSS (MiB) | Compression peak RSS (MiB) |
| --- | ---: | ---: |
| **zipir** | 0.61 to 0.61 | 0.54 to 0.76 |
| zlib-ng | 1.6 to 2.1 | 1.7 to 2.1 |
| ISA-L igzip | 2.9 to 3.7 | 2.9 to 3.9 |
| Zig std | 0.61 to 0.61 | 0.58 to 0.64 |
| bgzip + libdeflate | 2.4 to 2.7 | 2.7 to 5.1 |
| bgzip + zlib-ng | 2.4 to 2.5 | 2.9 to 3.0 |
| zflate (full buffer) | 2.4 to 14.6 | 3.9 to 89.1 |

## zipir efficiency

CPU cycles and instructions per plaintext byte for zipir on the medium files, from the same runs (user-space counters, median of 25 rounds). IPC is instructions per cycle.

| Path | Input | Cycles / byte | Instructions / byte | IPC | MB/s |
| --- | --- | ---: | ---: | ---: | ---: |
| gzip compress 1 | Silesia tar, 211.9 MB | 10.55 | 23.02 | 2.18 | 330.8 |
| gzip compress 5 | Silesia tar, 211.9 MB | 28.17 | 56.92 | 2.02 | 127.8 |
| gzip compress 9 | Silesia tar, 211.9 MB | 46.15 | 86.99 | 1.88 | 78.2 |
| gzip compress 1 | PRIDE XML, 48.0 MB | 7.31 | 16.98 | 2.32 | 469.8 |
| gzip compress 5 | PRIDE XML, 48.0 MB | 19.65 | 42.10 | 2.14 | 182.6 |
| gzip compress 9 | PRIDE XML, 48.0 MB | 32.22 | 65.22 | 2.02 | 112.0 |
| gzip compress 1 | FASTQ, 57.2 MB | 13.53 | 30.29 | 2.24 | 260.0 |
| gzip compress 5 | FASTQ, 57.2 MB | 43.60 | 87.54 | 2.01 | 83.0 |
| gzip compress 9 | FASTQ, 57.2 MB | 89.31 | 148.46 | 1.66 | 40.9 |
| gzip decompress | Silesia tar, 211.9 MB | 4.22 | 8.75 | 2.07 | 842.1 |
| gzip decompress | PRIDE XML, 48.0 MB | 3.25 | 6.32 | 1.95 | 1086.9 |
| gzip decompress | FASTQ, 57.2 MB | 4.58 | 12.62 | 2.76 | 773.8 |
| zlib compress 1 | Silesia tar, 211.9 MB | 10.38 | 22.86 | 2.20 | 336.3 |
| zlib compress 5 | Silesia tar, 211.9 MB | 27.66 | 56.76 | 2.05 | 129.8 |
| zlib compress 9 | Silesia tar, 211.9 MB | 45.89 | 86.83 | 1.89 | 79.1 |
| zlib compress 1 | PRIDE XML, 48.0 MB | 7.26 | 16.82 | 2.32 | 465.9 |
| zlib compress 5 | PRIDE XML, 48.0 MB | 19.62 | 41.94 | 2.14 | 181.5 |
| zlib compress 9 | PRIDE XML, 48.0 MB | 33.03 | 65.05 | 1.97 | 109.1 |
| zlib compress 1 | FASTQ, 57.2 MB | 13.40 | 30.13 | 2.25 | 260.7 |
| zlib compress 5 | FASTQ, 57.2 MB | 43.60 | 87.38 | 2.00 | 83.1 |
| zlib compress 9 | FASTQ, 57.2 MB | 91.21 | 148.30 | 1.63 | 40.0 |
| zlib decompress | Silesia tar, 211.9 MB | 4.06 | 8.03 | 1.98 | 876.1 |
| zlib decompress | PRIDE XML, 48.0 MB | 3.02 | 5.59 | 1.85 | 1157.0 |
| zlib decompress | FASTQ, 57.2 MB | 5.55 | 10.59 | 1.91 | 639.2 |
| raw DEFLATE compress 1 | Silesia tar, 211.9 MB | 10.44 | 22.57 | 2.16 | 167.0 |
| raw DEFLATE compress 5 | Silesia tar, 211.9 MB | 28.13 | 56.47 | 2.01 | 64.1 |
| raw DEFLATE compress 9 | Silesia tar, 211.9 MB | 46.56 | 86.54 | 1.86 | 38.7 |
| raw DEFLATE compress 1 | PRIDE XML, 48.0 MB | 7.22 | 16.52 | 2.29 | 460.6 |
| raw DEFLATE compress 5 | PRIDE XML, 48.0 MB | 19.56 | 41.65 | 2.13 | 179.5 |
| raw DEFLATE compress 9 | PRIDE XML, 48.0 MB | 32.78 | 64.76 | 1.98 | 109.5 |
| raw DEFLATE compress 1 | FASTQ, 57.2 MB | 13.33 | 29.84 | 2.24 | 262.4 |
| raw DEFLATE compress 5 | FASTQ, 57.2 MB | 43.14 | 87.09 | 2.02 | 83.9 |
| raw DEFLATE compress 9 | FASTQ, 57.2 MB | 89.87 | 148.01 | 1.65 | 40.5 |
| raw DEFLATE decompress | Silesia tar, 211.9 MB | 3.99 | 7.74 | 1.94 | 890.7 |
| raw DEFLATE decompress | PRIDE XML, 48.0 MB | 2.96 | 5.30 | 1.79 | 1175.6 |
| raw DEFLATE decompress | FASTQ, 57.2 MB | 5.40 | 10.30 | 1.91 | 326.0 |
| BGZF compress 1 | PRIDE XML, 48.0 MB | 12.11 | 29.03 | 2.40 | 144.1 |
| BGZF compress 5 | PRIDE XML, 48.0 MB | 19.95 | 45.66 | 2.29 | 89.0 |
| BGZF compress 9 | PRIDE XML, 48.0 MB | 32.06 | 69.50 | 2.17 | 56.0 |
| BGZF compress 1 | BAM, 76.2 MB | 12.56 | 24.09 | 1.92 | 271.8 |
| BGZF compress 5 | BAM, 76.2 MB | 24.13 | 47.06 | 1.95 | 144.9 |
| BGZF compress 9 | BAM, 76.2 MB | 44.51 | 79.02 | 1.78 | 80.3 |
| BGZF decompress | PRIDE XML, 48.0 MB | 3.27 | 6.44 | 1.97 | 530.9 |
| BGZF decompress | BAM, 76.2 MB | 2.74 | 5.98 | 2.18 | 1282.4 |

## Terms

- **Peer time / zipir time**: median wall time of the peer divided by zipir's median in the same batch and level lane. Below 1.00 the peer is faster. Summary values are geometric means over files.
- **Output size**: the peer's compressed bytes divided by zipir's at the same lane. "+25% size" means the peer wrote 25% more bytes.
- **Compression ratio**: plaintext bytes divided by compressed bytes; higher is smaller output.
- **MB/s**: plaintext (decoded) MB, 10^6 bytes, per second of median wall time, for both directions.
- **Peak RSS**: the maximum resident set size of the whole process, as Zebrac reports it. It includes the program's runtime, libc for the C tools, I/O buffers, and codec state.
- **Streaming**: the tool reads and writes through fixed buffers, so memory does not grow with the input. Every tool in this report streams except zflate, whose adapter holds the whole input in memory in both directions; its rows are reported, but it is never ranked as the fastest peer.

### Levels

| Tool | fast | balanced | dense | Scale |
| --- | --- | --- | --- | --- |
| zipir | 1 | 5 | 9 | 1, 5, 9 (the only levels) |
| zlib-ng | 1 | 5 | 9 | 0 to 9 |
| ISA-L igzip | 0 | 1 | 2 | 0 to 3; level 3 was not on its own speed-size frontier |
| Zig std | 1 | 5 | 9 | 1 to 9 |
| bgzip + libdeflate | 1 | 5 | 9 | bgzip -l 0 to 9; htslib maps 1, 5, 9 to libdeflate 1, 6, 12 |
| bgzip + zlib-ng | 1 | 5 | 9 | bgzip -l 0 to 9 |
| zflate | 1 | 6 | 12 | 1 to 12; the libdeflate levels bgzip maps 1, 5, 9 to |

Peer levels were chosen from peer-only measurements, never from a zipir result.

## Inputs

| Category | Class | Format | File | Plaintext | Stored | Operations |
| --- | --- | --- | --- | --- | --- | --- |
| Sequencing | small | gzip | `SRR389222_sub1.fastq.gz` | 20.2 MB | 3.3 MB | compress, decompress |
| Sequencing | small | zlib | `SRR389222_sub1.fastq.zlib` | 20.2 MB | 3.2 MB | compress, decompress |
| Sequencing | small | raw DEFLATE | `SRR389222_sub1.fastq.deflate` | 20.2 MB | 3.2 MB | compress, decompress |
| Sequencing | small | BGZF | `hapmap_3.pop_stratified_chr21.vcf.gz` | 11.5 MB | 2.5 MB | compress, decompress |
| Sequencing | medium | gzip | `DRR003897.fastq.gz` | 57.2 MB | 22.0 MB | compress, decompress |
| Sequencing | medium | zlib | `DRR003897.fastq.zlib` | 57.2 MB | 21.6 MB | compress, decompress |
| Sequencing | medium | raw DEFLATE | `DRR003897.fastq.deflate` | 57.2 MB | 21.6 MB | compress, decompress |
| Sequencing | medium | BGZF | `chr21.bam` | 76.2 MB | 12.9 MB | compress, decompress |
| Mass spectrometry | small | gzip | `55merge_tandem.mzid.gz` | 1.2 MB | 0.3 MB | compress, decompress |
| Mass spectrometry | small | zlib | `55merge_tandem.mzid.zlib` | 1.2 MB | 0.3 MB | compress, decompress |
| Mass spectrometry | small | raw DEFLATE | `55merge_tandem.mzid.deflate` | 1.2 MB | 0.3 MB | compress, decompress |
| Mass spectrometry | small | BGZF | `55merge_tandem.mzid.gz` | 1.2 MB | 0.3 MB | compress, decompress |
| Mass spectrometry | medium | gzip | `PRIDE_Exp_Complete_Ac_22134.xml.gz` | 48.0 MB | 10.7 MB | compress, decompress |
| Mass spectrometry | medium | zlib | `PRIDE_Exp_Complete_Ac_22134.xml.zlib` | 48.0 MB | 10.5 MB | compress, decompress |
| Mass spectrometry | medium | raw DEFLATE | `PRIDE_Exp_Complete_Ac_22134.xml.deflate` | 48.0 MB | 10.5 MB | compress, decompress |
| Mass spectrometry | medium | BGZF | `PRIDE_Exp_Complete_Ac_22134.xml.gz` | 48.0 MB | 11.3 MB | compress, decompress |
| General | small | gzip | `cantrbry.tar.gz` | 2.8 MB | 0.7 MB | compress, decompress |
| General | small | zlib | `cantrbry.tar.zlib` | 2.8 MB | 0.7 MB | compress, decompress |
| General | small | raw DEFLATE | `cantrbry.tar.deflate` | 2.8 MB | 0.7 MB | compress, decompress |
| General | small | BGZF | `cantrbry.tar.gz` | 2.8 MB | 0.8 MB | compress, decompress |
| General | medium | gzip | `silesia.tar.gz` | 211.9 MB | 68.2 MB | compress, decompress |
| General | medium | zlib | `silesia.tar.zlib` | 211.9 MB | 68.6 MB | compress, decompress |
| General | medium | raw DEFLATE | `silesia.tar.deflate` | 211.9 MB | 68.6 MB | compress, decompress |

The gzip, zlib, and raw DEFLATE rows of a category compress the same plaintext; every decoder of a format reads the same file. The sequencing BGZF inputs are real BGZF files (a VCF and a BAM), so their plaintext differs from the FASTQ of the other formats. Sanity-class files (under 120 KB) are measured but left out of the summary, since process start-up dominates them.

## Method

- **Matched rounds.** All tools for one file and operation run in one Zebrac batch: 3 warmup rounds, then exactly 25 measured rounds, each round running every command once in a changing order. Load on the machine then slows every tool in the same rounds, which keeps the ratios fair. Times are medians of the 25 rounds.
- **Whole commands.** Each sample is a complete process: start-up, reading the input file, and writing the output to `/dev/null` (or to a pipe Zebrac discards). This is what a user running the command sees, not a library inner loop.
- **Correctness before timing.** Every tool was qualified on these files before it was timed: decoded bytes match an independent reference (GNU gzip, Python zlib, or a BGZF block walker that shares no code with zipir), and compressed output decodes back to the input with the reference decoder and with the tool itself. During the run, each compressor's output was decoded again and compared with the input.
- **Same inputs.** Every tool in a batch reads the same file; compression reads the plaintext from the page cache.
- **One thread.** Every tool runs single-threaded (`bgzip -@1`, no ISA-L threads); zipir is single-threaded by design.
- **Disturbed batches.** Other work on the machine can slow a block of rounds for every tool in a batch, which widens the spread of the 25 rounds. Each batch is timed once and judged on its medians; a wide spread is shown, not re-timed, because the machine is never quiet. In the 46 batches of this report the largest spread (third quartile over first) is 104.0%; 92 rows exceed 6% (`spread_pct` in `measurements.tsv`).
- **Consistency.** zipir's results on the same stream in different containers must agree: raw DEFLATE against zlib decode of the same DEFLATE stream, and raw DEFLATE against zlib and gzip compression of the same plaintext (their checksums cost a few percent). This catches a batch slowed as a whole, which keeps a tight spread. Largest difference in this run: 60.8% over 42 pairs.
- **Shared core.** zipir's user-space cycles per wall second, 3.46 GHz at the median, fell below 60% of that in 8 batches: raw DEFLATE decompression of mzIdentML (1.0 GHz); raw DEFLATE compression of mzIdentML (1.1 GHz); BGZF decompression of Canterbury tar (1.4 GHz); BGZF compression of Canterbury tar (1.6 GHz); BGZF decompression of PRIDE XML (1.7 GHz); raw DEFLATE compression of Silesia tar (1.7 GHz); BGZF compression of PRIDE XML (1.7 GHz); raw DEFLATE decompression of FASTQ (1.8 GHz). There the pinned core was shared with other work, so their MB/s understate every tool's speed; their ratios hold, because every tool ran in the same rounds. Cycles per byte (`cycles` in `measurements.tsv`) do not depend on this.

## Tools and versions

- **zipir** at the commit above: the four `tools/` adapters (`zipir-gzip`, `-zlib`, `-deflate`, `-bgzf`), which import the library directly. Zig 0.16.0, ReleaseFast, `-Dcpu=native`, stripped, single-threaded.
- **zlib-ng** 2.3.3: the `minigzip` CLI for gzip; for zlib and raw DEFLATE, a small C adapter over its native API (`windowBits` 15 and -15). Static, `WITH_NATIVE_INSTRUCTIONS`, library defaults otherwise.
- **ISA-L igzip** 2.32.1: the `igzip` CLI, static, one thread, native build.
- **Zig std** 0.16.0: `std.compress.flate` through a Zig adapter, ReleaseFast, native CPU.
- **bgzip** from htslib 1.24, `-@1`: once with libdeflate 1.26 (static; the configuration bioconda ships) and once with zlib-ng 2.3.3 in zlib-compatible mode (static). htslib's default compiler flags; the codec libraries use native instructions.
- **zflate** 1.0.0 (crates.io, pinned by a tracked `Cargo.lock`), a pure-Rust codec on libdeflate's design, for BGZF: a small Rust adapter cuts the input into 65,280-byte blocks, as `bgzip` does for binary data, and checks each block's CRC-32 and size when decoding. rustc 1.98.0, release profile, `target-cpu=native`, one thread.
- Every build targets this host's CPU (Zen 2: AVX2 is the widest vector extension available). A binary built here assumes AVX2; this report does not describe older x86-64 CPUs.

## Run conditions

- Host: AMD Ryzen 9 3950X, 32 logical CPUs, Linux 7.3.6-200.fc44.x86_64 x86_64, CPU governor `schedutil`. CPU flags include AVX2, BMI2, and PCLMULQDQ; there is no AVX-512 or VPCLMULQDQ.
- Every batch ran pinned to CPU 6 (`taskset -c 6`). The machine was in normal use: the 1-minute load average around the batches ranged from 3.5 to 13.6. Matched rounds keep that load from favoring one tool (see [Method](#method)).
- Zebrac 0.6.2, Zig 0.16.0, GCC 16.2.1. Files were in the page cache.

## Limits

- One machine, one CPU model. ARM64 and macOS are compile-tested only; their speed is not measured.
- Large files (about 125 MB to 235 MB compressed) are not in this run, and BGZF on Silesia (generalized medium) is not either: its compression batch, dominated by `bgzip -l 9` (libdeflate 12) and zflate 12, did not finish within the run's time limit, so its decompression batch did not run. Silesia is measured for gzip, zlib and raw DEFLATE.
- Peers outside this set (libdeflate's own CLI, GNU gzip, the host zlib, pigz, Rust flate2) passed the correctness checks on the sanity and small files but were not timed in this run.
- zipir has three levels; peers offer more. The curves compare three points per tool, not full frontiers.
- The results compare command-line tools, including start-up and file I/O; they do not rank library cores.

## Files

- [`measurements.tsv`](measurements.tsv): every timed row (file, tool, level, time quartiles, peak RSS, sizes, ratios against zipir, CPU cycles and instructions).
- [`summary.tsv`](summary.tsv): the values behind the summary figure and table.
- Generated by [`bench/report.py`](../report.py) from the `prime-lanes` run of [`tools/bench.sh`](../../tools/README.md).
