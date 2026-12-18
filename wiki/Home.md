# zipir

zipir is a streaming compression library and command for Zig 0.16 and 0.17: gzip, zlib, raw DEFLATE, BGZF, zstd, LZ4, and Snappy, compressed and decompressed, plus tar archives read and written through all of them but raw DEFLATE, or plain.

Every `Decompressor` reads through a `std.Io.Reader` and every `Compressor` writes through a `std.Io.Writer`, their `reader` and `writer` fields. Each works in a fixed workspace the caller owns, allocates nothing, and starts no threads, so memory does not grow with input size, and a program can run as many streams in parallel as its memory allows, each in its own workspace.

## At a glance

| Format      | Read | Write | Whole stream in memory | Random access |
| ----------- | :--: | :---: | ---------------------- | ------------- |
| gzip        | yes  |  yes  | `SliceDecoder`         | no            |
| zlib        | yes  |  yes  | `SliceDecoder`         | no            |
| raw DEFLATE | yes  |  yes  | `SliceDecoder`         | no            |
| BGZF        | yes  |  yes  | `BlockDecoder`, a block | `.gzi` index |
| zstd        | yes  |  yes  | `SliceDecoder`         | no            |
| LZ4         | yes  |  yes  | `SliceDecoder`         | no            |
| Snappy      | yes  |  yes  | `SliceDecoder`         | no            |
| tar         | list, test | create | no              | no            |

LZ4 and Snappy are their frame formats, `.lz4` and `.sz` files; the library also reads and writes the bare blocks of both that other formats hold. In the command, tar travels inside any of these formats but raw DEFLATE, or plain; in the library, inside any reader and writer. Every compressor has the same three [presets](Presets), `fast`, `even` and `dense`.

## Start here

- [Getting started](Getting-Started): build the command and walk one file through every format.
- [Presets](Presets): what `fast`, `even` and `dense` promise, and what each is compared with.
- [Command line](Command-Line): every command, `--format auto`, BGZF indexes, tar, and exit statuses.
- [Library guide](Library-Guide): add zipir as a dependency, then read and write every format.
- [API reference](API): every public name, option, and error.

## Reference

- [Formats and limits](Formats-and-Limits): what each format checks, rejects, and bounds.
- [Platforms and acceleration](Platforms-and-Acceleration): supported systems, CPU kernels, and build options.
- [Benchmarking](Benchmarking): the published report, its method, and its peers.
- [Development](Development): repository layout, tests, CI, releases, and conventions.

## What comes next

- Smaller gzip, zlib, raw DEFLATE and BGZF output at the same or lower cost, with `dense` choosing between a match and its literals by their cost in bits (planned for 0.7.0).
- Every supported system, Linux and macOS on x86-64 and ARM64, given the same long tests and published speed measurements that Linux x86-64 has today (planned for 0.8.0).
- Recover the few percent of speed that gzip, zlib, and raw DEFLATE compression gave up for the writer interface in 0.2.0.
