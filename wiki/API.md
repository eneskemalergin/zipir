# API reference

Everything below is reached through `@import("zipir")`. The [library guide](Library-Guide) shows the calls in use.

## Package root

- `gzip`, `zlib`, `deflate`, `zstd`, `lz4`, `snappy`, `bgzf`, `tar`: the format namespaces below.
- `Format`: `enum { gzip, zlib, deflate, zstd, lz4, snappy }`.
- `Decompressor(format)`, `Compressor(format)`: the namespace's `Decompressor` or `Compressor` for a comptime `Format`.
- `detect(reader: *std.Io.Reader) error{ReadFailed}!?Format`: the format that the next bytes of `reader` announce, or null. It consumes nothing and asks the input for no more than it needs, so the decoder can be given the same reader. Raw DEFLATE has no signature and is never named, and BGZF is `gzip`. The reader needs a buffer of 4 bytes or more: with 2 or 3, only gzip and zlib are named, and with less nothing is. zstd and LZ4 share their skippable frames, so `detect` looks behind those that fit the reader's buffer; when no frame of either format follows there, it names `zstd`.
- `Preset`: `enum { fast = 1, even = 5, dense = 9 }`. The tag values are the command's `--level 1|5|9` spellings; [Presets](Presets) says what each preset means.
- `Crc32`, `Adler32`: gzip's CRC-32 and zlib's Adler-32, the same checks the codecs run, with the fastest kernel for the CPU ([Platforms and acceleration](Platforms-and-Acceleration#cpu-kernels)). `init()`, `update(self, bytes)` any number of times, then `final(self) u32`; `hash(bytes) u32` does all three for one buffer. Empty input gives `0` for `Crc32` and `1` for `Adler32`.
- `version`: a `std.SemanticVersion`.

## The shared shape

Each of `zipir.gzip`, `zipir.zlib`, `zipir.deflate`, `zipir.zstd`, `zipir.lz4`, and `zipir.snappy` declares the names below. Where zstd, LZ4, and Snappy differ, their own sections say so.

- `Decompressor`: `init(self, input: *std.Io.Reader, options: DecompressOptions) void`; fields `reader: std.Io.Reader` (the decoded bytes) and `err: ?DecompressError` (the reason for a `ReadFailed`).
- `DecompressOptions`: `max_output_bytes: u64 = maxInt(u64)`, `trailing_data: enum { reject, leave } = .reject`; gzip adds `max_header_bytes: u64 = 1 << 20`.
- `DecompressError`: the errors of the format, plus `InputBufferTooSmall` (`trailing_data = .leave` with an input reader whose buffer is under 16 bytes, 28 for BGZF, 8 for zstd, 4 for LZ4) and `PeekTooLarge` (a peek larger than the decoded-byte buffer can hold, after which the reader is done). A line longer than that buffer can hold is no such error: `takeDelimiter` and its relatives return `error.StreamTooLong`, as with every `std.Io.Reader`, no byte is lost, and the next read goes on at the start of the line. A line of up to 64 KiB always fits.
- `Compressor`: `init(self, output: *std.Io.Writer, options: CompressOptions) CompressError!void`; field `writer: std.Io.Writer`; `finish(self) CompressError!u64` returns the number of plain bytes. `writer.flush()` makes everything written so far decodable and hands it to `output`, which the caller flushes itself.
- `CompressOptions`: `preset: Preset = .even`.
- `CompressError`: `std.Io.Writer.Error`.
- `compressBound(len: usize) usize`: the most bytes a stream of `len` plain bytes takes, at every preset and whatever the write sizes, as long as `writer.flush()` is not used. For gzip, zlib, and raw DEFLATE it is `len`, 5 bytes for each 32 KiB begun, and the header and trailer (18 bytes for gzip, 6 for zlib). It also works at compile time, and it stops at the largest `usize` instead of wrapping.
- `SliceEncoder`: `encode(self, input: []const u8, output: []u8, options: CompressOptions) error{OutputTooSmall}!usize` writes `input` as one stream into `output` and returns its length. The bytes are the ones `Compressor` writes; a zstd frame records its size, as after `pledge`. An output of `compressBound(input.len)` bytes is always large enough, and a shorter one works when the stream fits. `output` past the returned length, and all of it after an error, is unspecified, and the two slices must not overlap. The workspace is as large as the format's `Compressor`, needs no `init`, and keeps nothing between calls.
- `SliceDecoder`: decodes a complete stream held in memory, below.

Every decoder of the DEFLATE family can fail with `Truncated`, `BadHuffman`, `BadSymbol`, `BadDistance`, `BadStored`, `BadBlock`, `OutputLimitExceeded`, or the input's `ReadFailed`, and with `TrailingData` under `.reject`. The formats add:

- gzip: `BadHeader`, `UnsupportedMethod`, `ReservedFlag`, `HeaderCrcMismatch`, `HeaderTooLong`, `IsizeMismatch`, `CrcMismatch`.
- zlib: `BadHeader`, `UnsupportedMethod`, `WindowTooLarge`, `DictionaryUnsupported`, `BadAdler`.
- deflate: nothing more; raw DEFLATE has no header or check.

## Slice decoding: gzip, zlib, and deflate

`zipir.gzip`, `zipir.zlib`, and `zipir.deflate` also declare `SliceDecoder`, for a complete stream held in memory:

- `decode(self, input: []const u8, output: []u8) SliceError!usize` decodes the stream in `input` into `output` and returns the decoded length. For gzip that is every member, one after another, each with its CRC-32 and size checked. `OutputLimitExceeded` means the stream needs more room than `output`; bytes after the stream are `TrailingData`, and for gzip that is what does not start another member. `output` past the returned length, and all of it after an error, is unspecified. `input` and `output` must not overlap.
- `SliceError` is the format's `DecompressError` without `ReadFailed`, `InputBufferTooSmall`, and `PeekTooLarge`, which a slice cannot raise, and for gzip without `HeaderTooLong`: a header can be as long as the slice.
- The workspace holds only tables (10,980 bytes), needs no `init`, keeps nothing between calls, and may be moved or copied between them. An output under 16 KiB is decoded into a stack buffer and copied, so a call uses about 21 KB of stack.

## bgzf

- `Decompressor`, `DecompressOptions`, `DecompressError`: as above. `DecompressOptions` has `max_output_bytes`, `trailing_data`, and `require_eof_marker: bool = false`. The decompressor also has `seek(self, source: *std.Io.File.Reader, offset: VirtualOffset)` and `seekUncompressed(self, source: *std.Io.File.Reader, entries: []const IndexEntry, uoffset: u64)`, and its `framing.blocks` and `framing.eof_marker` tell what was read. `source` is the file reader that `init` got. A seek starts the decompressor again at the new place, so `max_output_bytes` counts from there, and it fails with `BadVirtualOffset` when no block starts at the offset or the block ends before it, with the error of the block it lands in, or with the file's `ReadFailed`.
- `tell(self) error{PositionUnavailable}!VirtualOffset` gives the virtual offset of the next byte a read returns, counted from the input position at `init` or the last seek; between blocks it is the start of the next block with data if that is decoded already, and otherwise of the block that follows, which can be an empty one or the EOF marker. A seek to either gives the same bytes. htslib's `bgzf_tell` always names the block that follows, so the two can differ where an empty block sits between data blocks. A call decodes nothing; it looks up the block in a list of at most 16. The decompressor remembers the last 16 decoded blocks with data, so `PositionUnavailable` means one peek held more than 16 such blocks. One peek holds at most 163,840 bytes, so it takes 17 data blocks in a row with less than that between them, such as a run of tiny blocks.
- `DecompressError` adds to gzip's: `NotBgzf`, `BadBlockSize`, `BlockSizeMismatch`, `BlockTooLarge`, `MissingEofMarker`, `BadVirtualOffset`, `BadIndex`.
- `Compressor`: `init(self, output, options) std.Io.Writer.Error!void`, `writer`, `err: ?CompressError`, `finish(self) std.Io.Writer.Error!Totals`.
- `CompressOptions`: `preset: Preset = .even`, `split: Split = .fill`, `index: ?*IndexBuilder = null`, which `init` empties. `CompressError`: `error{ WriteFailed, IndexFull }`. `Totals`: `uncompressed: u64`, `compressed: u64`.
- `Split`: `enum { fill, lines }`. `.lines` gives the block boundaries of `bgzip` 1.24 on text.
- `compressBound(len: usize) usize`: as above, for a whole file with its EOF marker and either `split`.
- `VirtualOffset`: `packed struct(u64) { uoffset: u16, coffset: u48 }`.
- `scan(reader, options: ScanOptions) Scanner`; `Scanner.next() DecompressError!?Block`; `Block`: `coffset: u64`, `size: u32`, `data_size: u32`; `ScanOptions`: `trailing_data`, `require_eof_marker`. The scanner reads block headers and trailers without decoding.
- `blockSize(head: []const u8) error{NotBgzf}!?u32`: the size of the block that starts with `head`, or null while `head` is too short to tell. 18 bytes are enough when BGZF's own field comes first, as `bgzip` and htslib write it. `NotBgzf` for any other gzip member.
- `BlockDecoder`: `decodeBlock(self, block: []const u8, out: *[MAX_BLOCK]u8) DecompressError!usize` decodes one whole block and writes `out` only once the block's checks pass. `decodeBlockInto(self, block, out)` decodes the same block straight into `out`, without the copy, and leaves `out` unspecified after an error. `block` and `out` must not overlap there.
- `BlockSplitter`: `init(split)`, `next(self, available: []const u8, at_end: bool) ?usize` returns the length of the next block, never 0, or null while `available` is shorter than `BLOCK_INPUT` for `.fill` or `LOOKAHEAD` for `.lines` and `at_end` is false; `LOOKAHEAD`.
- `BlockEncoder`: `compressBlock(self, input: []const u8, out: *[MAX_BLOCK]u8, preset) error{BlockTooLarge}!usize` encodes at most `BLOCK_INPUT` bytes of input as one block; more is `BlockTooLarge`.
- `IndexEntry`: `coffset: u64`, `uoffset: u64`. `IndexBuilder`: `init(entries: []IndexEntry)`, `add(self, coffset, data_size) error{IndexFull}!void`, `slice(self)`. `writeIndex(writer, entries)`. `IndexReader`: `init(reader, file_size) DecompressError!IndexReader`, where `file_size` is the size of the BGZF file, not of the index, and `next(self) DecompressError!?IndexEntry`.
- Constants: `MAX_BLOCK = 65536`, `BLOCK_INPUT = 65280`, `EOF_MARKER` (the 28-byte empty block).

## zstd

`zipir.zstd` has the shared shape, with these differences and additions:

- `Decompressor` reads every frame of the input in turn and skips skippable frames. Its window cap is 8 MiB: a frame that declares a larger window is `WindowTooLarge`. The workspace holds the cap plus four blocks, and a frame touches only its own window plus two blocks of it, or three when you peek far ahead, so the cap costs address space, not memory, until a frame needs it. `SliceDecoder` takes windows of up to 2 GiB.
- `DecompressError` adds `InputBufferTooSmall` (`trailing_data = .leave` with an input reader whose buffer is under 8 bytes) and `PeekTooLarge` (a peek over 128 KiB for which the buffer has no room).
- `SliceDecoder.decode(self, input, output) SliceError!usize` decodes every frame in `input` into `output`, which is also the history, so it takes frames of any window up to 2 GiB, the most that libzstd takes. Its workspace is tables only (26,624 bytes), needs no `init`, and may be reused after any result; `SliceError` is `DecompressError` without `ReadFailed`, `InputBufferTooSmall`, and `PeekTooLarge`.
- `Compressor` writes one frame. `writer.flush()` ends the current block, without restarting the history; `finish` writes the last block and the content checksum. Apart from where `flush` falls, the frame depends only on the bytes and the preset, not on the write sizes, and a contiguous request of up to 32 KiB (`writableSlice`, `writeInt`, `print`) always fits. A larger one fits while the current block still has that much room, or when the block is full, which ends it, so a frame finished right after such a request holds one more, empty block. Otherwise it is `WriteFailed`, because ending the block early would make the frame depend on the write sizes, and the compressor goes on as if nothing had been asked. `writeAll` takes any length. Input of at most one block (128 KiB) is written as a single-segment frame with its content size, unless `flush` comes before `finish`. For longer input, call `pledge(size: u64) void` after `init` and before writing: the frame header then records `size`, as a single segment when it fits the preset's window and beside the window otherwise, so a reader such as `SliceDecoder` can size its output from the header. Writing more than `size` or finishing with less is `WriteFailed`, and the compressor is closed. The presets use windows of 512 KiB (`fast`) and 2 MiB (`even` and `dense`). `even` and `dense` write a block as several where its content changes, so a frame can hold more blocks than its size divided by 128 KiB. Each open compressor holds its own workspace of 5,013,952 bytes, so a program that writes many small arrays should finish one and call `init` again for the next rather than keep one compressor per array: a reused compressor writes the same frame as a fresh one.
- Errors: `Truncated`, `BadHeader`, `WindowTooLarge`, `DictionaryUnsupported` (a nonzero dictionary ID), `BadBlock`, `BadLiterals`, `BadHuffman`, `BadSequences`, `BadOffset`, `ContentSizeMismatch`, `ChecksumMismatch`, `TrailingData`, `OutputLimitExceeded`. A block's damage is reported before an output limit it also passes.

## lz4

`zipir.lz4` has the shared shape for the LZ4 frame format, with these differences and additions:

- `Decompressor` reads every frame of the input in turn and skips skippable frames. Its workspace holds the last 64 KiB of output and room behind them, whatever the size of the blocks. A `peek` or `fill` of up to 64 KiB always fits.
- `SliceDecoder.decode(self, input, output)` decodes every frame in `input` into `output`, which is also the history. It needs no workspace of its own.
- `Compressor` writes one frame in blocks of 64 KiB, with a check of the content unless `CompressOptions.checksum` is false (`checksum: bool = true`). Apart from where `flush` falls, the frame depends only on the bytes and the options, not on the write sizes. A contiguous request of up to 32 KiB (`writableSlice`, `writeInt`, `print`) always fits.
- `compressBound` is `len`, 4 bytes for each 64 KiB begun, and 15 bytes.
- Errors: `Truncated`, `BadHeader`, `DictionaryUnsupported`, `BadBlock`, `BadOffset`, `ChecksumMismatch`, `ContentSizeMismatch`, `TrailingData`, `OutputLimitExceeded`.
- `BlockDecoder`: `decodeBlock(self, block: []const u8, output: []u8) BlockError!usize` decodes one bare block, which has neither a length nor a check, and returns the decoded length. `BlockError`: `Truncated`, `BadOffset`, `OutputLimitExceeded`.
- `BlockEncoder`: `compressBlock(self, input: []const u8, output: []u8, preset: Preset) error{OutputTooSmall}!usize` writes `input` as one bare block. `output` must hold `blockBound(input.len)` bytes, or the call is `OutputTooSmall`, also where the block itself would fit.
- `blockBound(len: usize) usize`: the room `compressBlock` needs for `len` plain bytes.

## snappy

`zipir.snappy` has the shared shape for Snappy's framing format, with these differences and additions:

- `Decompressor` gives out whole chunks only, each after its check has passed. A `peek` or `fill` of up to 64 KiB always fits. `trailing_data` has no effect, because the format has no end mark: bytes after a stream can only be another chunk. Input of no bytes is a stream without data.
- `SliceDecoder.decode(self, input, output)` decodes every chunk in `input` into `output`. It needs no workspace of its own.
- `Compressor` writes the identifier at `init` and a chunk after every 64 KiB and at `flush`. Apart from where `flush` falls, the stream depends only on the bytes and the preset, not on the write sizes. A contiguous request of up to 32 KiB always fits.
- `compressBound` is `len`, 8 bytes for each 64 KiB begun, and 10 bytes.
- Errors: `Truncated`, `BadHeader`, `BadBlock`, `BadOffset`, `ChecksumMismatch`, `OutputLimitExceeded`, and never `TrailingData` or `InputBufferTooSmall`.
- `decodedSize(block: []const u8) error{ Truncated, BadHeader }!usize`: the decoded length that a bare block declares at its start, up to 4 GiB. Nothing else of the block is looked at, so compare it with the size the container gives before you allocate that much.
- `BlockDecoder`: `decodeBlock(self, block: []const u8, output: []u8) BlockError!usize` decodes one bare block, which has no check, and returns the decoded length. `BlockError`: `Truncated`, `BadHeader`, `BadOffset`, `ContentSizeMismatch`, `TrailingData`, `OutputLimitExceeded`.
- `BlockEncoder`: `compressBlock(self, input: []const u8, output: []u8, preset: Preset) error{OutputTooSmall}!usize` writes `input` as one bare block. `output` must hold `blockBound(input.len)` bytes, or the call is `OutputTooSmall`, also where the block itself would fit.
- `blockBound(len: usize) usize`: the room `compressBlock` needs for `len` plain bytes. A block holds less than 4 GiB, so from there on it is the largest `usize`, and the call is `OutputTooSmall`.

## Workspace sizes

Every workspace has a fixed size, checked at compile time, on the supported 64-bit targets. It does not grow with input, output, header fields, or block count. Allocate it once and reuse it.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/workspaces-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="assets/workspaces-light.png">
    <img alt="Bar chart of the zipir workspace sizes on a log scale, from 10,980 bytes for the gzip, zlib and deflate SliceDecoder to 8,939,904 bytes for zstd.Decompressor." src="assets/workspaces-light.png">
  </picture>
</p>
<p align="center"><sub><b>Figure 1.</b> Each bar is one workspace's fixed size, on a log scale. The zstd reader and writer hold a window of megabytes, the DEFLATE family a 32 KiB window, its tables and a buffer of decoded bytes, LZ4 and Snappy at most 64 KiB of history or one chunk, and the slice decoders tables only.</sub></p>

| Workspace                                   |      Bytes |
| ------------------------------------------- | ---------: |
| `gzip.Decompressor`                         |    175,296 |
| `zlib.Decompressor`                         |    175,288 |
| `deflate.Decompressor`                      |    175,280 |
| `bgzf.Decompressor`                         |    175,640 |
| `gzip`, `zlib`, and `deflate` `SliceDecoder` |     10,980 |
| `bgzf.BlockDecoder`                         |     76,516 |
| `gzip` and `zlib` `Compressor`              |    428,624 |
| `deflate.Compressor`                        |    428,616 |
| `bgzf.BlockEncoder`                         |    428,584 |
| `bgzf.Compressor`                           |    657,544 |
| `zstd.Decompressor`                         |  8,939,904 |
| `zstd.SliceDecoder`                         |     26,624 |
| `zstd.Compressor`                           |  5,013,952 |
| `lz4.Decompressor`                          |    174,432 |
| `lz4.Compressor`                            |    427,072 |
| `lz4.BlockEncoder`                          |    262,784 |
| `snappy.Decompressor`                       |    146,240 |
| `snappy.Compressor`                         |    427,776 |
| `snappy.BlockEncoder`                       |    262,784 |

- A `SliceEncoder` is as large as the `Compressor` of its format. The `SliceDecoder` and `BlockDecoder` of `lz4` and `snappy` hold nothing.
- No call uses more than 27 KB of stack in a release build on x86-64. The zstd `Compressor` takes that much, the DEFLATE and BGZF compressors up to 26 KB, `dense` in LZ4 and Snappy 24 KB, the gzip, zlib, and deflate `SliceDecoder` about 21 KB, and every other decoder less than 7 KB.
- A zstd workspace is touched only as far as a frame or preset needs: a frame's window plus two or three blocks for `zstd.Decompressor`, and one preset's window, block, and tables for `zstd.Compressor`.
- A release that changes one of these sizes says so in the changelog.

## tar

- `Entry`: `name`, `link_name`, `kind: Kind`, `size: u64`, `mode: u32`, `mtime: i64`. `Kind`: `file`, `directory`, `symlink`, `hardlink`, `char_device`, `block_device`, `fifo`, `other`.
- `Reader(Visitor)`: `init(visitor: *Visitor, names: Names)`; field `writer: std.Io.Writer`; `finish(self) ReadError!Summary`. `Names`: the caller's `name` and `link` buffers; an entry whose name or target they cannot hold is `NameTooLong`, and `MAX_NAME` bytes hold every one that a `Writer` makes. `Summary`: `entries: u64`, `end_marker: bool`. `Action`: `read`, `skip`.
- `Writer(Source)`: `init(source: *Source, buffer: []u8, options: WriterOptions)`; field `reader: std.Io.Reader`; `finish(self) CreateError!u64` returns the number of entries once the whole archive has been read, and before that `Truncated` or the reason why it cannot be. `WriterOptions`: `mtime: i64 = 0`.
- `isHeader(block: *const [512]u8) bool`: a block that is not all zeros and has a valid checksum.
- `MAX_NAME = 4095`: the longest name and link target that a `Writer` takes.
- `Error`: `BadHeaderChecksum`, `BadNumber`, `BadPax`, `NameTooLong`, `UnsupportedEntry`, `Truncated`. `WriteError`: `NameTooLong`, `UnsupportedEntry`, `SourceTooShort`, `Truncated`. `CreateError` adds the errors of `Source.next` and `ReadFailed`.
