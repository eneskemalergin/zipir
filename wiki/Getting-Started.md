# Getting started

One small file, one command at a time, with what each command prints, captured from a real run. zipir needs Zig 0.16 or 0.17 and nothing else:

```console
$ zig version
0.16.0
```

<!-- run: skip builds the repository, which the page's scratch folder does not hold -->
```console
$ zig build --release=fast
$ ./zig-out/bin/zipir --version
zipir 0.6.0
```

The build targets the CPU it runs on. For a binary that runs on any x86-64 and still picks the fast kernels at run time, add `-Dcpu=baseline`; [Platforms and acceleration](Platforms-and-Acceleration) explains the choice. The commands below assume `zipir` is on your `PATH`.

## A first round trip

Save this as `notes.txt`:

<!-- file: notes.txt -->
```text
Raw DEFLATE has no header, so nothing can recognize it.
gzip, zlib, BGZF and zstd all start with bytes that say what they are.
```

```console
$ zipir compress notes.txt > notes.txt.gz
$ wc -c notes.txt notes.txt.gz
127 notes.txt
125 notes.txt.gz
252 total
$ zipir test notes.txt.gz
$ zipir decompress notes.txt.gz
Raw DEFLATE has no header, so nothing can recognize it.
gzip, zlib, BGZF and zstd all start with bytes that say what they are.
```

`compress` wrote gzip at the `even` preset, and `test` checked the whole stream and printed nothing, which is what success looks like. `decompress` found the format by itself: gzip, BGZF, zlib, zstd, LZ4 and Snappy each start with bytes that say what they are, so `--format` is only needed to choose what `compress` writes, or to read raw DEFLATE.

## When the input is wrong

Cut the compressed file short and test it again:

```console
$ head -c 30 notes.txt.gz > cut.gz
$ zipir test cut.gz
zipir: cut.gz: Truncated
$ echo $?
1
$ zipir decompress notes.txt
zipir: notes.txt: unknown input format; use --format
$ echo $?
2
```

A damaged gzip, zlib, BGZF, zstd, LZ4 or Snappy stream exits with status 1 and names the check that failed; raw DEFLATE has no check, so damage that still decodes goes unnoticed. A file of two bytes or more whose first bytes match no format's signature exits with status 2, because nothing says which format to decode; the [command line](Command-Line#exit-status) page has every status zipir sets.

## Other formats

`--format` chooses what `compress` writes, and the preset flags how hard it works:

```console
$ zipir compress --format zstd --dense notes.txt > notes.zst
$ zipir compress --format zlib --fast notes.txt > notes.zlib
$ wc -c notes.zst notes.zlib
115 notes.zst
113 notes.zlib
228 total
$ zipir decompress notes.zst
Raw DEFLATE has no header, so nothing can recognize it.
gzip, zlib, BGZF and zstd all start with bytes that say what they are.
```

LZ4 and Snappy trade size for speed, and are the fastest to read back:

```console
$ zipir compress --format lz4 notes.txt > notes.lz4
$ zipir compress --format snappy notes.txt > notes.sz
$ zipir test notes.lz4
$ zipir test notes.sz
```

The three presets mean the same in every format; [Presets](Presets) says what each one promises.

## BGZF and its index

BGZF cuts a stream into blocks of at most 64 KiB that each decode alone, which is what lets genomics tools jump into the middle of a file. A file of 40,000 numbered lines makes four of them:

```console
$ seq 1 40000 > numbers.txt
$ zipir compress --format bgzf numbers.txt > numbers.txt.gz
$ zipir bgzf index numbers.txt.gz
$ wc -c numbers.txt numbers.txt.gz numbers.txt.gz.gzi
228894 numbers.txt
 84217 numbers.txt.gz
    56 numbers.txt.gz.gzi
313167 total
```

`bgzf index` wrote `numbers.txt.gz.gzi`, the index `bgzip -r` writes; [Formats and limits](Formats-and-Limits#bgzf) draws these blocks and their index.

## A tar archive

```console
$ mkdir project
$ cp notes.txt numbers.txt project/
$ zipir tar create project > project.tar.gz
$ zipir tar list project.tar.gz
drwxr-xr-x 0 1970-01-01 00:00:00 project/
-rw-r--r-- 127 1970-01-01 00:00:00 project/notes.txt
-rw-r--r-- 228894 1970-01-01 00:00:00 project/numbers.txt
```

zipir lists, tests and creates archives but does not extract them; the [command line](Command-Line#tar) page has the rules `tar create` follows.

## Where next

- [Command line](Command-Line): every command and option, how `--format auto` decides, and the exit statuses.
- [Library guide](Library-Guide): the same work from Zig code, with workspaces you own.
- [Development](Development): the test commands CI and releases run.
