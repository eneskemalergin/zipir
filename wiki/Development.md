# Development

## Layout

- `src/engine/`: the DEFLATE decoder and encoder shared by gzip, zlib, raw DEFLATE, and BGZF; `src/engine/zstd/` holds the zstd decoder and encoder.
- `src/stream/`: the `std.Io.Reader` and `std.Io.Writer` the gzip, zlib, raw DEFLATE, and BGZF decompressors and compressors are; zstd's are in `src/format/zstd.zig`.
- `src/format/`: gzip, zlib, raw DEFLATE, BGZF, and zstd.
- `src/archive/`: tar.
- `src/kernel/`: CRC-32, Adler-32, the DEFLATE decode loop, and match copies, with their CPU-specific paths.
- `src/cli/`: the `zipir` command.
- `tests/`: the public contract tests and their fixtures, kept quick: under 250 ms a test and 3 s a test binary in Debug.
- `validation/`: the long and heavy checks, as their own package; not part of the source package (its `README.md`).
- `integration/package-consumer/`: an outside package that depends on zipir by path and tests the public module.
- `tools/` and `bench/`: the peer comparison and the published benchmark report.

## Tests

```sh
zig fmt --check src tests build.zig tools/build.zig tools/zig integration validation
zig build test --summary all
zig build test -Doptimize=ReleaseFast --summary all
zig build test -Dkernel-backend=portable --summary all
zig build test -Dcpu=baseline --summary all
zig build test -Dcpu=x86_64_v3 --summary all
cd integration/package-consumer && zig build test --summary all
```

The long checks run from `validation/`: `zig build check` builds them and runs their seeds in seconds, and `-Dbudget=full` runs the contract suites with every long property at the size it was written for, which `tests/` bounds to stay quick.

Every test is named `[type] - [target]: behavior`, for example `[failure] - [gzip decompressor]: ...`, with the type one of `unit`, `edge`, `failure`, `property`, `fuzz`, `regression`, `integration`, or `cli`.

## CI

Each push to `main` or `dev` and each pull request runs one graph. A quick job checks formatting, scripts, and the version, and decides from the changed files what else must run; documentation-only changes skip the tests. Then, in parallel: the tests on Linux and macOS for x86-64 and ARM64 (with the `validation/` seed pass on Linux x86-64), the source package (built, fetched into a fresh project, and tested there), and, when workflows change, `actionlint` and `zizmor`.

## Releases

`zig build source` writes `zipir-VERSION-source.tar.gz`: every path in `build.zig.zon`'s `.paths`, archived by zipir's own tar writer so the same tree gives the same bytes.

A release is a tag `vX.Y.Z` on `main`'s head; nothing else starts one. The tag must match the version in `build.zig.zon` and `src/root.zig` and have a `CHANGELOG.md` entry, and `main`'s own CI run on that commit must have passed. The release workflow then runs the whole CI graph again on the tagged commit without caches, and any failure stops it before anything is published. It packages and smoke-tests a binary on each system, and publishes the source package, the four binaries, `SHA256SUMS`, and build attestations with the changelog entry as notes.

## Conventions

- Zig source carries one comment: the `//!` module statement at the top of each file, which holds every contract the code cannot show. There are no `//` or `///` comments.
- Commit messages are one line, `type: subject`, 60 characters or less: `feat`, `fix`, `perf`, `refactor`, `test`, `docs`, `style`, `chore`, `bench`, `build`, or `ci`.
- Windows is not a supported platform; please do not send changes for it.
