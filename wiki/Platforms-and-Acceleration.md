# Platforms and acceleration

## Supported systems

zipir supports Linux and macOS on x86-64 and ARM64. CI builds and tests all four on their own runners, and every [release](https://github.com/eneskemalergin/zipir/releases) has a command binary for each, in an archive named `zipir-VERSION-SYSTEM.tar.gz`, where the system is `linux-x86_64`, `linux-aarch64`, `macos-x86_64`, or `macos-aarch64`.

The x86-64 command binaries of a release are built for the x86-64-v3 instruction set (AVX2, BMI2, FMA): Intel Core processors since Haswell (2013) and AMD processors since Excavator (2015). Older CPUs lack it, and so do some Intel Pentium, Celeron, and Atom models sold later. On a CPU without it the Linux binary prints one line and exits with status 2; the macOS binary has no such check. Build zipir from source there: a source build targets the CPU you build on, and the library has no minimum beyond x86-64.

zipir needs a 64-bit, little-endian CPU, as those two are. A build for another one, such as s390x or 32-bit x86, stops with an error.

Windows is not supported. I would like to support it properly, but keeping native Windows builds reliable takes more time than I can justify, and I would rather say so than publish something I cannot support well. WSL with the Linux build may work; I have not tested it.

## CPU kernels

Every engine is portable Zig on every system. Three checksums and two decode loops have faster paths:

| Kernel              | x86-64            | ARM64                       |
| ------------------- | ----------------- | --------------------------- |
| CRC-32 (gzip, BGZF) | PCLMUL fold       | ARMv8 CRC, when the target has it |
| CRC-32C (Snappy)    | SSE4.2 and PCLMUL | ARMv8 CRC and AES, when the target has both |
| Adler-32 (zlib)     | AVX2              | portable                    |
| DEFLATE decode loop | BMI2 build        | portable                    |
| Snappy decode loop  | AVX2 build        | NEON, on every CPU          |

```mermaid
flowchart LR
    k[a kernel<br/>is called] -- "-Dkernel-backend=portable" --> port([portable twin])
    k -- "x86-64, the build target<br/>has the feature" --> built([fast kernel,<br/>compiled in])
    k -- "x86-64, the build target<br/>lacks the feature" --> cpu[CPUID, asked once<br/>per process]
    cpu -- "the CPU has it" --> run([fast kernel,<br/>chosen at run time])
    cpu -- "the CPU lacks it" --> port
    k -- "ARM64, the Snappy loop, or a CRC<br/>whose features the build target has" --> built
    k -- "ARM64, anything else" --> port
    classDef ok fill:#116329,stroke:#4ac26b,color:#ffffff
    class port,built,run ok
    linkStyle default stroke:#8b949e
```

<p align="center"><sub><b>Figure 1.</b> How each kernel is chosen. On x86-64 a build for the oldest CPU still reaches the fast kernels, through one CPU check per process; on ARM64 only the build target decides, and only the two CRCs depend on it: NEON, which the Snappy loop uses, is part of every ARM64 CPU.</sub></p>

On x86-64, a kernel whose feature the build target already has is compiled in; otherwise zipir asks the CPU once which features it has and picks each kernel from the answer, so one binary is fast on a new CPU and still correct on an old one. On ARM64 the choice is made when the program is built: a build for a CPU with the CRC and AES extensions, such as any Apple silicon Mac, uses the instructions; a build for the generic ARM64 baseline uses the portable path. Every accelerated kernel keeps a portable twin, and tests check each against an independent reference.

Acceleration is x86-64 first: every speed number I publish is from Linux x86-64 with AVX2.

## Build options

- The default build targets the CPU you build on.
- `-Dcpu=baseline` targets the oldest CPU of the architecture. On x86-64 the binary still picks every fast kernel at run time; the ARM64 release binaries are built this way.
- `-Dcpu=x86_64_v3` is what the x86-64 release binaries use. Adler-32 and the decode loops are compiled in, and the rest of the library uses the newer instructions throughout. The two CRCs are still picked at run time, because the set does not include PCLMUL. On Linux the command checks the CPU when it starts.
- `-Dkernel-backend=portable` forces every kernel onto its portable path, for testing or for comparing speed. A dependent passes it as `.@"kernel-backend" = .portable`.
- `--release=fast` is the release mode; it also strips the command. A program that depends on zipir passes its own `optimize` value, whose name for this mode is `ReleaseFast` in Zig 0.16 and `fast` in 0.17.

## Threads and memory

The library starts no threads and allocates nothing while it compresses or decompresses; the command allocates the workspaces its job needs before it starts. Each stream lives in one fixed workspace, so a program can run as many streams in parallel as it has cores and memory for, each on its own workspace.
