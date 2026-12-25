# Formats and limits

Decompression treats every input as untrusted: it checks each field before using it, bounds its own work and output, and reports a named error instead of reading or writing out of bounds.

## DEFLATE, in every format

- A dynamic block that declares more than 30 distance codes is `BadHuffman`, even when the extra codes are unused, as GNU gzip and zlib reject it.

## gzip

A gzip member is a 10-byte header, a DEFLATE stream, and an 8-byte trailer that checks it. Six bytes of text make a 26-byte member:

```console
$ printf 'zipir\n' > word.txt
$ zipir compress word.txt | od -An -tx1
 1f 8b 08 00 00 00 00 00 00 ff ab ca 2c c8 2c e2
 02 00 61 38 bc 5e 06 00 00 00
```

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/gzip-member-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="assets/gzip-member-light.png">
    <img alt="The 26 bytes of a gzip member holding zipir and a newline: a 10-byte header in blue, 8 bytes of DEFLATE data in grey, and the CRC-32 and ISIZE trailer in violet." src="assets/gzip-member-light.png">
  </picture>
</p>
<p align="center"><sub><b>Figure 1.</b> The member above, byte by byte. The trailer is what <code>test</code> checks: a CRC-32 of the decoded bytes and their length, <code>5ebc3861</code> and 6, both little-endian.</sub></p>

- Concatenated members decode as one stream; empty input is `Truncated`.
- Each member's header is checked: the magic bytes, method 8 (`UnsupportedMethod`), no reserved flags (`ReservedFlag`), and the header CRC when present (`HeaderCrcMismatch`). The optional fields after the fixed ten bytes are bounded by `max_header_bytes` (`HeaderTooLong`).
- The trailer's ISIZE is checked before its CRC-32: a member whose length and checksum are both wrong reports `IsizeMismatch`, where GNU gzip names the CRC error first.
- Bytes after the last member are `TrailingData`, unless `trailing_data = .leave` leaves them in the input.
- The compressor writes one member with MTIME 0 and OS 255 (unknown).

## zlib

- The two-byte header must be a valid RFC 1950 header for DEFLATE with a window of at most 32 KiB (`BadHeader`, `UnsupportedMethod`, `WindowTooLarge`). Preset dictionaries are rejected (`DictionaryUnsupported`).
- The Adler-32 trailer is checked (`BadAdler`). One stream is accepted; what follows is `TrailingData` under `.reject`.

## raw DEFLATE

- No header, trailer, or check: corruption is detected only when it breaks the DEFLATE structure. Use it inside a container that checks its own data.

## BGZF

A BGZF file is a series of gzip members of at most 64 KiB of data each, so any block can be decoded on its own once its start is known. Its `.gzi` index records those starts:

```console
$ seq 1 40000 > numbers.txt
$ zipir compress --format bgzf numbers.txt > numbers.txt.gz
$ zipir bgzf index numbers.txt.gz
$ od -An -tu8 -N8 numbers.txt.gz.gzi
                    3
$ od -An -tu8 -w16 -j8 numbers.txt.gz.gzi
                28275                65280
                50600               130560
                72902               195840
```

The index is its entry count, 3, then one pair per entry: where a block starts in the compressed file (its coffset), and where its data starts in the plain one (its uoffset). Block 0 starts at 0 in both, so it has no entry.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/bgzf-index-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="assets/bgzf-index-light.png">
    <img alt="The four data blocks of numbers.txt.gz on a compressed-offset axis above the same four blocks on an uncompressed-offset axis, with the three index entries marked, and byte 100,000 traced to block 1 and its virtual offset." src="assets/bgzf-index-light.png">
  </picture>
</p>
<p align="center"><sub><b>Figure 2.</b> A virtual offset names a byte as the compressed start of its block shifted left 16 bits, joined with the byte's position inside the block. To reach byte 100,000, a reader takes the last index entry at or before it, block 1, and decodes only that block.</sub></p>

- Every block is a gzip member whose `BC` extra subfield records its size. A block's bytes become readable only after its size fields, CRC-32, and ISIZE pass, and every block is capped at 65536 decoded bytes whatever its ISIZE claims (`BlockTooLarge`).
- A file ends with the 28-byte EOF marker. Its absence is allowed unless `require_eof_marker` is set (`MissingEofMarker`).
- `.gzi` indexes follow htslib: one entry per block that holds data, except the first. `IndexReader` rejects entries that do not increase strictly or point past the file (`BadIndex`).
- Seeking to an offset that is not a block start, or past a block's end, is `BadVirtualOffset`.

## zstd

A zstd frame is a header, a run of blocks of at most 128 KiB of content each, and an optional 4-byte checksum, which zipir always writes. Data that does not compress shows the frame's fixed cost plainly. Read from standard input, the stream's length is unknown when the header is written:

