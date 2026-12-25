# Library guide

Every zipir decompressor is a `std.Io.Reader` over any input reader, and every compressor a `std.Io.Writer` into any output writer, so zipir fits between whatever reader and writer a Zig program already has. The module is named `zipir`. You own each workspace, set it up in place with `init`, and reuse it; zipir allocates nothing and starts no threads.

## Add zipir as a dependency

Fetch the release's source package into your project. It holds the build files, the source, the tests, the README, and the license and notices:

<!-- run: skip fetches from the network into the project's build.zig.zon -->
```console
$ zig fetch --save=zipir https://github.com/eneskemalergin/zipir/releases/download/v0.5.3/zipir-0.5.3-source.tar.gz
```

Zig records the package and its hash in your `build.zig.zon`. Fetch the archive, never a live checkout or `.`: a fetch copies what it is given into Zig's package cache.

In your `build.zig`, with its existing `b`, `target`, `optimize`, and `exe`:

```zig
const zipir = b.dependency("zipir", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zipir", zipir.module("zipir"));
```

Your code can now `@import("zipir")`. Importing the module builds neither zipir's command nor its tests. To force every CPU kernel onto its portable path, pass `.@"kernel-backend" = .portable` beside `.target`; [Platforms and acceleration](Platforms-and-Acceleration) explains when that helps.

To build against a local checkout without editing `build.zig.zon`, run `zig build --fork=../zipir`: wherever your dependency tree names zipir (matched by package name and fingerprint, whatever the version), Zig uses the checkout, and it fetches nothing for it.

## Workspaces

