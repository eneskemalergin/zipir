# Command line

`zipir` is one command for streams, BGZF indexes and tar archives: it compresses, decompresses and tests streams, writes `.gzi` indexes for BGZF files, and lists, tests and creates tar archives.

```text
zipir compress [--format FORMAT] [--binary] [--fast|--even|--dense] [--] [FILE|-]
zipir decompress [--format auto|FORMAT] [--max-output-bytes N] [--] [FILE|-]
zipir test [--format auto|FORMAT] [--max-output-bytes N] [--] [FILE|-]
zipir bgzf index [--] FILE
zipir tar list|test [--format auto|FORMAT|none] [--] [FILE|-]
zipir tar create [--format FORMAT|none] [--fast|--even|--dense] [--] PATH...
zipir --version
zipir --help
```

`FORMAT` is `gzip`, `zlib`, `deflate`, `zstd`, `lz4`, `snappy`, or `bgzf`, and `tar` does not take `deflate`. `FILE` defaults to standard input, and `-` names it explicitly, except for `bgzf index`, which needs a file. Output goes to standard output, except the `.gzi` that `bgzf index` writes beside its input, and input files are never changed. `zipir` alone prints its version. The examples on this page share one file, `notes.txt`:

<!-- file: notes.txt -->
```text
Raw DEFLATE has no header, so nothing can recognize it.
gzip, zlib, BGZF and zstd all start with bytes that say what they are.
```

## compress

`compress` writes one gzip member at the `even` preset unless options say otherwise. Runs that share one output file write one after another, and joined gzip members, zstd or LZ4 frames, or Snappy streams are a valid stream:

```console
$ for name in notes.txt notes.txt; do zipir compress "$name"; done > twice.txt.gz
$ zipir decompress twice.txt.gz | wc -l
4
```

- `--format` chooses `gzip`, `zlib`, `deflate` (raw DEFLATE, no header or check), `zstd`, `lz4` (LZ4 frames, as in `.lz4` files), `snappy` (the framing format, as in `.sz` files), or `bgzf`.
- With `--format zstd`, the frame header records the input's size, as `zstd` writes it, so a reader can size its output before decoding. Input of up to 128 KiB always has it. Above that, a regular file has it, while standard input and a pipe have none, nor does a file that reports no size, as files under `/proc` do.
- A regular file of 128 KiB or more that grows or shrinks while `--format zstd` reads it stops the command with `InputSizeChanged`, because the header already holds the size the file had at the start. Give a file that is still being written on standard input instead, where no such size is recorded: `zipir compress --format zstd < app.log`. A file under 128 KiB is compressed as it is read, whatever its size was before.
- `--fast`, `--even`, and `--dense` choose the preset; `--level 1`, `--level 5`, and `--level 9` are older spellings of the same three. [Presets](Presets) says what each one promises, what it is compared with, and when its output bytes may change.
- `--binary` cuts BGZF blocks at full size, 65,280 bytes of input each; with any other format it is a usage error. Without it, BGZF blocks end at text lines, as `bgzip`'s do, unless the first 64 KiB of input hold a NUL byte.

## decompress and test

`decompress` writes the decoded bytes; `test` checks the whole stream and discards them. Both find the format themselves unless `--format` names it, by looking at the first bytes in this order:

```mermaid
flowchart LR
    in[first bytes<br/>of the input] -- "1. 1f 8b, and a BC subfield<br/>in the first header" --> bgzf([BGZF])
    in -- "2. 1f 8b" --> gzip([gzip])
    in -- "3. a zlib header:<br/>CM 8, CINFO up to 7,<br/>divisible by 31" --> zlib([zlib])
    in -- "4. the Snappy identifier's<br/>first four bytes" --> snappy([Snappy])
    in -- "5. the LZ4 frame magic, also<br/>behind skippable frames" --> lz4([LZ4])
    in -- "6. the zstd frame magic or<br/>a skippable-frame magic" --> zstd([zstd])
    in -- "7. none of these" --> unknown([exit 2: unknown<br/>input format])
    classDef ok fill:#116329,stroke:#4ac26b,color:#ffffff
    classDef fail fill:#a40e26,stroke:#ff8182,color:#ffffff
    class bgzf,gzip,zlib,snappy,lz4,zstd ok
    class unknown fail
    linkStyle default stroke:#8b949e
```

<p align="center"><sub><b>Figure 1.</b> How <code>--format auto</code> picks a decoder: the checks run in their numbered order, and the first that matches decides. Raw DEFLATE has no signature, so it never reaches a green outcome; empty input counts as gzip, which reports it <code>Truncated</code>.</sub></p>

zstd and LZ4 share their skippable frames. When skippable frames of 32 KiB or more in all come before the first LZ4 frame, name the format with `--format lz4`.

```console
$ zipir compress --format deflate notes.txt > notes.deflate
$ zipir decompress notes.deflate
zipir: notes.deflate: unknown input format; use --format
$ echo $?
2
$ zipir decompress --format deflate notes.deflate
Raw DEFLATE has no header, so nothing can recognize it.
gzip, zlib, BGZF and zstd all start with bytes that say what they are.
```

