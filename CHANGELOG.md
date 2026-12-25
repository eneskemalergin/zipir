# Changelog

Changes by version, newest first. Before 1.0, a minor version may change the API; every such change is listed here with what replaces it.

## [Unreleased]

### Added

- **LZ4** (`zipir.lz4`, `--format lz4`): reads and writes LZ4 frames, which `.lz4` files hold, with the three presets of every format, in fixed workspaces that do not grow with the size of a frame's blocks. The `lz4` tool reads what zipir writes, and zipir reads every frame the tool writes but those with a dictionary and the legacy format.
- **Snappy** (`zipir.snappy`, `--format snappy`): reads and writes Snappy's framing format, which `.sz` files hold, with the three presets of every format. No byte of a chunk can be read before its checksum has passed.
- **Bare LZ4 and Snappy blocks** (`BlockDecoder` and `BlockEncoder` of `zipir.lz4` and `zipir.snappy`): the blocks that databases, Parquet, Avro and other formats store inside their own files, read and written in memory.
- **Slices into slices** (`SliceEncoder` in `gzip`, `zlib`, `deflate`, `zstd`, `lz4`, and `snappy`): compresses a slice straight into a buffer of your own, and says `OutputTooSmall` when the stream does not fit.
- **Which format is it?** (`zipir.detect`): names the format that a reader's next bytes announce, without consuming any, as `--format auto` does in the command.
- **The size of a BGZF block** (`bgzf.blockSize`): read from the first bytes of the block, so a program that reads single blocks no longer has to parse the header itself.
- **`--format bgzf` for `decompress` and `test`**: refuses gzip that is not BGZF, with `NotBgzf`.

### Changed

