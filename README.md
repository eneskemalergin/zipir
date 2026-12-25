<!-- markdownlint-disable MD033 MD041 -->

<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/logo-readme-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/logo-readme-light.svg">
    <img src="assets/logo-readme-light.svg" alt="zipir logo: a zipper of data cells closing under an amber slider, above the name zipir" width="170">
  </picture>
  <p><strong>Streaming compression for Zig, in fixed memory.</strong></p>
  <p>
    <a href="https://github.com/eneskemalergin/zipir/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/eneskemalergin/zipir/ci.yml?branch=main&amp;style=flat-square&amp;label=CI&amp;logo=githubactions" alt="CI status"></a>
    <a href="CHANGELOG.md"><img src="https://img.shields.io/badge/version-0.5.3-2C8EBB?style=flat-square" alt="Version 0.5.3"></a>
    <a href="https://ziglang.org/download/"><img src="https://img.shields.io/badge/Zig-0.16%20and%200.17-F7A41D?style=flat-square&amp;logo=zig&amp;logoColor=white" alt="Zig 0.16 and 0.17"></a>
    <a href="#a-few-honest-tradeoffs"><img src="https://img.shields.io/badge/status-development-4B9D6E?style=flat-square" alt="Status: development"></a>
    <img src="https://img.shields.io/badge/dependencies-none-2D7D46?style=flat-square" alt="No external dependencies">
    <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-4B9D6E?style=flat-square" alt="MIT License"></a>
  </p>
  <p>
    <a href="https://github.com/eneskemalergin/zipir/wiki/Home"><img src="https://img.shields.io/badge/wiki-documentation-2563EB?style=flat-square" alt="Wiki documentation"></a>
    <a href="https://github.com/eneskemalergin/zipir/wiki/API"><img src="https://img.shields.io/badge/API-reference-7C3AED?style=flat-square" alt="API reference"></a>
    <a href="bench/linux-x86-avx2/README.md"><img src="https://img.shields.io/badge/benchmarks-report-F59E0B?style=flat-square" alt="Benchmark report"></a>
  </p>
</div>

---

> [!NOTE]
> `zipir` takes its name from the Turkish word `zıpır`, meaning lively, restless, or mischievous. The ASCII spelling also hints at `zip` and keeps the name easy to use in source code and command lines. The playful name does not change the deliberately explicit API names or format terminology.

## Why zipir exists

I kept reaching for compression in my other projects. Zig's standard library already provides most commonly used algorithms and gives me a strong starting point, but my workflows keep raising the same questions: how much memory does a stream need, where does checksum work happen, and which hot paths are worth tuning? Calling C libraries is one of Zig's strengths, but it can add a static dependency and another build choice to every project that uses it. Zipir is my attempt to keep the common path in one small Zig package that my projects can share.

The library has no external dependencies, does not create threads, and does not allocate during codec operations. The goal is not to replace every compression library. The goal is to make the common bounded streaming path pleasant to use and straightforward to measure.