- `--format gzip` reads BGZF as ordinary gzip, since every BGZF block is a gzip member. `--format bgzf` refuses gzip that is not BGZF, with `NotBgzf`.
- Concatenated gzip members decode as one stream, and so do concatenated Snappy streams, and zstd or LZ4 frames, with any skippable frames between them skipped.
- A zstd frame whose window is over 8 MiB, which `zstd --long` and the `--ultra` levels write on large inputs, is `WindowTooLarge` ([Formats and limits](Formats-and-Limits#zstd)). The command adds a line saying so and naming `zstd -d`, or `zstd.SliceDecoder` in a program, which take larger ones.
- `--max-output-bytes N` fails once the decoded output would pass `N` bytes, so a small file cannot expand without bound. What was decoded up to the limit has already been written:

```console
$ seq 1 100000 > count.txt
$ zipir compress count.txt > count.txt.gz
$ zipir decompress --max-output-bytes 300000 count.txt.gz > part.txt
zipir: count.txt.gz: OutputLimitExceeded
$ echo $?
1
$ wc -c part.txt
300000 part.txt
```

Output can be partial whenever decoding fails part way, and a nonzero status says so. A file cut exactly between two gzip members, two zstd or LZ4 frames, or two chunks of a Snappy stream is itself a valid stream and exits 0; BGZF is the format that notices, through its EOF marker, below.

A BGZF file ends with a 28-byte empty block, the EOF marker. Without it, `decompress` still writes everything and warns, while `test` fails, because a missing marker is how a cut-short download looks:

```console
$ seq 1 1000 > numbers.txt
$ zipir compress --format bgzf numbers.txt > numbers.txt.gz
$ head -c -28 numbers.txt.gz > cut.txt.gz
$ zipir decompress cut.txt.gz | tail -n 1
zipir: cut.txt.gz: warning: EOF marker is absent. The input may be truncated
1000
$ zipir test cut.txt.gz
zipir: cut.txt.gz: MissingEofMarker
$ echo $?
1
```

## bgzf index

`zipir bgzf index FILE` writes `FILE.gzi`, the index `bgzip -r` writes: one entry per block that holds data, except the first. A file without its EOF marker gets its index and a warning. The command refuses to replace an existing index:

```console
$ zipir bgzf index numbers.txt.gz
$ zipir bgzf index numbers.txt.gz
zipir: numbers.txt.gz.gzi: PathAlreadyExists
$ echo $?
1
```

[Formats and limits](Formats-and-Limits#bgzf) draws a file's blocks and the entries its index holds.

## tar

- `tar list` prints one line per entry: mode, size, time, and name, the columns of GNU `tar -tv --full-time` without the owner, with the time in UTC. The time is the header's own field; the finer or earlier one that a pax archive can hold besides is not read. Control characters, the backslash, and bytes that are not UTF-8 are printed as GNU `tar` prints them in a UTF-8 locale, such as `\n` and `\033`, so every entry stays on its own line.
- `tar test` checks every header and the end-of-archive blocks and prints nothing.
- For both, `--format auto` also detects a plain archive (`none`). An archive whose entries are whole but whose end blocks are missing is a warning for `list` and an error for `test`. An archive cut inside an entry is `Truncated` for both, and `list` first prints the entries it read up to the cut.
- `tar create` archives each `PATH` and, for directories, their contents in byte order of names. Paths must be relative and must not have a `..` component. Symlinks are stored as links and never followed, not even one that takes the place of a file or folder while the command runs: the folder is packed as it was, and for a file the command stops; hardlinked files are stored whole. Every entry gets owner 0 and time 0, so the same names, contents and modes give the same archive. Other file types are skipped with a warning, and so is the archive itself when it is written into a folder that it packs. A file that changes while it is read is a warning, because the archive may hold a mix of old and new content; one that gets shorter is the error `SourceTooShort`.

```console
$ mkdir docs
$ cp notes.txt numbers.txt docs/
$ zipir tar create --format none docs > docs.tar
$ head -c -1024 docs.tar > no-end.tar
$ zipir tar list no-end.tar
drwxr-xr-x 0 1970-01-01 00:00:00 docs/
-rw-r--r-- 127 1970-01-01 00:00:00 docs/notes.txt
-rw-r--r-- 3893 1970-01-01 00:00:00 docs/numbers.txt
zipir: no-end.tar: warning: end-of-archive blocks are absent. The archive may be truncated
$ zipir tar test no-end.tar
zipir: no-end.tar: MissingEndMarker
$ echo $?
1
$ head -c 2048 docs.tar > cut.tar
$ zipir tar list cut.tar
drwxr-xr-x 0 1970-01-01 00:00:00 docs/
-rw-r--r-- 127 1970-01-01 00:00:00 docs/notes.txt
-rw-r--r-- 3893 1970-01-01 00:00:00 docs/numbers.txt
zipir: cut.tar: Truncated
$ echo $?
1
```

zipir does not extract archives.

## Exit status

- `0`: success, including the warnings above.
- `1`: the input or a file failed. Standard error names the file and the reason, for example `zipir: notes.txt.gz: CrcMismatch`, and only the reason for standard input:
  - the input is corrupt, truncated, or has trailing data;
  - a file could not be read or written;
  - a file of 128 KiB or more changed size while it was compressed to zstd (`InputSizeChanged`);
  - a `tar create` path is absolute or has a `..` component (`UnsafePath`);
  - the input has 0 or 1 bytes, which is read as gzip and is `Truncated`.
- `2`: an argument is wrong or missing, or `--format auto` could not recognize the input. Standard error names the wrong argument, or shows the help when one is missing. An x86-64 release binary also exits with `2`, and says so, on a CPU without the x86-64-v3 instruction set.