```console
$ head -c 300000 /dev/urandom > noise.bin
$ for preset in fast even dense; do zipir compress --format zstd --$preset < noise.bin | wc -c; done
300019
300019
300019
```

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/zstd-frame-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="assets/zstd-frame-light.png">
    <img alt="A zstd frame of 300,019 bytes: a 6-byte header, three blocks each behind a 3-byte header holding 131,072, 131,072 and 37,856 raw bytes, and a 4-byte checksum." src="assets/zstd-frame-light.png">
  </picture>
</p>
<p align="center"><sub><b>Figure 3.</b> The 19 bytes over the input are the frame header, a 3-byte header for each of the three blocks, and the checksum; the bound below allows a larger header, one that records the content size, and one more block. Given `noise.bin` as a file, the command records its size in a 9-byte header, and the frame is 300,022 bytes.</sub></p>

- Frames follow RFC 8878; decoded bytes equal `zstd -d` from libzstd 1.6.0. Concatenated frames decode as one stream and skippable frames are skipped; bytes after the last frame that start no frame are `TrailingData` under `.reject`, and a frame cut off after its 4-byte magic is `Truncated`.
- The reader's window cap is 8 MiB, in the library and the command: a frame declaring a larger window is `WindowTooLarge` at its header. The slice decoder takes windows of up to 2 GiB, as libzstd does, since its history is your buffer.
- A frame with a nonzero dictionary ID is `DictionaryUnsupported`; dictionaries are not supported.
- The content checksum, when present, and the content size, when declared, are always checked (`ChecksumMismatch`, `ContentSizeMismatch`). Block sizes and decoded block sizes over `min(window, 128 KiB)` are `BadBlock`, and a literal section over it `BadLiterals`; a match reaching before the frame start is `BadOffset`. So is one, in the reader, that reaches further back than the window does from the start of its block; the slice decoder accepts any match inside the frame, as libzstd's one-shot decoder does.
- Every Huffman stream must end exactly at its last symbol, or the frame is `BadHuffman`. libzstd 1.6.0 lets some streams with bits left over pass, so on a damaged frame without a checksum it can return wrong bytes where zipir returns the error.
- Huffman codes of 12 bits are read, as libzstd reads them; RFC 8878 stops at 11, and no encoder is known to write longer ones.
- A compressed block of size zero is `BadBlock`, as in libzstd 1.6.0; libzstd 1.5.7 accepted it when streaming.
- A frame zipir writes grows past its input only by fixed bytes: at most 13 for the frame, or 18 when a recorded content size sits beside the window (a size pledged over the preset's window), and 3 for each block or part of one, where every 128 KiB of input is one block and one more can end the frame. 2 MiB of random bytes streamed without a size becomes 2 MiB and 58 bytes at every preset. `even` and `dense` may write a block as up to 16 parts, and cut one only where they estimate the parts come out smaller.

## LZ4

An LZ4 frame, which is what a `.lz4` file holds, is a header, a run of blocks that each start with their length, an end mark, and an optional check of the content, which zipir writes. The six bytes of text from above make a 25-byte frame:

```console
$ zipir compress --format lz4 word.txt | od -An -tx1
 04 22 4d 18 44 40 5e 06 00 00 80 7a 69 70 69 72
 0a 00 00 00 00 e6 ee 0e f4
```

The header takes seven bytes and ends with a check of itself, `5e`. The block's length is 6, and its highest bit says that the block is stored as it is. Four zero bytes end the frame, and the last four are the xxHash32 of the text.

- The reader takes blocks of every size the format has, up to 4 MiB, whether each stands alone or refers to the ones before it, in the same fixed workspace. Concatenated frames decode as one stream, and skippable frames are skipped wherever they stand; bytes after the last frame that start no frame are `TrailingData` under `.reject`, and empty input is `Truncated`.
- Every check that is present is compared: a wrong header check is `BadHeader`, a wrong check of a block or of the content `ChecksumMismatch`. A declared content size must be met (`ContentSizeMismatch`); 0 counts as not known, as in liblz4.
- A block is `BadBlock` when its stored length is over the frame's block size, when it decodes to more than that, and when it ends inside a sequence. A match at distance 0, or one that reaches before the start of the frame or of a block that stands alone, is `BadOffset`. liblz4 takes distance 0 and returns zero bytes for it, so on a damaged frame without checks it can return wrong bytes where zipir returns the error.
- A dictionary ID other than 0 is `DictionaryUnsupported`. The legacy format, which `lz4 -l` writes, is `BadHeader`, and behind a frame `TrailingData`.
- zipir writes one frame in blocks of 64 KiB, without a content size. At `fast` each block stands alone; at `even` and `dense` a match can reach up to 64 KiB back, into the blocks before. A block that does not get smaller is stored, so a frame is at most 15 bytes longer than its input, and 4 more for each 64 KiB begun.

A bare LZ4 block, the form that databases, file systems and column formats store, has no header, no length and no check. `lz4.BlockDecoder` and `lz4.BlockEncoder` read and write one in memory; the command does not.

## Snappy

Snappy has two forms as well: the bare block, and the framing format, which cuts a stream into chunks and is what `.sz` files hold. The command, `snappy.Decompressor` and `snappy.Compressor` use the framing format:

```console
$ zipir compress --format snappy word.txt | od -An -tx1
 ff 06 00 00 73 4e 61 50 70 59 01 0a 00 00 cf 42
 fc 69 7a 69 70 69 72 0a
```

The first ten bytes are the identifier that opens every stream. Then come the chunks. Each has a type, here `01` for stored data, and a length in three bytes; a chunk with data holds a check of its plain bytes before the data itself, their CRC-32C in the masked form that the format prescribes.

- A chunk holds at most 64 KiB of plain bytes, and none of them can be read before its check has passed (`ChecksumMismatch`).
- The format has no end mark. Input that ends between two chunks is a whole stream to every reader, so a file cut in just that place goes unnoticed. Empty input is a stream without data. Store the length beside the stream where that matters.
- For the same reason `trailing_data` has no effect: bytes after a stream can only be another chunk. Another identifier starts the next stream, so concatenated streams decode as one. Other bytes nearly always fail, as `BadBlock` or `Truncated`.
- Input of four bytes or more that does not start with the identifier is `BadHeader`. Bare blocks, S2, and the framings of Hadoop and snappy-java all are.
- A chunk is `BadBlock` when it has a type that may not be skipped, when it holds more than 64 KiB of plain bytes or 76,490 coded ones, the most any encoder needs, and when its block is damaged; only a copy at distance 0, or from before the chunk, is `BadOffset`. Padding and the types from `80` to `fd` are skipped.
- zipir stores a chunk unless it shrinks by an eighth, as `snzip` does. A stream is at most 10 bytes longer than its input, and 8 more for each 64 KiB begun.

Parquet, Avro, ORC and many key-value stores hold bare blocks, which begin with their decoded length and have no check. `snappy.BlockDecoder` and `snappy.BlockEncoder` read and write one in memory.

## tar

- Reads ustar, pax (`path`, `linkpath`, `size`), GNU long names and link targets, GNU base-256 numbers, and pre-POSIX archives, which store directories as regular-file entries ending in `/` and are read back as directories. Global pax headers are skipped, and so are the pax times: an entry's time is the one in its ustar header.
- A sparse file, as GNU tar's `--sparse` stores it in its own format or in pax, is `UnsupportedEntry`. A hard link has a target and never data. A checksum that does not match, or cannot be read, is `BadHeaderChecksum`.
- The archive ends at its first zero block, as GNU tar reads it; later bytes are ignored. A missing end is reported by `Summary.end_marker`.
- Names and link targets are bounded by the caller's `Names` buffers (`NameTooLong`).
- Writes ustar, with a GNU long-name header for a name or link target that does not fit ustar's fields and a base-256 size of 8 GiB or more. Names longer than `MAX_NAME` (4095 bytes) are `NameTooLong`.
- zipir does not extract archives.

## When decoded bytes become readable

A read asks the input for more only when the input so far holds nothing new. From gzip, zlib, raw DEFLATE, and LZ4 it returns every byte that can be decoded by then, from BGZF, zstd, and Snappy every whole block.

gzip, zlib, and LZ4 hand out decoded bytes before the check that follows them, and a failed check is reported by a later read; raw DEFLATE has no check at all. Bytes read before an error are therefore unverified: trust them only once the reader reports the end of the stream. zlib's `inflate` and Go's `compress/gzip` work the same way. A gzip member can be any length, so a decoder with bounded memory cannot hold all of it back until its check: the bytes before a failed check reach the caller, and the error, or the command's exit status, is what reports them.

BGZF and Snappy are the exceptions: their readers make a block readable only after its check passes, so a damaged block's bytes are never read. zstd sits between: a block is readable once the whole block has decoded, so damage that breaks a block's structure stops the stream before any of that block's bytes are read, but damage that still decodes (a changed literal byte) is caught only by the frame's checksum after its last block, as gzip's is. Where unverified bytes must never reach the caller, choose BGZF or Snappy, and read BGZF with `bgzf.Decompressor`, because the gzip reader takes it as plain gzip. For a stream that is whole in memory there is `SliceDecoder`, which returns only after the last check.

## Memory

Each workspace has a fixed size that does not grow with input, output, header fields, or block count; the exact sizes are in the [API reference](API#workspace-sizes). The `zipir` command is designed to stay below 2 MiB of peak memory in every format but zstd; a zstd frame adds its window, as any zstd decoder must hold it; the [benchmark report](https://github.com/eneskemalergin/zipir/blob/main/bench/linux-x86-avx2/README.md) shows the measured peaks of the formats it covers.
