# Development

This page maps the code, the tests and the wiki onto each other, so a change to one can find the others.

## Layout

- `src/engine/`: the DEFLATE decoder and encoder shared by gzip, zlib, raw DEFLATE, and BGZF; `zstd/`, `lz4/`, and `snappy/` in it hold the decoders and encoders of those formats, and `search.zig` and `search/` the match searches that LZ4 and Snappy share.
- `src/stream/`: the `std.Io.Reader` and `std.Io.Writer` the gzip, zlib, raw DEFLATE, and BGZF decompressors and compressors are; those of zstd, LZ4, and Snappy are in `src/format/`.
- `src/format/`: gzip, zlib, raw DEFLATE, BGZF, zstd, LZ4, and Snappy.
- `src/archive/`: tar.
- `src/kernel/`: the checksums and the decode loops of DEFLATE and Snappy with their CPU-specific paths, and the match copies.
- `src/cli/`: the `zipir` command.
- `tests/`: the public contract tests and their fixtures, kept quick: under 250 ms a test, 3 s a suite file, and 10 s for all of them in Debug.
- `validation/`: the long and heavy checks, as their own package; not part of the source package (its `README.md`).
- `integration/package-consumer/`: an outside package that depends on zipir by path and tests the public module.
- `tools/` and `bench/`: the peer comparison and the published benchmark report.

## Tests

<!-- run: skip runs the repository's own builds and tests -->
```console
$ zig fmt --check src tests build.zig tools/build.zig tools/zig integration validation
$ zig build test --summary all
$ zig build test --release=fast --summary all
$ zig build test -Dkernel-backend=portable --summary all
$ zig build test -Dcpu=baseline --summary all
$ zig build test -Dcpu=x86_64_v3 --summary all
$ cd integration/package-consumer && zig build test --summary all
```

The source builds with Zig 0.16 and 0.17 and has no code for one of them alone, except in `build.zig`. Work, CI on every push, releases and benchmarks use 0.16.0. Format with it too: the formatter of 0.17 writes casts that 0.16 does not know. Before a release, every test also runs with 0.17.1, and the command it builds has to write the same bytes at about the same speed.

While you work on one part, `zig build test-deflate`, `test-zstd`, `test-lz` (LZ4 and Snappy), `test-cli`, or `test-unit` builds and runs only its program. Every test program carries the standard library, so one takes 15 to 40 MB in Debug, and Zig keeps each one it ever built in `.zig-cache`. When nothing is building, you can delete that folder.

The long checks run from `validation/`: `zig build check` builds them and runs their seeds in seconds, and `-Dbudget=full` runs the contract suites with every long property at the size it was written for, which `tests/` bounds to stay quick.

Every test is named `[type] - [target]: behavior`, for example `[failure] - [gzip decompressor]: ...`, with the type one of `unit`, `edge`, `failure`, `property`, `fuzz`, `regression`, `integration`, or `cli`.

## The wiki

`wiki/` holds these pages and, in `wiki/assets/`, each figure as a light and a dark PNG. `.github/scripts/wiki_figures.py` draws the figures from the values the pages show, on GitHub's page colours with every mark coloured from the project palette (`assets/palette.json`), and `.github/scripts/wiki_check.sh` (run by CI before the wiki is published) checks that every page link and every image resolves. Each `console` block is a real run of the command against the files its page writes; a block that cannot run in a scratch folder (a build, a network fetch) says why above it.

## CI

Each push to `main` or `dev` and each pull request runs one graph. A quick job checks formatting, scripts, and the version, and decides from the changed files what else must run; documentation-only changes skip the tests. Then, in parallel: the tests on Linux and macOS for x86-64 and ARM64 (with the `validation/` seed pass on Linux x86-64), the source package (built, fetched into a fresh project, and tested there), and, when workflows change, `actionlint` and `zizmor`. Pull requests to `main`, releases, and runs started by hand also test with Zig 0.17.

## Releases

`zig build source` writes `zipir-VERSION-source.tar.gz`: every path in `build.zig.zon`'s `.paths`, archived by zipir's own tar writer so the same tree gives the same bytes.

A release is a tag `vX.Y.Z` on `main`'s head; nothing else starts one. The tag must match the version in `build.zig.zon` and `src/root.zig` and have a `CHANGELOG.md` entry, and `main`'s own CI run on that commit must have passed. The release workflow then runs the whole CI graph again on the tagged commit without caches, and any failure stops it before anything is published. It packages and smoke-tests a binary on each system, and publishes the source package, the four binaries, `SHA256SUMS`, and build attestations with the changelog entry as notes.

## Conventions

- Zig source carries one comment: the `//!` module statement at the top of each file, which holds every contract the code cannot show. There are no `//` or `///` comments.
- Commit messages are one line, `type: subject`, 60 characters or less: `feat`, `fix`, `perf`, `refactor`, `test`, `docs`, `style`, `chore`, `bench`, `build`, or `ci`.
- Windows is not a supported platform; please do not send changes for it.