- **gzip, zlib, raw DEFLATE, zstd, LZ4, and Snappy**, compressed and decompressed, with three presets that mean the same in every format: `fast` puts speed first, `even` (the default) is fast enough for everyday use and aims to compress about as the middle levels of other tools do, and `dense` aims for the smallest output, with speed second ([Presets](https://github.com/eneskemalergin/zipir/wiki/Presets)).
- **BGZF**, the blocked gzip of bioinformatics: blocks that end at text lines as `bgzip`'s do, `.gzi` indexes, seeking by virtual or uncompressed offset, and the virtual offset of the next byte for BAM indexes.
- **tar** archives (ustar, pax, GNU), read and written plain or through any of these formats but raw DEFLATE in the command, and through any reader and writer in the library.
- A library of `std.Io` readers and writers over workspaces you own, encoders and decoders for whole streams held in memory and for the bare LZ4 and Snappy blocks inside other formats, and a `zipir` command for all of it.

<p align="center">
  <a href="bench/linux-x86-avx2/README.md">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="bench/linux-x86-avx2/figures/summary-dark.png">
      <source media="(prefers-color-scheme: light)" srcset="bench/linux-x86-avx2/figures/summary-light.png">
      <img src="bench/linux-x86-avx2/figures/summary-light.png" alt="For gzip, zlib, raw DEFLATE, BGZF and zstd, each zipir preset against its comparator: the comparator's time, size and memory as multiples of zipir's" width="100%">
    </picture>
  </a>
</p>
<p align="center"><sub>Each codec and preset against the one tool it is measured with, on one core of a Linux x86-64 host (AMD Ryzen 9 3950X). Right of 1x, zipir is ahead: the comparator takes more time, writes more bytes, or holds more memory. For <code>even</code> and <code>dense</code> the size is read at zipir's speed. The <a href="bench/linux-x86-avx2/README.md">benchmark report</a> has every codec in detail.</sub></p>

zipir holds each stream in a workspace of fixed size, allocated before it reads any input: 428,624 bytes for the gzip and zlib compressors and 8 fewer for raw DEFLATE, 427,072 for LZ4, 427,776 for Snappy, 657,544 for BGZF, and 5,013,952 for zstd, whose window is larger. The whole `zipir` process peaks at 0.62 to 0.77 MiB in the DEFLATE formats and at 4.83 MiB for zstd `dense`.

## A few honest tradeoffs

> [!NOTE]
> zipir supports Linux and macOS on x86-64 and ARM64, and CI tests all four. Windows is not supported. I would like to support it properly, but keeping native Windows builds reliable takes more time than I can justify, and I would rather say so than publish something I cannot support well. WSL with the Linux build may work; I have not tested it.
>
> Acceleration is x86-64 first. The kernels for CRC-32 and CRC-32C (PCLMUL, SSE4.2), for Adler-32 (AVX2), and for the decode loops of DEFLATE (BMI2) and Snappy (AVX2) are compiled in when the build targets a CPU that has them, as a default build does for its own, and chosen at run time otherwise. Every speed number I publish is from Linux x86-64 with AVX2. On ARM64, the Snappy loop uses NEON, and both CRCs use the ARMv8 instructions when the build targets a CPU that has them; the rest runs on the portable path. Every accelerated kernel keeps a portable fallback, so no feature depends on the CPU, only speed does.

The benchmark report measures version 0.5.0 on one host and one core: every number comes from one run in which zipir and every peer were checked for correctness first and then timed in the same rounds. Since then, most formats have come to compress and decompress faster, zstd `dense` writes smaller frames on some inputs, and LZ4 and Snappy are new; the report shows none of this yet. It does not cover ARM64 or macOS.

zipir lists, tests, and creates tar archives, but it does not extract them: writing files named by an archive needs a filesystem-safety policy, and GNU tar already has one. zstd and LZ4 dictionaries are not supported.

## Start

Build with Zig 0.16 or 0.17 from the repository root:

```sh
zig build --release=fast
./zig-out/bin/zipir compress input > input.gz
./zig-out/bin/zipir decompress input.gz > input.out
./zig-out/bin/zipir compress --format bgzf reads.fastq > reads.fastq.gz
./zig-out/bin/zipir bgzf index reads.fastq.gz
./zig-out/bin/zipir tar create notes > notes.tar.gz
```

The [getting-started guide](https://github.com/eneskemalergin/zipir/wiki/Getting-Started) walks through these and the tests. To use the library, [add zipir as a dependency](https://github.com/eneskemalergin/zipir/wiki/Library-Guide#add-zipir-as-a-dependency) from its release source package.

## Documentation

The [wiki](https://github.com/eneskemalergin/zipir/wiki/Home) holds the guides and the reference:

[Getting started](https://github.com/eneskemalergin/zipir/wiki/Getting-Started) | [Command line](https://github.com/eneskemalergin/zipir/wiki/Command-Line) | [Library guide](https://github.com/eneskemalergin/zipir/wiki/Library-Guide) | [API reference](https://github.com/eneskemalergin/zipir/wiki/API)

[Formats and limits](https://github.com/eneskemalergin/zipir/wiki/Formats-and-Limits) | [Platforms and acceleration](https://github.com/eneskemalergin/zipir/wiki/Platforms-and-Acceleration) | [Benchmarking](https://github.com/eneskemalergin/zipir/wiki/Benchmarking) | [Development](https://github.com/eneskemalergin/zipir/wiki/Development)

## License

MIT. See [LICENSE](LICENSE). Notices for third-party work zipir derives from are in [NOTICE](NOTICE). The logo files in `assets/` adapt the Zig logo and are licensed CC BY-SA 4.0, as `NOTICE` details.

---

<p align="center"><em>
  Narrow banks hold fast -<br>
  great rivers fold into mist,<br>
  no new soil disturbed.
</em></p>
