# Presets

A preset says what a stream is for, not how hard an algorithm should try, so `fast`, `even` and `dense` mean the same in gzip, zlib, raw DEFLATE, BGZF, zstd, LZ4 and Snappy, and at every input size:

- **`fast`** puts speed first. Its only promise about size is that the output is never much larger than the input: data that does not compress is stored as it is, so a stream grows by a few fixed bytes, and by a few more for each 32 to 128 KiB ([`compressBound`](API#the-shared-shape) gives the most it can be, and [Formats and limits](Formats-and-Limits#zstd) works that out for zstd).
- **`even`** is the default: fast enough for everyday use, and aiming to compress about as well as the middle levels of the format's other tools.
- **`dense`** aims for the smallest output, with speed second: the size other tools reach at the highest level still worth its time, in no more than their time.

Sequencing reads show the three side by side. This script writes 20,000 reads of 150 bases taken from one random 200 kb genome, with a substitution about every 200 bases and Illumina-style quality letters; its seed fixes every byte, so the run below gives the same sizes on any machine:

<!-- file: make_reads.py -->
```python
import random

rng = random.Random(1)
genome = "".join(rng.choice("ACGT") for _ in range(200_000))
for n in range(20_000):
    start = rng.randrange(len(genome) - 150)
    read = list(genome[start:start + 150])
    for i in range(150):
        if rng.random() < 0.005:
            read[i] = rng.choice("ACGT")
    quality = "".join(rng.choice("FFFFFFF:,") for _ in range(150))
    print(f"@read.{n} run=7\n{''.join(read)}\n+\n{quality}")
```

```console
$ python3 make_reads.py > reads.fastq
$ wc -c reads.fastq
6428890 reads.fastq
$ for format in gzip zlib deflate bgzf zstd lz4 snappy; do printf '%-8s' $format; for preset in fast even dense; do printf ' %9d' $(zipir compress --format $format --$preset reads.fastq | wc -c); done; echo; done
gzip       1977289   1669078   1611528
zlib       1977277   1669066   1611516
deflate    1977271   1669060   1611510
bgzf       1876790   1715138   1675891
zstd       1850696   1291117   1035446
lz4        3035509   2308415   1903657
snappy     2940244   2357902   2023532
```

Each row is one format, and its three numbers are the bytes `fast`, `even` and `dense` write.

## Choosing one in the command and the library

The command takes `--fast`, `--even` or `--dense`, and `even` when none is given; `--level 1`, `--level 5` and `--level 9` are older spellings of the same three. The library takes `.preset = .fast`, `.even` or `.dense` in every `CompressOptions`. The numbers behind `zipir.Preset` (1, 5, 9) are those spellings, so compare a preset with another tool by measured size and speed, never by its number.

Within one zipir version, the same input and preset give the same bytes on every CPU and build. A later version may write different bytes that decode to the same input.

## What each preset is compared with

Other tools number their levels differently (igzip has 0 to 3, zrip -7 to 4), so the benchmarks compare each preset with a level of each tool chosen by what it means: `fast` with a level at the fast end of the tool's scale, `even` with one in its middle, and `dense` with its sweet spot, the last level that still buys about 1% of size for each doubling of time. The table gives the level used for each tool.

| Tool                              | Formats              | `fast` | `even` | `dense` |
| --------------------------------- | -------------------- | -----: | -----: | ------: |
| zlib-ng                           | gzip, zlib, DEFLATE  |      1 |      5 |       7 |
| ISA-L igzip                       | gzip                 |      0 |      1 |       2 |
| libdeflate                        | gzip, zlib, DEFLATE  |      1 |      6 |      10 |
| zflate                            | zlib, BGZF           |      1 |      6 |      10 |
| `bgzip` with libdeflate           | BGZF                 |      1 |      5 |       8 |
| `bgzip` with zlib-ng              | BGZF                 |      1 |      5 |       7 |
| libzstd, rust-zstd, structured-zstd | zstd               |      1 |      6 |      11 |
| klauspost zstd                    | zstd                 |      1 |      6 |      10 |
| zrip                              | zstd                 |      1 |      3 |       4 |
| liblz4, AOCL, fastcompress        | LZ4                  |      1 |      2 |       8 |
| lz4rip                            | LZ4                  |      1 |      2 |       3 |
| pierrec/lz4                       | LZ4                  |      0 |      0 |       1 |
| lz4_flex                          | LZ4                  |      1 |      1 |       1 |
| Google's snappy library           | Snappy               |      1 |      2 |       2 |
| klauspost snappy                  | Snappy               |      1 |      2 |       3 |
| snzip, golang/snappy, snap        | Snappy               |      1 |      1 |       1 |

- Levels above a tool's sweet spot are not run: they buy under 1% of size for about twice the time, and on inputs over 256 KiB zstd's levels 13 to 15 search binary trees of matches and 16 up choose matches with an optimal parser (on small inputs these start at lower levels), neither of which zipir has.
- A tool with one level stands in every column. LZ4 tools write blocks of 64 KiB at their first level, which is their fastest way, and of 4 MiB above it, which is their smallest.
- The [benchmark report](Benchmarking) shows where each preset lands against these levels, file by file.
