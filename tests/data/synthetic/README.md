# Contract fixtures

These are deterministic synthetic inputs, not downloaded user data. Expected plaintext is frozen separately so the decoder under test is not its own oracle. Large decoded fixtures exercise staging and history boundaries; only tests retain their complete output.

## gzip fixtures

- `short6` covers short overlapping matches; `long-header` adds a 65,535-byte extra field, 70,000-byte name, 66,000-byte comment and FHCRC to the same plaintext.
- `final-stored-concat` crosses staging in a final stored block before the next member uses matches.
- `copy-boundaries` explicitly encodes match lengths 3-258 and distances through 32,768 in two members. Its larger expected plaintext checks all copied bytes across history and output boundaries.
- `fixed-codes` exercises every literal byte, all 29 legal length symbols, all 30 legal distance symbols, and reserved fixed-alphabet symbols in separate invalid files.
- `long-codes` contains valid 15-bit literal/length and distance codes and a long end-of-block code.
- `repeat-zero` exercises a legal zero code-length repeat. The `invalid-*` files reject impossible history and an incorrect FHCRC.
- `distance-codes-31` and `distance-codes-32` declare 31 and 32 distance codes in a dynamic header, one of them unused but given a length; GNU gzip and Python zlib reject both, and the same header with 30 codes decodes to `A`.
- `empty-single` is a legal empty member with a single one-bit end-of-block code and empty distance alphabet. The incomplete and oversubscribed tree fixtures are rejected by independent Python zlib.

## zstd fixtures

- `zstd-mixed.plain` is 160,000 bytes of mixed synthetic text; `zstd-mixed.1.zst` and `zstd-mixed.19.zst` are libzstd 1.5.7's frames of it at levels 1 and 19, and `zstd-mixed.3.zst` at level 3 without a content checksum.
- `zstd-corpus-a` to `zstd-corpus-e` are small generated frames with content checksums and unusual windows (14 KiB to 1.5 MiB), each with its plaintext in the matching `.plain` file.
- `zstd-wrap.3.zst` is a frame with a 2 MiB window of the 2,560,128-byte plaintext the test builds, so the reader's blocks end at every point of its ring and matches reach into the older segment.

## tar fixtures

- `tar-gnu.tar` and `tar-pax.tar` are GNU tar 1.35's GNU and pax archives of one staged tree: a directory, files, a FIFO, a hardlink, symlinks, a long name, and a long link target.
- `tar-ustar.tar` holds a file, a symlink, and a name split across the ustar prefix and name fields.
- `tar-pax-extra.tar` (character and block devices, a global pax header, a pax `size`) and `tar-base256.tar` (a negative mtime in base-256) were written by Python `tarfile`.

The checked-in files are the fixture source used by the self-contained test suite. Generator scripts are not required and are not present in the current checkout. GNU gzip and Python zlib validated the applicable vectors before they were frozen.