A workspace is large, from 11 KB for a slice decoder to 8.9 MB for a zstd decompressor, so allocate it once and reuse it; the [API reference](API#workspace-sizes) has each size. A zstd workspace is touched only as far as a frame or preset needs, so the part a stream does not use costs address space, not memory.

`init` sets a workspace up in place and resets it, also after an error. The reader or writer lives inside it, so the workspace must not move while it is in use. Slice and block encoders and decoders have no `init`: `create` is enough.

## Which type to use

What decides is where the compressed bytes are and how much of them a call sees:

```mermaid
flowchart LR
    q1[where are the<br/>compressed bytes?] -- "a file or a pipe" --> q2[read in order,<br/>or jump?]
    q2 -- "in order" --> dec([format.Decompressor])
    q2 -- "jump, a BGZF file" --> seek([bgzf.Decompressor<br/>with seek])
    q1 -- "whole, in memory" --> q3[which format?]
    q3 -- "any format<br/>but BGZF" --> slice([format.SliceDecoder])
    q3 -- "one BGZF block" --> block([bgzf.BlockDecoder])
    q3 -- "a whole<br/>BGZF file" --> fixed([bgzf.Decompressor<br/>over a fixed reader])
    classDef ok fill:#116329,stroke:#4ac26b,color:#ffffff
    class dec,seek,slice,block,fixed ok
    linkStyle default stroke:#8b949e
```

<p align="center"><sub><b>Figure 1.</b> Reading; <code>format</code> stands for <code>gzip</code>, <code>zlib</code>, <code>deflate</code>, <code>zstd</code>, <code>lz4</code>, <code>snappy</code> or <code>bgzf</code>. A slice decoder needs the whole stream and a buffer for all of its output, and in return keeps only tables (11 KB, 27 KB for zstd, nothing for LZ4 and Snappy). A whole BGZF file has no slice decoder of its own; its reader runs over a fixed reader just as well.</sub></p>

Writing has one type per format, `format.Compressor`, plus `bgzf.BlockEncoder` for BGZF blocks you cut and place yourself ([BGZF, indexes, and seeking](#bgzf-indexes-and-seeking)).

## Read a stream

```zig
const zipir = @import("zipir");

// Decoded bytes, borrowed a chunk at a time.
const decoder = try allocator.create(zipir.gzip.Decompressor);
defer allocator.destroy(decoder);
decoder.init(&file_reader.interface, .{});
while (decoder.reader.peekGreedy(1)) |chunk| {
    use(chunk);
    decoder.reader.toss(chunk.len);
} else |err| switch (err) {
    error.EndOfStream => {},
    error.ReadFailed => return decoder.err.?, // CrcMismatch, Truncated, ..., or the input's ReadFailed
}
```

A borrowed chunk is a view of the decompressor's own buffer, so this loop copies no decoded byte; the chunk stays valid until the next call on `decoder.reader`. Reading into a buffer of your own (`readSliceShort`, `readSliceAll`) copies each byte once more, and a record that spans two chunks can be taken whole, still borrowed, with `takeDelimiterInclusive` or `take(n)`, as long as it is at most 128 KiB (64 KiB for BGZF, LZ4, and Snappy): a peek of that size always fits. The same loop reads a connection that stays open: it gets everything the sender has flushed before it waits for more. A file that is still being written gives everything flushed so far as well, and then ends in `Truncated`.

A failed read is always `error.ReadFailed`; `decoder.err` then holds the reason, such as `CrcMismatch`, `Truncated`, `TrailingData`, or the input reader's own `ReadFailed`. Bytes read before that error came before the failed check, so treat them as unverified until the end of the stream ([when decoded bytes become readable](Formats-and-Limits#when-decoded-bytes-become-readable)). To decode a whole stream into a writer, use one pump: `decoder.reader.streamRemaining(writer)`. The input reader's buffer can be any size, except that `trailing_data = .leave` needs 16 bytes (28 for BGZF, 8 for zstd, 4 for LZ4) to leave the following bytes in it.

Options bound what untrusted input can cost:

- `max_output_bytes` fails the stream with `OutputLimitExceeded` once decoded output would pass it.
- `trailing_data = .leave` stops at the end of the stream and leaves any following bytes in the input reader; the default, `.reject`, fails with `TrailingData`.
- gzip's `max_header_bytes` (1 MiB by default) bounds each member's optional header fields.
- Give the input reader a buffer of 4 KiB or more. Without one, every format but zstd and Snappy reads a file a few bytes at a time, one system call each.

## Write a stream

```zig
// Plain bytes in, one gzip member out; the output does not depend on the write sizes.
const encoder = try allocator.create(zipir.gzip.Compressor);
defer allocator.destroy(encoder);
try encoder.init(&out.interface, .{ .preset = .even }); // .fast, .even, or .dense
try encoder.writer.writeAll(record);
_ = try encoder.finish();
try out.interface.flush();
```

`finish` writes the final block and the trailer and returns the number of plain bytes; the writer then fails until the next `init`. `encoder.writer.flush()` is a full flush: everything written so far can be decoded, and the next bytes start a new history. Neither flushes your output writer; flush it yourself. Give that writer a buffer of 4 KiB or more: gzip, zlib, and raw DEFLATE hand over their bytes a few at a time. A contiguous request of up to 32 KiB (`writableSlice`, `writeInt`, `print`) always fits. `finish` alone is enough at the end: a `flush` just before it makes a small stream much slower to write, zstd and LZ4 most of all, because the compressor then has to expect more.

A decoder that keeps its history in the buffer of the writer it writes to needs memory of its own here. `std.compress.flate.Decompress` does so when it is given no window, and then stops with `WriteFailed` after 64 to 160 KiB; give it a buffer of `std.compress.flate.max_window_len` bytes.

To compress a slice into memory of your own, use `SliceEncoder`. With `compressBound` bytes of room it cannot run out, because no stream of that many plain bytes takes more, at any preset:

```zig
// A page compressed straight into a buffer that is always large enough.
const encoder = try allocator.create(zipir.gzip.SliceEncoder);
defer allocator.destroy(encoder);
const room = try allocator.alloc(u8, zipir.gzip.compressBound(page.len));
defer allocator.free(room);
const compressed = room[0..try encoder.encode(page, room, .{ .preset = .fast })];
```

In a smaller buffer, `encode` fails with `OutputTooSmall` when the stream does not fit. Every format has both, and the bound stays close to the input: 23 bytes over it for a gzip stream of up to 32 KiB, and 5 more for each further 32 KiB. It does not cover `flush()`, which adds a few bytes each time.

## zlib and raw DEFLATE

`zipir.gzip`, `zipir.zlib`, `zipir.deflate`, `zipir.zstd`, `zipir.lz4`, and `zipir.snappy` have the same `Decompressor`, `DecompressOptions`, `DecompressError`, `Compressor`, `CompressOptions`, `CompressError`, `SliceDecoder`, and `SliceEncoder`, so all of them read and write exactly as above; `zipir.bgzf` has the same names with options and results of its own ([BGZF, indexes, and seeking](#bgzf-indexes-and-seeking)). `zipir.Decompressor(.zlib)` and `zipir.Compressor(.zlib)` name the same types when the format is a comptime value. When only the data knows its format, `zipir.detect` looks at the next bytes of a reader with a buffer, and consumes none of them:

```zig
// Any format that announces itself, read through one function.
const format = try zipir.detect(&file.interface) orelse return error.UnknownFormat;
switch (format) {
    inline else => |known| {
        const decoder = try allocator.create(zipir.Decompressor(known));
        defer allocator.destroy(decoder);
        decoder.init(&file.interface, .{});
        _ = try decoder.reader.streamRemaining(out);
    },
}
```

For many independent streams already in memory, such as the pages of a columnar file or the binary arrays of an mzML file, `SliceDecoder` decodes one complete gzip, zlib, or raw DEFLATE stream straight into a buffer you own, with an 11 KB workspace and about 21 KB of stack:

```zig
// One whole zlib stream in memory, decoded into a buffer of the size you expect.
const slicer = try allocator.create(zipir.zlib.SliceDecoder);
defer allocator.destroy(slicer);
const n = try slicer.decode(compressed, values);
if (n != values.len) return error.ShortArray;
```

For zlib, `decode` checks the header and the Adler-32. For gzip it decodes every member, one after another, and checks each one's CRC-32 and size. In every format it rejects bytes after the stream, and `OutputLimitExceeded` means the stream needs more room than the buffer. Bytes of the buffer past the returned length are unspecified. Use the `Decompressor` reader for files and pipes, `SliceDecoder` for streams held whole in memory, and `bgzf.BlockDecoder` for single BGZF blocks.

## zstd

`zipir.zstd` reads and writes zstd frames (RFC 8878) through the same reader and writer as above. Its reader takes frames whose window is at most 8 MiB, which covers every level of the `zstd` command up to 19 without `--long`; [Formats and limits](Formats-and-Limits#zstd) has what it checks and rejects.

The `Compressor` writes one frame with a content checksum; input of up to 128 KiB is written as a single frame segment that records its size, unless `flush` comes before `finish`. Unlike the DEFLATE compressors, `encoder.writer.flush()` ends the current block without restarting the history.

For frames held whole in memory, `zstd.SliceDecoder` decodes every frame of a slice into a buffer you own. The buffer is also the history, so it takes frames of any window up to 2 GiB:

```zig
// Every frame of a zstd stream in memory, decoded into a buffer of the size you expect.
var slicer: zipir.zstd.SliceDecoder = .{};
const n = try slicer.decode(compressed, values);
if (n != values.len) return error.ShortArray;
```

## LZ4 and Snappy

`zipir.lz4` reads and writes LZ4 frames, and `zipir.snappy` Snappy's framing format, through the same readers and writers as above. Both choose speed over size, and both have a second, bare form that other formats store inside their own files: a block without a header or a check, whose place and size the container knows. `BlockEncoder` and `BlockDecoder` write and read those in memory:

```zig
// One Parquet page: a bare Snappy block that begins with its decoded length.
const size = try zipir.snappy.decodedSize(block);
if (size != header.uncompressed_page_size) return error.CorruptPage;
const page = try allocator.alloc(u8, size);
defer allocator.free(page);
const decoder: zipir.snappy.BlockDecoder = .{};
_ = try decoder.decodeBlock(block, page);
```

A bare LZ4 block does not even hold its length, so the caller has to know how much room it needs. Nothing checks the content of either, so a damaged block can decode to wrong bytes. A program that writes its own files should use the frame formats, or a check of its own.

## BGZF, indexes, and seeking

The BGZF compressor can fill a `.gzi` index as it writes, and the decompressor seeks by virtual offset (`seek`) or by uncompressed offset through the index (`seekUncompressed`). Both seeks need the positional `std.Io.File.Reader` the decompressor was given.

```zig
var entries: [4096]zipir.bgzf.IndexEntry = undefined;
var index: zipir.bgzf.IndexBuilder = .init(&entries);
const writer = try allocator.create(zipir.bgzf.Compressor);
defer allocator.destroy(writer);
try writer.init(&out.interface, .{ .preset = .fast, .split = .lines, .index = &index });
try writer.writer.writeAll(reads);
_ = try writer.finish();
try out.interface.flush();
try zipir.bgzf.writeIndex(&gzi.interface, index.slice());

const reader = try allocator.create(zipir.bgzf.Decompressor);
defer allocator.destroy(reader);
reader.init(&file_reader.interface, .{});
try reader.seekUncompressed(&file_reader, index.slice(), 1_000_000);
const line = try reader.reader.takeDelimiterExclusive('\n');
```

The index storage is yours: one entry for each block but the first, so 4,096 are enough for 267 MB with `.fill`, and for a little less with `.lines`. When it is full, the compressor's writer fails and `writer.err` is `IndexFull`. `init` empties the builder, so one can serve file after file. `.split = .lines` gives exactly the block boundaries of `bgzip` 1.24 on text; `.fill` makes full blocks. `zipir.bgzf.IndexReader` reads a `.gzi` file back and rejects entries that do not increase strictly. It also wants the size of the BGZF file, to reject entries that point past its end:

```zig
// The entries of reads.fastq.gz.gzi, for seeks in reads.fastq.gz.
var entries: std.ArrayList(zipir.bgzf.IndexEntry) = .empty;
defer entries.deinit(allocator);
var index = try zipir.bgzf.IndexReader.init(&gzi_reader.interface, try file_reader.getSize());
while (try index.next()) |entry| try entries.append(allocator, entry);
try reader.seekUncompressed(&file_reader, entries.items, 1_000_000);
```

`reader.tell()` gives the virtual offset of the next byte a read returns, the offset a BAM index records for each record: call it before reading a record, and `seek` to it later to come back. Between blocks it names the start of the next block with data if that is decoded already, and otherwise the block that follows, as htslib's `bgzf_tell` always does. The two can differ where an empty block sits between data blocks, and a seek to either gives the same bytes. It answers from the last 16 blocks with data the decompressor decoded, so `PositionUnavailable` means a single peek held more than 16 of them.

For work on single blocks, `zipir.bgzf.scan` walks block headers without decoding, `blockSize` tells a block's length from its first bytes, `BlockDecoder` decodes one whole block, and `BlockSplitter` with `BlockEncoder` write blocks one at a time.

### Blocks you compress yourself

`BlockSplitter` decides where blocks end, and each `BlockEncoder.compressBlock` call encodes one block from nothing but its input. Written in order and followed by the EOF marker, the blocks are exactly what `bgzf.Compressor` writes with the same preset and split:

```zig
var splitter: zipir.bgzf.BlockSplitter = .init(.fill);
var block: [zipir.bgzf.MAX_BLOCK]u8 = undefined;
var rest = plain;
while (splitter.next(rest, true)) |n| {
    const size = try encoder.compressBlock(rest[0..n], &block, .even);
    try out.writeAll(block[0..size]);
    rest = rest[n..];
}
try out.writeAll(&zipir.bgzf.EOF_MARKER);
```

`next(available, at_end)` returns `null` until it has `BLOCK_INPUT` bytes for `.fill`, `BlockSplitter.LOOKAHEAD` bytes for `.lines`, or the end of the input, so a caller that streams keeps that much input ahead. Because blocks are independent, a program that wants several cores can give each thread its own `BlockEncoder`, compress blocks there, and write them in order on one thread; zipir itself starts no threads.

### Many outputs through one encoder

`bgzf.Compressor` holds its own `BlockEncoder` (428,584 bytes). A program writing many BGZF outputs at once, such as one file per group of records, can share one encoder: each output keeps only its pending input and its own `BlockSplitter`, and calls `compressBlock` on the shared encoder whenever a block is ready.

### Copy unchanged blocks

To change the start of a BGZF file, such as a BAM header, without recompressing the rest: `scan` gives each block's offset and size, `BlockDecoder` decodes the block that changes, `BlockEncoder` encodes its new contents (at most `BLOCK_INPUT` bytes), and the remaining blocks are copied byte for byte.

```zig
var input: std.Io.Reader = .fixed(original);
var scanner = zipir.bgzf.scan(&input, .{});
const first = (try scanner.next()).?;
const n = try block_decoder.decodeBlockInto(original[@intCast(first.coffset)..][0..first.size], &plain);
// ... edit plain[0..n] ...
try out.writeAll(block[0..try encoder.compressBlock(plain[0..n], &block, .even)]);
try out.writeAll(original[first.size..]);
```

`decodeBlockInto` decodes straight into `plain`, which holds nothing useful after an error. Where a buffer has to stay as it was when a block is damaged, `decodeBlock` writes it only once the block's checks have passed, at the cost of one more copy.

## tar through any format

`zipir.tar.Writer(Source)` is a reader of the archive it builds, so a compressor pulls from it, and `zipir.tar.Reader(Visitor)` is a writer that calls the visitor per entry, so a decompressor pushes into it. You write both types, and the methods zipir calls have to be `pub`:

```zig
// Hands out the entries of an archive, here from a list in memory.
const Source = struct {
    files: []const File,
    at: usize = 0,
    bytes: std.Io.Reader = .fixed(""),

    const File = struct { name: []const u8, bytes: []const u8 };

    pub fn next(self: *Source) error{}!?zipir.tar.Entry {
        if (self.at == self.files.len) return null;
        const file = self.files[self.at];
        self.at += 1;
        self.bytes = .fixed(file.bytes);
        return .{ .name = file.name, .link_name = "", .kind = .file, .size = file.bytes.len, .mode = 0o644, .mtime = 0 };
    }

    pub fn data(self: *Source) *std.Io.Reader {
        return &self.bytes;
    }
};

// Adds up the bytes of all regular files.
const Visitor = struct {
    total: u64 = 0,

    pub fn entry(_: *Visitor, found: zipir.tar.Entry) error{}!zipir.tar.Action {
        return if (found.kind == .file) .read else .skip;
    }

    pub fn data(self: *Visitor, bytes: []const u8) error{}!void {
        self.total += bytes.len;
    }

    pub fn entryEnd(_: *Visitor) error{}!void {}
};
```

With them, a `.tar.gz` round trip:

```zig
var tar_buffer: [4096]u8 = undefined;
var archive: zipir.tar.Writer(Source) = .init(&source, &tar_buffer, .{});
try gz.init(&out.interface, .{});
_ = archive.reader.streamRemaining(&gz.writer) catch |err| {
    if (err == error.ReadFailed) _ = try archive.finish(); // the source's own error
    return err;
};
const entries = try archive.finish();
_ = try gz.finish();
try out.interface.flush();

var name: [zipir.tar.MAX_NAME + 1]u8 = undefined;
var link: [zipir.tar.MAX_NAME + 1]u8 = undefined;
var tar_reader: zipir.tar.Reader(Visitor) = .init(&visitor, .{ .name = &name, .link = &link });
gunzip.init(&in.interface, .{});
_ = gunzip.reader.streamRemaining(&tar_reader.writer) catch |err| switch (err) {
    error.ReadFailed => return gunzip.err.?,
    error.WriteFailed => {}, // `finish` says why
};
const summary = try tar_reader.finish(); // entries, and whether the end blocks were there
```

A plain `.tar` needs no codec: pump the file's own reader into `tar_reader.writer`, and `archive.reader` into the file's writer.

`Source.data` must hand out exactly `Entry.size` bytes; fewer is `SourceTooShort`. The visitor's `entry` returns `.read` to receive the entry's bytes through `data`, or `.skip`. Entry names borrow the `Names` buffers until the next entry. Both `finish` calls return the cause of a failure, and `Truncated` when the archive is not complete.

The [API reference](API) lists every name, option, and error.
