#!/usr/bin/env python3
"""Record files for qualifying a tool's records mode (tools/peers.tsv, records).

A record file holds items, each a u32 little-endian length followed by that many bytes.

    python3 -I tools/records.py make PLAIN OUT          items of 0, 1, 100, 4096 bytes and the rest, cut from PLAIN
    python3 -I tools/records.py encode FORMAT IN OUT    every item compressed by the format's reference
    python3 -I tools/records.py verify FORMAT PACKED IN every item of PACKED decoded by the reference equals IN's

FORMAT is zlib, deflate, zstd, lz4 or snappy. The references are Python's zlib (raw DEFLATE with wbits -15) and the
pinned `zstd-cli`, `lz4-cli` and `snzip` in tools/bin. Exit status 1 names the first item that differs or does not
decode.
"""

import struct
import subprocess
import sys
import zlib
from pathlib import Path

BIN = Path(__file__).resolve().parent / "bin"
COMPRESS = {"zstd": ["zstd-cli", "-q", "-3", "--check", "-c"], "lz4": ["lz4-cli", "-q", "-1", "-c"],
            "snappy": ["snzip", "-c", "-t", "framing2"]}
DECOMPRESS = {"zstd": ["zstd-cli", "-d", "-q", "-c"], "lz4": ["lz4-cli", "-d", "-q", "-c"],
              "snappy": ["snzip", "-d", "-c", "-t", "framing2"]}


def run(command, item, check=False):
    return subprocess.run([str(BIN / command[0]), *command[1:]], input=item, capture_output=True, check=check)


def read(path):
    data, out, at = Path(path).read_bytes(), [], 0
    while at < len(data):
        if len(data) - at < 4:
            raise SystemExit(f"{path}: item {len(out)}: record length cut short")
        n = struct.unpack_from("<I", data, at)[0]
        if len(data) - at - 4 < n:
            raise SystemExit(f"{path}: item {len(out)}: record body cut short")
        out.append(data[at + 4:at + 4 + n])
        at += 4 + n
    return out


def write(path, items):
    Path(path).write_bytes(b"".join(struct.pack("<I", len(x)) + x for x in items))


def compress(fmt, item):
    if fmt == "zlib":
        return zlib.compress(item, 6)
    if fmt == "deflate":
        c = zlib.compressobj(6, zlib.DEFLATED, -15)
        return c.compress(item) + c.flush()
    return run(COMPRESS[fmt], item, check=True).stdout


def decompress(fmt, item):
    if fmt in ("zlib", "deflate"):
        d = zlib.decompressobj(15 if fmt == "zlib" else -15)
        out = d.decompress(item) + d.flush()
        if not d.eof or d.unused_data:
            raise ValueError("the stream does not end exactly at the item's end")
        return out
    r = run(DECOMPRESS[fmt], item)
    if r.returncode != 0:
        raise ValueError(r.stderr.decode(errors="replace").strip()[:120])
    return r.stdout


def main():
    cmd, args = (sys.argv[1], sys.argv[2:]) if len(sys.argv) > 1 else ("", [])
    if cmd == "make" and len(args) == 2:
        plain = Path(args[0]).read_bytes()
        cuts, items, at = (0, 1, 100, 4096), [], 0
        for n in cuts:
            items.append(plain[at:at + n])
            at += n
        items.append(plain[at:])
        write(args[1], items)
    elif cmd == "encode" and len(args) == 3:
        write(args[2], [compress(args[0], x) for x in read(args[1])])
    elif cmd == "verify" and len(args) == 3:
        packed, want = read(args[1]), read(args[2])
        if len(packed) != len(want):
            raise SystemExit(f"{len(packed)} items for {len(want)}")
        for i, (c, p) in enumerate(zip(packed, want)):
            try:
                got = decompress(args[0], c)
            except ValueError as e:
                raise SystemExit(f"item {i}: the reference cannot decode it: {e}") from None
            if got != p:
                raise SystemExit(f"item {i}: the reference decodes it to other bytes")
    else:
        raise SystemExit(__doc__)


if __name__ == "__main__":
    main()
