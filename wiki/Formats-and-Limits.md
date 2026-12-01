# Formats and limits

Decompression treats every input as untrusted: it checks each field before using it, bounds its own work and output, and reports a named error instead of reading or writing out of bounds. Compression within one version writes the same bytes for the same input and preset on every CPU and build; a later version may write different bytes that decode to the same input.

## DEFLATE, in every format

- A dynamic block that declares more than 30 distance codes is `BadHuffman`, even when the extra codes are unused, as GNU gzip and zlib reject it.

## gzip

- Concatenated members decode as one stream; empty input is `Truncated`.
- Each member's header is checked: the magic bytes, method 8 (`UnsupportedMethod`), no reserved flags (`ReservedFlag`), and the header CRC when present (`HeaderCrcMismatch`). The optional fields after the fixed ten bytes are bounded by `max_header_bytes` (`HeaderTooLong`).
- The trailer's ISIZE is checked before its CRC-32, as gzip does: a member whose length and checksum are both wrong reports `IsizeMismatch`.
- Bytes after the last member are `TrailingData`, unless `trailing_data = .leave` leaves them in the input.
- The compressor writes one member with MTIME 0 and OS 255 (unknown).

## zlib

- The two-byte header must be a valid RFC 1950 header for DEFLATE with a window of at most 32 KiB (`BadHeader`, `UnsupportedMethod`, `WindowTooLarge`). Preset dictionaries are rejected (`DictionaryUnsupported`).
- The Adler-32 trailer is checked (`BadAdler`). One stream is accepted; what follows is `TrailingData` under `.reject`.

## raw DEFLATE

- No header, trailer, or check: corruption is detected only when it breaks the DEFLATE structure. Use it inside a container that checks its own data.

## BGZF

- Every block is a gzip member whose `BC` extra subfield records its size. A block's bytes become readable only after its size fields, CRC-32, and ISIZE pass, and every block is capped at 65536 decoded bytes whatever its ISIZE claims (`BlockTooLarge`).
- A file ends with the 28-byte EOF marker. Its absence is allowed unless `require_eof_marker` is set (`MissingEofMarker`).
- `.gzi` indexes follow htslib: one entry per block that holds data, except the first. `IndexReader` rejects entries that do not increase strictly or point past the file (`BadIndex`).
- Seeking to an offset that is not a block start, or past a block's end, is `BadVirtualOffset`.

## zstd

- Frames follow RFC 8878; decoded bytes equal `zstd -d` from libzstd 1.5.7. Concatenated frames decode as one stream and skippable frames are skipped; anything else after a frame is `TrailingData` under `.reject`.
- The reader's window cap is 8 MiB, in the library and the command: a frame declaring a larger window is `WindowTooLarge` at its header. The slice decoder takes any window, since its history is your buffer.
- A frame with a nonzero dictionary ID is `DictionaryUnsupported`; dictionaries are not supported.
- The content checksum, when present, and the content size, when declared, are always checked (`ChecksumMismatch`, `ContentSizeMismatch`). Block sizes and decoded block sizes over `min(window, 128 KiB)` are `BadBlock`; a match reaching before the frame start or past the window is `BadOffset`.
- Where libzstd 1.5.7's streaming decoder accepts a frame its own one-shot decoder rejects (a zero-size block, or a content size that disagrees after an empty last block), zipir rejects it in both modes.
- A frame zipir writes grows past its input only by fixed bytes: at most 13 for the frame and 3 for each block, where every 128 KiB of input is one block and one more can end the frame. 2 MiB of random bytes becomes 2 MiB and 61 bytes at every preset. `even` and `dense` may write a block as up to 16 parts of 3 bytes each, and cut one only where they estimate the parts come out smaller.

## tar

- Reads ustar, pax (`path`, `linkpath`, `size`), GNU long names and link targets, GNU base-256 numbers, and pre-POSIX archives, whose directories are regular-file entries ending in `/`.
- The archive ends at its first zero block, as GNU tar reads it; later bytes are ignored. A missing end is reported by `Summary.end_marker`.
- Names and link targets are bounded by the caller's `Names` buffers (`NameTooLong`).
- Writes ustar, with a GNU long-name header for a name or link target that does not fit ustar's fields and a base-256 size of 8 GiB or more. Names longer than `MAX_NAME` (4095 bytes) are `NameTooLong`.
- zipir does not extract archives.

## When decoded bytes become readable

gzip, zlib, and raw DEFLATE hand out decoded bytes before the check that ends their stream or member, and a failed check is reported by a later read. Bytes read before an error are therefore unverified: trust them only once the reader reports the end of the stream. zlib's `inflate` and Go's `compress/gzip` work the same way. No bounded decoder can hold back a whole member until its check, so output that precedes a damaged member cannot be withheld; the command's exit status is what reports it.

BGZF is the exception: `bgzf.Decompressor` makes a block readable only after its CRC-32 and ISIZE pass, so a damaged block's bytes are never read. zstd sits between: a block is readable once the whole block has decoded, so a damaged block's bytes are never read, but the frame's checksum is checked after its last block, as gzip's is. Read BGZF input with it when unverified bytes must never reach the caller.

## Memory

Each workspace has a fixed size that does not grow with input, output, header fields, or block count; the exact sizes are in the [API reference](API#workspace-sizes). The `zipir` command is designed to stay below 2 MB of peak memory on every DEFLATE-family path; a zstd frame adds its window, as any zstd decoder must hold it; the [benchmark report](https://github.com/eneskemalergin/zipir/blob/main/bench/linux-x86-avx2/README.md) shows the measured peaks.