- **`Format`** has two new members, `lz4` and `snappy`, so a `switch` that names every format needs both.
- **`flush` of a zstd compressor** (`zstd.Compressor`): hands its bytes to your output writer and no longer flushes that writer, as in every other format. A program that relied on it calls `flush` on its own writer too.
- **Lines longer than the buffer** (`bgzf.Decompressor`, `zstd.Decompressor`): `takeDelimiter` and its relatives return `StreamTooLong`, as with gzip and every reader of the standard library, and reading can go on from the start of the line. Before, they returned `ReadFailed` with `PeekTooLarge` in `err`, and the reader was done. A program that caught that case has to catch `StreamTooLong` now.
- **Messages of the command**: name the file and the reason, as in `zipir: reads.fastq.gz: Truncated`, or the argument that is wrong. The help is printed when an argument is missing. A script that compares the whole line has to change.
- **An archive that is not whole** (`tar.Writer.finish`): returns the new error `Truncated` when the archive was not read to its end, also because its output failed. Before, it gave a number of entries. A `switch` over `tar.WriteError` needs the new name.
- **Wrong use stops with a message** in every build: an output that overlaps the input of a slice call, of a bare block's call, or of `bgzf.BlockDecoder.decodeBlockInto`, `seek` with another file than `init` got, and `pledge` after the first write. In a release build, these did something undefined.
- **A request for too much room** (`writableSlice` over 32 KiB on a `zstd.Compressor`): is `WriteFailed` as before, and no longer closes the compressor.
- **Trailing data behind zstd** (`trailing_data = .leave`): needs an input reader with a buffer of 8 bytes, before 4.
- **Workspace sizes**: `zstd.Decompressor` is 131,072 bytes larger, `deflate.Compressor` 16 bytes smaller, and the other DEFLATE and BGZF compressors, `bgzf.BlockEncoder`, and `bgzf.Decompressor` 8 bytes smaller.
- **zstd decoding speed** (`zstd.SliceDecoder`, `zstd.Decompressor`): small items such as arrays, records, and pages decode much faster, and larger data somewhat faster. Decoded bytes and errors are the same.
- **Compression speed** (gzip, zlib, raw DEFLATE, BGZF): `even` and `dense` compress faster, and so do streams of up to 1 KiB at every preset. BGZF gains the most, with small blocks and with data that does not compress. The output is the same.
- **zstd compression speed** (`zstd.Compressor`): small items compress much faster at every preset, and larger data slightly faster.
- **Blocks as soon as they are full** (`bgzf.Compressor`, `bgzf.BlockSplitter`): with the `fill` split, a block is written once `BLOCK_INPUT` (65,280) bytes are there. Before, both waited for 128 KiB. The blocks are the same.
- **Long runs of one byte** (`splatByteAll` on any compressor's writer): a run longer than the writer's buffer is taken many times faster. The output is the same.
- **Smaller zstd frames** (`zstd.Compressor`): `dense` frames of up to 4 KiB take about 2% less space on average, and short pieces of DNA much less. A single frame can be larger than before, mostly by a few bytes. At `even`, frames of up to 16 KiB can be smaller or larger, which adds up to less than 0.1%. At `fast`, some frames are a few bytes smaller, nearly all of them under 4 KiB. Larger frames are almost always the same as before, and otherwise a few bytes smaller. Every zstd decoder reads them.

### Fixed

- **zstd files of many small blocks** (`zstd.Decompressor`): a file that was flushed often, such as a log, was slow to read by lines or with `peek` and `take`, and a file made for the purpose could keep a reader busy for seconds with 100 KB. Both are read at normal speed now. Every version since 0.5.0 has the fault.
- **zstd readers that hung or stopped the program** (`zstd.Decompressor`): a skippable frame behind an input reader with a very small buffer hung, and after some failures `err` was null, so a program that looked for the reason crashed.
- **Failed readers** (`gzip`, `zlib`, `deflate`, `bgzf`, `zstd`): a reader that has failed gives the same error again however it is asked. Before, `err` could change, and a DEFLATE reader could stop a program built in Debug or ReleaseSafe.
- **BGZF seeks that are refused** (`seek`, `seekUncompressed`): the reader has failed, and reads nothing until the next seek. Before, the next read gave bytes from the wrong place.
- **Writers after a failure**: `flush` after a failed output is `WriteFailed`, and a second `finish` on a BGZF compressor is refused. Before, one succeeded and the other wrote again.
- **One index builder for several files** (`bgzf.IndexBuilder`): the compressor's `init` empties it. Before, the second index held the entries of the first.
- **tar archives that ended early** (`tar.Writer`): a source whose `next` fails with `EndOfStream` or `WriteFailed` is reported. Before, the archive ended there without its end blocks, and nothing said so.
- **Plain tar files** (`tar.Reader`): the file's own reader can be pumped into it with `streamRemaining`. Before, that hung.
- **Sparse files in pax archives** (`tar.Reader`, `zipir tar list`): are `UnsupportedEntry`, as those in GNU tar's own format are. Before, the packed pieces were read as if they were the file, with the wrong size and often a wrong name, and nothing said so.
- **A damaged checksum in a tar header** (`tar.Reader`): is always `BadHeaderChecksum`.
- **`zipir tar create`**:
  - An archive written into the folder that it packs leaves itself out. Before, it held a cut copy of itself, and unpacking it in the same folder replaced the archive by that copy.
  - A symbolic link that takes the place of a file or a folder during the run is not followed: the folder is packed as it was, and for a file the command stops. Before, files from outside the folder could get into the archive.
  - A file that changes while it is packed is a warning. Before, the archive could hold a mix of old and new content, and nothing said so. A file that gets shorter is an error, as it was.
- **`zipir bgzf index`**: warns about a file without its EOF marker, and reads the file once instead of twice.
- **Names in `zipir tar list`**: control characters are printed as GNU tar prints them. Before, a name could change the terminal or forge a line of the listing.
- **CPUs that are not 64-bit and little-endian**, such as s390x and 32-bit x86: building zipir for one stops with an error that says so. Earlier versions built for big-endian CPUs without a word and wrote damaged files. No released binary is for such a CPU.
- **Notices** (`NOTICE`): name the table and the rule of the DEFLATE encoder that come from libdeflate. Before, only the decoder's parts were named.
- **BGZF blocks that are too large** (`bgzf.BlockEncoder.compressBlock`): more than `BLOCK_INPUT` (65,280) bytes is the error `BlockTooLarge`. Before, a release build wrote a damaged block when such data did not compress, and said nothing. The call can now fail, so it needs a `try` or a `catch`.

## [0.5.3] - 2026-12-12

zipir builds with Zig 0.17 as well as 0.16, says how large a compressed stream can get, decodes a whole gzip file held in memory, and decodes most gzip, zlib, raw DEFLATE, and BGZF data a little faster. Compressed output is the same as in 0.5.2, files written by earlier versions read as before, and programs that use the library need no change.

### Added

- **Zig 0.17**: zipir builds with Zig 0.17 as well as 0.16, from one source. Both give the same output, errors, and memory use, at about the same speed. The binaries of a release are still built with 0.16.0.
- **Worst-case sizes** (`compressBound` in `gzip`, `zlib`, `deflate`, `bgzf`, and `zstd`): the most bytes a stream can take for a given input length, at every preset, as long as the program does not flush in between. A program can reserve its output before it compresses, and never needs to grow it.
- **gzip held in memory** (`gzip.SliceDecoder`): decodes a whole gzip file, with all its members, straight into your own buffer. Its workspace is much smaller than the reader's, and damaged data gives the same errors.

### Changed

- **Faster decoding** (gzip, zlib, raw DEFLATE, and BGZF, in the library and in `zipir decompress`): most data decodes a little faster. Some decodes slightly slower, such as some gzip FASTQ files and zlib streams under 256 bytes.
- **Workspace sizes**: `zlib.Decompressor`, `deflate.Decompressor`, and `bgzf.Decompressor` are 128 bytes larger. The other sizes are the same.

## [0.5.2] - 2026-12-06

zstd frames can be of any length, a program that reads from an open connection gets each message as soon as the other side flushes it, and `dense` writes smaller zstd frames for data such as FASTQ and DNA. gzip, zlib, raw DEFLATE, BGZF, and tar output is the same as in 0.5.1, files written by earlier versions read as before, and programs that use the library need no change.

### Changed

- **Smaller `dense` zstd frames** (`zstd.Compressor`, `zipir compress --format zstd --dense`): frames of about 1 to 16 MiB take less space when short pieces come back all over the data, as in FASTQ and DNA. Every zstd decoder reads them.

### Fixed

- **Reading a connection that stays open** (`Decompressor` for gzip, zlib, raw DEFLATE, and BGZF): a read returns everything that has arrived before it waits for more, as the zstd decompressor already did. In earlier versions, a program that waited for a message the other side had flushed could wait forever.
  - A read can return fewer bytes at a time than before.
  - With `trailing_data = .leave`, a zlib or raw DEFLATE stream ends without waiting for a byte after it.
- **zstd frames over 4 GiB** (`zstd.Compressor`, `zipir compress --format zstd`): versions 0.5.0 and 0.5.1 crashed at every preset once one frame took in more than 4 GiB.
- **zstd frames that differed for the same input**: all of them decode correctly, but the bytes now depend only on the input, the preset, and where the program flushes.
  - At `dense`, a program that flushes after every few bytes could get other bytes in versions 0.5.0 and 0.5.1, depending on what the compressor's memory held before. A build with safety checks could stop with a panic.
  - Input of exactly 128 KiB, or a multiple of it, gives the same frame from a file, a pipe, or memory, and at exactly 128 KiB the frame records its size.
- **Damaged zstd frames** (`zstd.Decompressor`, `zstd.SliceDecoder`, `zipir decompress`): versions 0.5.0 and 0.5.1 accepted some damaged frames, and returned wrong bytes without an error when the frame had no checksum. These frames now fail with `BadHuffman`.

## [0.5.1] - 2026-12-03

The `zipir` command no longer loses data when several commands write into one file: it adds its output after what is already there. Compressed and decoded bytes are the same as in 0.5.0, and programs that use the library need no change.

One change needs action:

- **Make files again that several commands wrote together.** An example is a loop that compresses many files into one. In versions 0.1.2 to 0.5.0, such a file holds only part of the data. Files that a single run wrote, and output that went through a pipe, are not affected.

### Added

- **Checksums in one call** (`zipir.Crc32.hash`, `zipir.Adler32.hash`): each returns the checksum of one buffer.

### Changed

- **Speed**: the library computes CRC-32 checksums of short buffers much faster. Reading gzip and BGZF files is slightly faster, and no longer slows down a little in some programs that embed zipir.

### Fixed

- **Files shared by several commands**: zipir writes after what the file already holds, and the next command continues after it. The same holds for messages, so an error log keeps those of every run. The [command line page](https://github.com/eneskemalergin/zipir/wiki/Command-Line#compress) shows how several runs write one file.
- **Files with an unreliable size** (`zipir compress --format zstd`):
  - Files that do not report their true size, such as those under `/proc` and `/sys`, are compressed whole. Version 0.5.0 stopped with an error.
  - A file that changes while it is read no longer ends in an error that blames the output. A file under 128 KiB is compressed as it was read, and for a longer one the command stops with `InputSizeChanged`.

## [0.5.0] - 2026-12-02

zipir reads and writes zstd (RFC 8878), in the library and the command, without libzstd. gzip, zlib, raw DEFLATE, BGZF, and tar keep 0.4.0's bytes, errors, API, and workspace sizes. The [benchmark report](bench/linux-x86-avx2/README.md) measures this release against the tools each preset is compared with.

### Added

- `zipir.zstd`, zstd decoding and encoding:
  - `zstd.Decompressor`, a `std.Io.Reader` with the zlib reader's options (`max_output_bytes`, `trailing_data`), from an 8,808,832-byte workspace. It reads frames whose window is at most 8 MiB, which covers every level of the `zstd` command up to 19 without `--long`; a larger window is `WindowTooLarge`, and a frame that names a dictionary is `DictionaryUnsupported`. Concatenated and skippable frames are read, and a frame's content checksum and content size are checked whenever the frame carries them.
  - `zstd.SliceDecoder`, which decodes every frame of a slice into your buffer, with any window, from a 26,624-byte workspace.
  - `zstd.Compressor`, a `std.Io.Writer` with the `fast`, `even`, and `dense` presets, using windows of 512 KiB, 2 MiB, and 2 MiB, from a 5,013,952-byte workspace for every preset. A stream shorter than 128 KiB records its size in the frame header, so a reader can size its output; `pledge(size)` records it for a longer stream, and the command records a regular input file's size. Its frames are not byte-identical to libzstd's, and a later version may change them.
- The command: `--format zstd` for `compress`, `decompress`, `test`, `tar list`, `tar test`, and `tar create`; `--format auto` also detects zstd. A frame refused for a window over 8 MiB gets a second line naming `zstd -d`, or `zstd.SliceDecoder` in a program, which take any window.
- `NOTICE` adds libzstd's BSD license, for the zstd code that follows libzstd 1.5.7.

### Changed

- `zipir.Format` has a fourth value, `.zstd`: a `switch` over it needs a `.zstd` prong.
- The x86-64 release binaries are built for the x86-64-v3 instruction set (AVX2, BMI2, FMA) instead of the oldest x86-64 CPU. On an older CPU the Linux binary prints one line and exits with status 2; build from source there. The library still builds for any x86-64 CPU and picks its kernels at run time.

### Fixed

- When a command fails part way, what it already produced reaches standard output before the error: `decompress` writes the bytes it decoded before a damaged trailer or a limit, and `tar list` prints the entries it read whole before a cut, as GNU tar does. Up to 4 KiB of that output used to be dropped.

## [0.4.0] - 2026-11-29

0.4.0 makes `even` compression take about 20% to 33% less CPU time and `dense` about 25% to 60% less, and gzip decoding of FASTQ 15% to 19% less. It is a minor release because compressed output changes: BGZF files at every preset, and gzip, zlib, and raw DEFLATE streams at `even` and `dense`, differ from 0.3.2's, so tests that compare compressed bytes need new expected files. `fast` writes the same gzip, zlib, and raw DEFLATE bytes as 0.3.2. Decoded bytes, errors, and the API do not change. Sizes below compare exact output with 0.3.2's on the files of the benchmark report (Silesia, not compressed in earlier reports, excepted); times are CPU time on the same files, and on generated streams for the two lines about small streams.

### Changed

- `even` compression takes about 20% to 33% less CPU time. Its gzip, zlib, and raw DEFLATE output stays within 100 bytes of 0.3.2's. In BGZF blocks it searches less deep, so BGZF files are 0.2% to 2.3% larger (VCF 2.3%, BAM 0.8%, XML 0.4%).
- `dense` compression takes about 25% to 60% less CPU time: it searches a shallower match chain, and takes its shortest match and its hash key (4 or 5 bytes) from the data of each stream or BGZF block. Its output ranges from 4.7% smaller (mzIdentML) to 1.2% larger (a 57 MB FASTQ) than 0.3.2's, and is within 0.8% on the other files.
- `fast` in BGZF skips ahead sooner over data that does not compress: up to 8% less CPU time, for files 0.1% to 1.5% larger (XML 1.5%).
- Writing a small stream costs less setup, with the same compressed bytes: 256-byte zlib streams, such as the binary arrays of an mzML file, compress in 42% to 46% less time, 1 KiB streams in 22% to 34% less.
- gzip decoding reads a literal and the literal or length code after it in one table lookup, in blocks where that pays: FASTQ decodes in 15% to 19% less CPU time and mzIdentML in about 22% less; other gzip files stay within 3%. zlib and raw DEFLATE decoding do not use these entries, and BGZF decoding keeps the pairs of literals it has used since 0.3.1.
- Streams of a few hundred bytes decode with fewer input refills: 256-byte streams in about 10% less time.
- Every compressor workspace is 8 bytes larger: `gzip`, `zlib`, and `deflate` `Compressor` 428,632 bytes, `bgzf.BlockEncoder` 428,592, `bgzf.Compressor` 657,552.
- `gzip.Decompressor` is 128 bytes larger, 175,296 bytes; the other decompressors keep their sizes.

## [0.3.2] - 2026-11-23

0.3.2 fixes a crash on crafted BGZF input and adds the CRC-32 and Adler-32 checks to the public API. If you read BGZF files you did not write, move to this release. Decoded and compressed bytes, and every other error, are the same as in 0.3.1.

### Added

- `zipir.Crc32` and `zipir.Adler32`: the CRC-32 and Adler-32 checks the codecs use, with the same kernels chosen for the CPU, for callers that frame or verify their own data. Each has `init`, `update`, and `final`.

### Changed

- `LICENSE` holds only zipir's MIT license. The libdeflate notice moved to a new `NOTICE` file, which now reproduces libdeflate 1.26's copyright lines in full and names both files derived from it; the source package and the release archives ship `NOTICE` beside `LICENSE`.

### Fixed

- `bgzf.Decompressor` reports a block that decodes past 65,536 bytes as `BlockTooLarge` also when the block starts with exactly 65,536 bytes free in its buffer, which a crafted file of earlier blocks can arrange. That case panicked in Debug and ReleaseSafe builds and was undefined behavior in ReleaseFast builds.

## [0.3.1] - 2026-11-23

0.3.1 makes decoding faster, most of all for BGZF and for streams of a few KiB, and makes `even` and `dense` compression do less work for the same result. Every decoded and compressed byte, every error, every workspace size, and the API are the same as in 0.3.0.

### Changed

- BGZF decoding, through `bgzf.Decompressor` and `bgzf.BlockDecoder`, reads two literals per table lookup in blocks large enough to repay building those entries. Blocks that end in long runs, such as BAM files of long reads with constant qualities, gain the most.
- Matches with a distance under 8 near the end of the input are copied a word at a time instead of a byte at a time.
- Building the decoding tables and reading a dynamic block's code lengths take fewer steps, which helps streams of a few KiB, such as the binary arrays of an mzML file.
- A build for the baseline x86-64 CPU, such as the release binaries, also carries the fast decode loop compiled with BMI1 and BMI2 and uses it when the running CPU has them.
- `even` and `dense` compression look for a longer match after a found one with less work, and incompressible data goes through the stored-block path faster. The compressed output is unchanged.

## [0.3.0] - 2026-10-25

0.3.0 rebuilds the DEFLATE decoder on libdeflate's design: an 11-bit literal/length table and an 8-bit distance table with subtables, up to three literals per lookup, and copies a word at a time. Decoded and compressed bytes are the same as in 0.2.1, and a damaged stream fails with the same error, apart from the distance-code rule below. For BGZF readers it adds `tell`, the virtual offset that BAM indexes record, and `decodeBlockInto`, which decodes a block straight into your buffer.

It is a minor version because two changes can reach your code:

- A dynamic block that declares more than 30 distance codes is now `BadHuffman`, as GNU gzip, zlib, zlib-ng, and igzip already treat it. zlib, libdeflate, and zipir never write such a header.
- `zlib.SliceDecoder.decode` and `deflate.SliceDecoder.decode` return `SliceError`, which leaves out three errors a slice cannot raise. A `switch` over the old set must drop those prongs.

Every decompressor's workspace is 3,276 bytes larger for the new tables, and `bgzf.Decompressor` 304 bytes more for `tell`; the compressors are unchanged. The [API reference](https://github.com/eneskemalergin/zipir/wiki/API#workspace-sizes) lists every size.

### Added

- `bgzf.Decompressor.tell()` gives the virtual offset of the next byte a read returns, as htslib's `bgzf_tell` does: between blocks, the start of the next block with data. BAM indexes record these offsets. The decompressor keeps the last 16 decoded blocks with data to answer it, which makes `bgzf.Decompressor` 304 bytes larger, and a call costs the same however many blocks it keeps; a single peek longer than 16 such blocks loses the earlier ones, and `tell` then reports `PositionUnavailable`.
- `bgzf.BlockDecoder.decodeBlockInto()` decodes a block straight into the caller's buffer, without the copy `decodeBlock` makes to keep that buffer untouched on failure; the buffer is unspecified after an error.

### Changed

- Every decoder rejects a dynamic block that declares more than 30 distance codes with `BadHuffman`, as GNU gzip, zlib, zlib-ng, and igzip do; earlier versions accepted it when the extra codes were unused. RFC 1951 lets the header count reach 32, but only 30 distance codes exist.
- `zlib.SliceDecoder.decode` and `deflate.SliceDecoder.decode` return the new `zlib.SliceError` and `deflate.SliceError`: the format's `DecompressError` without `ReadFailed`, `InputBufferTooSmall`, and `PeekTooLarge`, which a slice cannot raise. A `switch` over the old set drops those three prongs.
- Every decompressor's workspace, `zlib.SliceDecoder`, `deflate.SliceDecoder`, and `bgzf.BlockDecoder` are 3,276 bytes larger: the decoding tables use an 11-bit literal/length root and an 8-bit distance root with subtables (`wiki/API.md`, "Workspace sizes").

### Fixed

- `zlib.SliceDecoder.decode` and `deflate.SliceDecoder.decode` accept an empty `input` or `output` slice that points into the other slice, such as `buf[k..k]`; a Debug or ReleaseSafe build asserted on it. An empty slice overlaps nothing. The results are the documented ones: an empty `input` is `Truncated`, and an empty `output` gives 0 for an empty stream and `OutputLimitExceeded` otherwise.

## [0.2.1] - 2026-09-30

0.2.1 makes zipir lighter for the projects that decode many small streams held in memory: a zlib or raw DEFLATE stream can now be decoded straight into your own buffer, and every decompressor's workspace is smaller. It also removes the minimum input reader buffer size (16 bytes, 28 for BGZF) that two dependents had to work around.

### Added

- `zlib.SliceDecoder` and `deflate.SliceDecoder` decode one complete stream held in memory straight into your buffer, with a workspace of tables only (7,704 bytes) and at most about 16.3 KiB of stack. Reading ten mzML files through zmz, they decode as fast as the reader or up to 2% faster, and the process peaks about 250 KiB lower than with the reader.

### Changed

- Every decompressor's workspace is 25,064 bytes smaller (about 172 KB): the decoding tables are sized to the exact worst case, computed with zlib's `enough`. A process's peak memory does not change, because the unused entries were never touched.
- `bgzf.BlockDecoder` is 73,240 bytes instead of 196,608. It still writes `out` only once the block's checks pass.
- At the exact output limit, a damaged length and distance pair reports its damage, such as `BadDistance`, instead of `OutputLimitExceeded`, so the reader and the slice decoder report the same error for the same stream.

### Fixed

- Decompressors and `bgzf.scan` accept an input reader whose buffer has any size; a buffer under 16 bytes (28 for `bgzf.Decompressor`) used to fail with `InputBufferTooSmall`. The error remains only with `trailing_data = .leave`, where the bytes after the stream must stay in the caller's reader.

## [0.2.0] - 2026-09-28

The first public release.

I started zipir because I kept reaching for compression in my other projects and wanted one small Zig package they could share, without a C library in every build. 0.1.2 was that package for gzip, and it stayed private. 0.2.0 is the first version I am comfortable putting in front of other people, and the one my own projects will depend on.

What it is now:

- **The whole DEFLATE family.** gzip, zlib, and raw DEFLATE in both directions, and BGZF, the blocked gzip of bioinformatics, with `.gzi` indexes and seeking. tar archives are read and written through any of them.
- **Plain `std.Io` streams.** Every decompressor is a `std.Io.Reader` and every compressor a `std.Io.Writer`, over a workspace you own. No allocation during codec work, no threads, no dependencies.
- **Small and steady in memory.** In the [benchmark report](https://github.com/eneskemalergin/zipir/blob/v0.2.0/bench/linux-x86-avx2/README.md), zipir's whole process peaks at 0.55 to 0.62 MiB on every path, on small and medium files alike.
- **Ready to depend on.** A source package for `zig fetch` and binaries for Linux and macOS on x86-64 and ARM64 come with every release, tested on all four systems, with a [wiki](https://github.com/eneskemalergin/zipir/wiki) for the command line and the library.

Coming from 0.1.2, the API changed: decoding and encoding moved to readers and writers, and the `level` option with `balanced` became the `preset` option with `even`. The sections below list every change and its replacement.

A few things this release does not do: Windows is not supported, the accelerated kernels are x86-64 first, and tar archives can be listed, tested, and created but not extracted.

### Added

- zlib compression, with the header `78 01`, `78 5E`, or `78 DA` by preset.
- Raw DEFLATE compression and decompression (`zipir.deflate`).
- BGZF (`zipir.bgzf`): a decompressor that makes a block readable only after its size fields, CRC-32, and ISIZE pass, caps every block at 64 KiB, and seeks by virtual offset (`seek`) or by uncompressed offset through `.gzi` entries (`seekUncompressed`); a compressor that cuts blocks at text lines exactly as `bgzip` 1.24 does, or at full size; `.gzi` indexes written while compressing or from a scan (`IndexBuilder`, `writeIndex`, `IndexReader`); and block-level `scan`, `BlockDecoder`, `BlockSplitter`, and `BlockEncoder`.
- tar (`zipir.tar`): `Reader(Visitor)`, a writer that calls a visitor per entry, and `Writer(Source)`, a reader of the archive it builds, for ustar, pax, and GNU archives. They join any format through `std.Io`, so a `.tar.gz` is one pump each way.
- The command: `--format gzip|zlib|deflate|bgzf` for `compress`, and `--format auto`, the new default, for `decompress` and `test`, which detects gzip, BGZF, and zlib; `bgzf index`; `tar list`, `tar test`, and `tar create`; and `--binary` for full-size BGZF blocks.
- The PCLMUL CRC-32 and AVX2 Adler-32 kernels are chosen at run time, so a `-Dcpu=baseline` build keeps them; ARM64 builds use the ARMv8 CRC instruction when the target CPU has it.
- gzip's `max_header_bytes` option (1 MiB by default, `HeaderTooLong`) bounds the optional header fields of each member.
- A source package for dependents (`zig build source`, published with each release), release binaries for Linux and macOS on x86-64 and ARM64, CI on all four, the wiki, and the MIT license.

### Changed

- Decompressors are `std.Io.Reader`s. `Decompressor.decompress(reader, writer, options)` is replaced by `init(input, options)` and the `reader` field; a failed read is `ReadFailed`, with the reason in `err`. `Error` is renamed `DecompressError` and `Options` `DecompressOptions`; `WriteFailed` leaves the decode errors, since output goes to your own writer.
- Compressors are `std.Io.Writer`s. `Compressor.compress(reader, writer, options)` is replaced by `init(output, options)`, the `writer` field, and `finish()`. The output does not depend on the write sizes, and `writer.flush()` is a full flush.
- The presets are `fast`, `even`, and `dense` (`zipir.Preset`, option field `preset`), in place of `level` with `balanced`. The command takes `--fast`, `--even` (the default), and `--dense`; `--level 1|5|9` still works.
- Compressed bytes differ from 0.1.2: every preset searches and codes differently. Output still decodes to exactly the input, and within one version the same input and preset give the same bytes on every CPU and build.
- `-Dkernel-backend=dispatch|portable` replaces `-Dadler-backend=dispatch|scalar` and covers every kernel.
- The switch to the writer interface costs gzip, zlib, and raw DEFLATE compression a few percent of speed, measured against the commit just before it, and 28 KiB of memory for the room that lets any contiguous write of up to 32 KiB fit.

### Fixed

- The command no longer reads out of bounds when started with an empty argument vector (possible through `execve`); it prints the version instead.

## [0.1.2] - 2026-09-21

The first version under the name zipir (it began as z-flate). It was tagged but never published as a release.

### Added

- gzip compression with three levels, `fast`, `balanced` (the default), and `dense`, and `--level 1|5|9` on the command line.
- Streaming gzip decompression with header checks, CRC-32, ISIZE, concatenated members, and an output limit.
- Streaming zlib decompression with RFC 1950 header checks, Adler-32 (an AVX2 kernel when the CPU has it), a trailing-data policy, and an output limit.
- The `zipir compress`, `decompress`, and `test` commands for gzip.

[Unreleased]: https://github.com/eneskemalergin/zipir/compare/v0.5.3...HEAD
[0.5.3]: https://github.com/eneskemalergin/zipir/compare/v0.5.2...v0.5.3
[0.5.2]: https://github.com/eneskemalergin/zipir/compare/v0.5.1...v0.5.2
[0.5.1]: https://github.com/eneskemalergin/zipir/compare/v0.5.0...v0.5.1
[0.5.0]: https://github.com/eneskemalergin/zipir/compare/v0.4.0...v0.5.0
[0.4.0]: https://github.com/eneskemalergin/zipir/compare/v0.3.2...v0.4.0
[0.3.2]: https://github.com/eneskemalergin/zipir/compare/v0.3.1...v0.3.2
[0.3.1]: https://github.com/eneskemalergin/zipir/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/eneskemalergin/zipir/compare/v0.2.1...v0.3.0
[0.2.1]: https://github.com/eneskemalergin/zipir/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/eneskemalergin/zipir/compare/v0.1.2...v0.2.0
[0.1.2]: https://github.com/eneskemalergin/zipir/tree/v0.1.2
