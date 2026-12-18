#!/usr/bin/env python3
"""Build, list and check the zipir benchmark corpus in the data directory (paths.DATA).

    python3 -I bench/lib/build.py list  [--tier T[,T...]]
    python3 -I bench/lib/build.py build [--tier T[,T...]] [--jobs N]
    python3 -I bench/lib/build.py check [--tier T[,T...]] [--jobs N]
    python3 -I bench/lib/build.py prune [--delete]
    python3 -I bench/lib/build.py compare REAL OTHER [--size 16M]

`list` prints what the tiers hold and builds nothing. `build` makes what is missing or stale and
checks every compressed file as it writes it. `check` decodes every compressed file of the tiers
again with its reference decoder and compares it with its plaintext. `prune` lists (or deletes) the
files this script made that no tier plans any more. `compare` prints the ratios of two inputs under
every dev encoder: how close a look-alike generator comes to the data it imitates.

Tiers (default dev):
    smoke  every shape cut to 64 KiB, small-item sets of 64 KiB, the middle lane per format
    dev    every shape cut to 4 MiB, sets of 1 MiB, the dev encoders of encoders.tsv
    bench  public core shapes at their shape cut, their ladders, public sets of 4 MiB, every encoder
    full   every shape at 64 KiB, 4 MiB and its shape cut, every ladder, sets of 4 MiB, every encoder

Manifests (tab-separated, `#` comments, in bench/corpus/; local rows, data outside the repository, in
local-shapes.tsv and local-sets.tsv in the data directory): shapes.tsv (one row per shape and where its bytes come
from), sets.tsv (sets of small independent items), encoders.tsv (which pinned peer writes the decode
inputs of each format, at which lanes).

Outputs, all under the data directory:
    plain/ID                  a shape's master: its shape cut
    plain/ID.ladder           the top of its scaling ladder, made only for the tiers with ladders
    views/ID/SIZE             a prefix of a master (a reflinked copy cut short; no disk cost on btrfs)
    sets/ID/ITEM-CAP.rec      a set: each item a u32 little-endian length, then its bytes
    enc/FMT/ID/SIZE.ENC-LEVEL.EXT  a plaintext compressed by a pinned peer, checked when written
    index.tsv                 every usable file: shape, size, roles, format, encoder, level, lane, ratio, entropy
    built.tsv                 each file's recipe; a recipe holds its inputs' recipes, so a changed
                              source, manifest row, generator or peer binary remakes everything after it

Run it under a cap: systemd-run --user --scope -q -p CPUQuota=400% -p MemoryMax=2G python3 -I build.py build --jobs 4
"""

import argparse
import base64
import collections
import concurrent.futures
import contextlib
import fcntl
import gzip
import hashlib
import math
import os
import random
import re
import struct
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import zlib
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from paths import BIN, DATA, MANIFESTS, PEERS, ROOT, TOOLCHAINS  # noqa: E402
GNU_GZIP = Path("/usr/bin/gzip")
CHUNK = 1 << 20
ENTROPY_MAX = 16 << 20  # entropy is computed for plaintexts up to this size
TIMEOUT = 1800
SAVE_EVERY = 5.0  # seconds between saves of built.tsv during a pass

TIERS = {
    "smoke": {"rows": "all", "views": ("64K",), "ladder": False, "set_cap": 64 << 10},
    "dev": {"rows": "all", "views": ("4M",), "ladder": False, "set_cap": 1 << 20},
    "bench": {"rows": "public-core", "views": ("cut",), "ladder": True, "set_cap": 4 << 20},
    "full": {"rows": "all", "views": ("64K", "4M", "cut"), "ladder": True, "set_cap": 4 << 20},
}
MAX_SET_CAP = max(t["set_cap"] for t in TIERS.values())

EXT = {"gzip": "gz", "zlib": "zlib", "deflate": "deflate", "bgzf": "gz", "zstd": "zst", "lz4": "lz4", "snappy": "sz"}


# Sizes --------------------------------------------------------------------------------------------


def parse_size(text):
    """'16M' -> 16 MiB, '64K', '256', '-' -> None (the whole source)."""
    if text in ("-", ""):
        return None
    m = re.fullmatch(r"(\d+)([KMG]?)", text)
    if not m:
        raise ValueError(f"bad size {text!r}")
    return int(m.group(1)) << {"": 0, "K": 10, "M": 20, "G": 30}[m.group(2)]


def size_label(n):
    for shift, unit in ((30, "G"), (20, "M"), (10, "K")):
        if n >= 1 << shift and n % (1 << shift) == 0:
            return f"{n >> shift}{unit}"
    return str(n)


def ladder_sizes(top):
    """Powers of 4 from 64 bytes to top."""
    sizes, n = [], 64
    while n <= top:
        sizes.append(n)
        n *= 4
    return sizes


# Manifests ----------------------------------------------------------------------------------------


def read_tsv(path):
    rows, header = [], None
    for line in path.read_text().splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        cells = line.split("\t")
        if header is None:
            header = cells
            continue
        if len(cells) != len(header):
            raise SystemExit(f"{path.name}: {len(cells)} cells, header has {len(header)}: {line!r}")
        rows.append(dict(zip(header, cells)))
    return rows


def by_id(path):
    rows = read_tsv(path)
    out = {r["id"]: r for r in rows}
    if len(out) != len(rows):
        dup = [k for k, v in collections.Counter(r["id"] for r in rows).items() if v > 1]
        raise SystemExit(f"{path.name}: duplicate ids {dup}")
    return out


def merged(name):
    """A manifest's public rows (bench/corpus/NAME) and, when the data directory holds one, its local rows
    (DATA/local-NAME): data outside the repository, used in development and never published."""
    out = by_id(MANIFESTS / name)
    local = DATA / f"local-{name}"
    if local.exists():
        extra = by_id(local)
        both = sorted(set(out) & set(extra))
        if both:
            raise SystemExit(f"{local}: ids also in {MANIFESTS / name}: {both}")
        out.update(extra)
    return out


def source_path(text):
    """A source path: `toolchain:REST` inside a pinned toolchain (paths.TOOLCHAINS), else relative to the repository."""
    if text.startswith("toolchain:"):
        return TOOLCHAINS / text.split(":", 1)[1]
    p = Path(os.path.expanduser(text))
    return p if p.is_absolute() else ROOT / p


def load_peers():
    """(tool -> {format, levels, lanes}, lane names) from tools/peers.tsv. The lane names are its
    columns between `levels` and `decode` (first level, middle, sweet spot), whatever they are called."""
    rows = read_tsv(PEERS)
    keys = list(rows[0])
    names = tuple(keys[keys.index("levels") + 1:keys.index("decode")])
    if len(names) != 3:
        raise SystemExit(f"tools/peers.tsv: expected three lane columns between levels and decode, found {names}")
    peers = {}
    for row in rows:
        m = re.fullmatch(r"(-?\d+)-(-?\d+)", row["levels"])
        if m:
            levels = [str(v) for v in range(int(m.group(1)), int(m.group(2)) + 1)]
        elif row["levels"] == "-":
            levels = []  # decode-only
        else:
            levels = row["levels"].split()
        peers[row["tool"]] = {"format": row["format"], "levels": levels, "lanes": {n: row[n] for n in names}}
    return peers, names


class Manifest:
    def drop_missing_sources(self):
        """Rows whose source file is gone: a public one stops (fetch it again), a local one is left out of
        every tier, with its id in the returned list, so the rest of the corpus still builds."""
        missing = []
        for table, name in ((self.shapes, "shape"), (self.sets, "set")):
            for key, r in list(table.items()):
                if r["kind"] in ("gen", "cut") or source_path(r["source"]).exists():
                    continue
                if r["vis"] == "public":
                    raise SystemExit(f"{name} {key}: source {r['source']} is missing; tools/corpus.sh fetches it")
                missing.append(f"{name} {key} ({r['source']})")
                del table[key]
        if missing:
            print(f"left out, source missing: {'; '.join(missing)}", file=sys.stderr)
        return missing

    def __init__(self):
        self.shapes = merged("shapes.tsv")
        self.sets = merged("sets.tsv")
        self.encoders = read_tsv(MANIFESTS / "encoders.tsv")
        self.peers, self.lane_names = load_peers()
        self.peers_records = {r["tool"]: r["records"] for r in read_tsv(PEERS)}
        self.middle = self.lane_names[1]
        self.missing = self.drop_missing_sources()
        for r in self.shapes.values():
            r["cut_n"], r["ladder_n"] = parse_size(r["cut"]), parse_size(r["ladder"])
            if r["kind"] not in EXTRACT:
                raise SystemExit(f"shape {r['id']}: unknown kind {r['kind']}")
            if r["kind"] == "gen" and r["cut_n"] is None:
                raise SystemExit(f"shape {r['id']}: a generator never ends, so it needs a cut")
            if r["kind"] == "gen" and r["source"] not in GENERATORS:
                raise SystemExit(f"shape {r['id']}: no generator {r['source']}")
            if r["ladder_n"] is not None and (r["cut_n"] is None or r["ladder_n"] <= r["cut_n"]):
                raise SystemExit(f"shape {r['id']}: a ladder needs a cut, and a top above it")
        for s in self.sets.values():
            if s["kind"] == "cut" and s["source"] not in self.shapes:
                raise SystemExit(f"set {s['id']}: no shape {s['source']}")
            if s["kind"] != "cut" and s["kind"] not in SET_SOURCES:
                raise SystemExit(f"set {s['id']}: unknown kind {s['kind']}")
        for e in self.encoders:
            peer = self.peers.get(e["encoder"])
            if peer is None or peer["format"] != e["format"]:
                raise SystemExit(f"encoders.tsv: {e['encoder']} is not a {e['format']} peer in tools/peers.tsv")
            if e["items"] != "only" and e["encoder"] not in ENCODE:
                raise SystemExit(f"encoders.tsv: no command line for {e['encoder']}")
            if e["items"] in ("yes", "only") and self.peers_records.get(e["encoder"]) != "yes":
                raise SystemExit(f"encoders.tsv: {e['encoder']} writes item sets, but tools/peers.tsv gives it no "
                                 "compress-records mode")
            self.levels(e)

    def levels(self, e):
        """[(level, lane)] for one encoders.tsv row. Lanes and the allowed levels come from
        tools/peers.tsv, whose level lists stop at each peer's sweet spot."""
        peer, out = self.peers[e["encoder"]], []
        for item in e["levels"].split(","):
            for name in self.lane_names if item == "lanes" else (item,):
                level = peer["lanes"].get(name, name)
                if level not in peer["levels"]:
                    raise SystemExit(f"encoders.tsv: {e['encoder']} level {level} is not in its peers.tsv levels")
                lane = next((k for k, v in peer["lanes"].items() if v == level), "other")
                out.append((level, lane))
        return list(dict.fromkeys(out))

    def rows_for(self, tier):
        rule = TIERS[tier]["rows"]
        return [r for r in self.shapes.values() if rule == "all" or (r["vis"] == "public" and r["core"] == "yes")]

    def sets_for(self, tier):
        rule = TIERS[tier]["rows"]
        return [s for s in self.sets.values()
                if tier in s["tiers"].split(",") and (rule == "all" or s["vis"] == "public")]


# Plan ---------------------------------------------------------------------------------------------


class Item:
    """One file to make: its path, its recipe (which holds its inputs' recipes), its inputs, and how
    to make it. roles says what the file is to a harness: the shape's cut, a ladder rung, a tier view."""

    def __init__(self, kind, path, recipe, make, deps=(), meta=None):
        self.kind, self.path, self.recipe, self.make, self.deps = kind, path, recipe, make, deps
        self.meta = meta or {}
        self.roles = set()


def stamp(path):
    st = path.stat()
    return f"{st.st_size}:{st.st_mtime_ns}"


_tool_stamps = {}


def tool_stamp(tool):
    if tool not in _tool_stamps:
        _tool_stamps[tool] = stamp((BIN / tool).resolve())
    return _tool_stamps[tool]


def source_recipe(row):
    if row["kind"] == "gen":
        return f"gen-v{GENERATORS[row['source']][1]}"
    return stamp(source_path(row["source"]))


def master_item(row, ladder=False):
    """The shape's cut (plain/ID), or the top of its ladder (plain/ID.ladder)."""
    length = row["ladder_n"] if ladder else row["cut_n"]
    name = row["id"] + (".ladder" if ladder else "")
    recipe = "|".join(("plain", row["kind"], row["source"], row["member"], row["offset"], str(length), source_recipe(row)))
    return Item("plain", DATA / "plain" / name, recipe, lambda out: extract(row, length, out),
                meta={"row": row, "size": length})


def built_size(item, state):
    """Bytes of a master: known from the manifest, or from built.tsv once it is made."""
    if item.meta.get("size") is not None:
        return item.meta["size"]
    rec = state.get(str(item.path))
    return int(rec["bytes"]) if rec and rec["recipe"] == item.recipe else None


def view_item(row, master, n):
    path = DATA / "views" / row["id"] / size_label(n)
    return Item("view", path, f"view|{n}|{master.recipe}", lambda out: cut_view(master.path, out, n),
                deps=(master,), meta={"row": row, "size": n})


def encode_item(row, plain, label, e, level, lane):
    fmt, enc = e["format"], e["encoder"]
    path = DATA / "enc" / fmt / row["id"] / f"{label}.{enc}-{level}.{EXT[fmt]}"
    return Item("enc", path, f"enc|{fmt}|{enc}|{level}|{tool_stamp(enc)}|{plain.recipe}",
                lambda out: encode(fmt, enc, level, plain.path, out), deps=(plain,),
                meta={"row": row, "fmt": fmt, "enc": enc, "level": level, "lane": lane, "plain": plain})


def encode_set_item(s, set_file, e, level, lane):
    """A small-item set compressed item by item (compress-records): the decode input of an items batch."""
    fmt, enc = e["format"], e["encoder"]
    label = f"{set_file.meta['item']}-{size_label(set_file.meta['cap'])}"
    path = DATA / "enc" / fmt / "sets" / s["id"] / f"{label}.{enc}-{level}.rec"
    return Item("enc", path, f"encset|{fmt}|{enc}|{level}|{tool_stamp(enc)}|{set_file.recipe}",
                lambda out: encode_records(fmt, enc, level, set_file.path, out), deps=(set_file,),
                meta={"set": s, "fmt": fmt, "enc": enc, "level": level, "lane": lane, "plain": set_file})


def set_item(s, cap, size, master):
    if s["kind"] == "cut":
        path = DATA / "sets" / s["id"] / f"{size_label(size)}-{size_label(cap)}.rec"
        return Item("set", path, f"set|cut|{size}|{cap}|{master.recipe}",
                    lambda out: write_set(out, cut_items(master.path, size, cap)), deps=(master,),
                    meta={"set": s, "item": size_label(size), "cap": cap})
    src = source_path(s["source"])
    path = DATA / "sets" / s["id"] / f"natural-{size_label(cap)}.rec"
    return Item("set", path, f"set|{s['kind']}|{s['source']}|{s['member']}|{cap}|{stamp(src)}",
                lambda out: write_set(out, capped(natural_items(s["kind"], src, s["member"]), cap)),
                meta={"set": s, "item": "natural", "cap": cap})


def plan(man, tiers, state):
    """Every file the tiers need, in dependency order. Plaintexts whose size is not known yet (a whole
    source not yet made) are planned as views; run_build plans again once the masters exist."""
    items = {}

    def add(item, role=None):
        old = items.get(item.path)
        if old is None:
            items[item.path] = old = item
        elif old.recipe != item.recipe:
            raise SystemExit(f"two recipes for {rel(item.path)}:\n  {old.recipe}\n  {item.recipe}")
        if role:
            old.roles.add(role)
        return old

    def plaintext(row, cut, n):
        """The file holding the first n bytes of the shape: its cut master, a view of it, or a view
        of the ladder master; None past the ladder's top."""
        csize = built_size(cut, state)
        if n is None or (csize is not None and n >= csize and (row["ladder_n"] is None or n == csize)):
            return cut
        if csize is None or n < csize:
            return add(view_item(row, cut, n))
        if row["ladder_n"] is None or n > row["ladder_n"]:
            return None
        top = add(master_item(row, ladder=True))
        return top if n == row["ladder_n"] else add(view_item(row, top, n))

    for tier in tiers:
        spec = TIERS[tier]
        for row in man.rows_for(tier):
            cut = add(master_item(row), "cut")
            wanted = [(row["cut_n"] if v == "cut" else parse_size(v), "cut" if v == "cut" else f"view-{v}")
                      for v in spec["views"]]
            if spec["ladder"] and row["ladder_n"]:
                wanted += [(n, "ladder") for n in ladder_sizes(row["ladder_n"])]
            for n, role in wanted:
                p = plaintext(row, cut, n)
                if p is None:
                    continue
                p.roles.add(role)
                label = size_label(p.meta["size"]) if p.meta.get("size") is not None else "all"
                for e in man.encoders:
                    if tier not in e["tiers"].split(",") or (role == "ladder" and e["ladder"] != "yes") or e["items"] == "only":
                        continue
                    for level, lane in man.levels(e):
                        if role == "ladder" and lane != man.middle:
                            continue
                        add(encode_item(row, p, label, e, level, lane))
        set_encoders = [e for e in man.encoders if e["items"] in ("yes", "only") and tier in e["tiers"].split(",")]
        for s in man.sets_for(tier):
            if s["kind"] == "cut":
                master = add(master_item(man.shapes[s["source"]]))
                files = [add(set_item(s, spec["set_cap"], size, master)) for size in (parse_size(x) for x in s["member"].split(","))]
            else:
                files = [add(set_item(s, spec["set_cap"], None, None))]
            for f in files:
                for e in set_encoders:
                    for level, lane in man.levels(e):
                        add(encode_set_item(s, f, e, level, lane))
    return list(items.values())


# Masters: where a shape's bytes come from ---------------------------------------------------------


def take(chunks, offset, length):
    """Skip offset bytes of a chunk stream, then yield length bytes (all when length is None)."""
    for chunk in chunks:
        if offset:
            if len(chunk) <= offset:
                offset -= len(chunk)
                continue
            chunk, offset = chunk[offset:], 0
        if length is not None:
            if len(chunk) >= length:
                if length:
                    yield chunk[:length]
                return
            length -= len(chunk)
        yield chunk
    if length:
        raise ValueError(f"source ended {length} bytes short")


def read_chunks(f):
    while chunk := f.read(CHUNK):
        yield chunk


def src_file(row):
    with open(source_path(row["source"]), "rb") as f:
        yield from read_chunks(f)


def src_gzip(row):
    """gzip, multi-member gzip and BGZF: every member decoded in order."""
    with gzip.open(source_path(row["source"]), "rb") as f:
        yield from read_chunks(f)


def piped(argv, data=None):
    """The standard output of a command, in chunks; its exit status is checked when it ends, and
    stopping early kills it without an error."""
    p = subprocess.Popen([str(a) for a in argv], stdin=subprocess.PIPE if data is not None else subprocess.DEVNULL,
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if data is not None:
        def feed():
            with contextlib.suppress(BrokenPipeError):  # the command failed; its status says why
                p.stdin.write(data)
                p.stdin.close()
        threading.Thread(target=feed, daemon=True).start()
    done = False
    try:
        yield from read_chunks(p.stdout)
        done = True
    finally:
        p.stdout.close()
        if not done:
            p.kill()
        err = p.stderr.read().decode(errors="replace").strip()
        p.stderr.close()
        status = p.wait()
        if done and status != 0:
            raise ValueError(f"{Path(str(argv[0])).name} failed ({status}): {err}")


def src_zstd(row):
    return piped([BIN / "zstd-cli", "-d", "-c", "-q", "--", source_path(row["source"])])


def src_tar(row):
    """One regular member of a tar (any compression tarfile reads); read in memory, never extracted to disk."""
    with tarfile.open(source_path(row["source"]), "r:*") as t:
        for m in t:
            if m.name == row["member"]:
                if not m.isfile():
                    raise ValueError(f"{row['member']} is not a regular file")
                yield from read_chunks(t.extractfile(m))
                return
    raise ValueError(f"no member {row['member']}")


def src_gen(row):
    return GENERATORS[row["source"]][0](row["member"])


def open_maybe_gzip(path):
    return gzip.open(path, "rb") if path.suffix == ".gz" else open(path, "rb")


def src_b64(row):
    """The decoded arrays of every base64 element of an XML file, in file order. member is the
    element name (`binary` for mzML, `data` for PRIDE XML), with `+zlib` when each array is zlib."""
    tag, _, codec = row["member"].partition("+")
    start = b"<" + tag.encode()
    pattern = re.compile(rb"<%s(?:\s[^>]*)?>([^<]*)</%s>" % (tag.encode(), tag.encode()))
    buf = b""
    with open_maybe_gzip(source_path(row["source"])) as f:
        for chunk in read_chunks(f):
            buf += chunk
            end = 0
            for m in pattern.finditer(buf):
                raw = base64.b64decode(m.group(1))
                yield zlib.decompress(raw) if codec == "zlib" else raw
                end = m.end()
            # Keep everything from the last element that may still be open; an element is never cut.
            i = buf.rfind(start, end)
            buf = buf[i:] if i >= 0 else buf[max(end, len(buf) - len(start)):]


def zmz_arrays(path):
    """Raw arrays of a zmz record file: u32 zlib length, u32 raw length, zlib bytes, raw bytes."""
    size = os.path.getsize(path)
    with open(path, "rb") as f:
        while head := f.read(8):
            if len(head) != 8:
                raise ValueError("truncated zmz record header")
            zlen, rlen = struct.unpack("<II", head)
            f.seek(zlen, 1)
            raw = f.read(rlen)
            if len(raw) != rlen or f.tell() > size:
                raise ValueError("truncated zmz record")
            yield raw


def src_zmz(row):
    return zmz_arrays(source_path(row["source"]))


def frame_payloads(path):
    """Decoded payloads of a frame set: u32 compressed length, u32 decoded length, one zstd frame.
    All frames go through one `zstd -d` (it decodes concatenated frames), then are split again."""
    frames, sizes = [], []
    with open(path, "rb") as f:
        while head := f.read(8):
            if len(head) != 8:
                raise ValueError("truncated frame record header")
            clen, dlen = struct.unpack("<II", head)
            frame = f.read(clen)
            if len(frame) != clen:
                raise ValueError("truncated frame record")
            frames.append(frame)
            sizes.append(dlen)
    out = b"".join(piped([BIN / "zstd-cli", "-d", "-c", "-q"], b"".join(frames)))
    if len(out) != sum(sizes):
        raise ValueError("frames decode to a different total than their records state")
    pos = 0
    for n in sizes:
        yield out[pos:pos + n]
        pos += n


def src_frames(row):
    return frame_payloads(source_path(row["source"]))


EXTRACT = {"file": src_file, "gzip": src_gzip, "zstd": src_zstd, "tar": src_tar, "gen": src_gen,
           "b64": src_b64, "zmz": src_zmz, "frames": src_frames}


def extract(row, length, out):
    with open(out, "wb") as f:
        for chunk in take(EXTRACT[row["kind"]](row), int(row["offset"]), length):
            f.write(chunk)


# Generators: seeded and deterministic --------------------------------------------------------------
# Randomness comes only from SHAKE-256 and random.Random(seed).random(), the one method Python keeps
# the same across versions, combined with integer and float arithmetic (no libm), so a generator
# writes the same bytes on every host. Bump a generator's version when its output changes.


def prng(tag):
    """SHAKE-256 in counter mode: an endless deterministic byte stream for one tag."""
    n = 0
    while True:
        yield hashlib.shake_256(f"zipir-data {tag} {n}".encode()).digest(CHUNK)
        n += 1


def gen_random(seed):
    yield from prng(f"random {seed}")


DNA = bytes(b"ACGT"[i & 3] for i in range(256))


def gen_dna(seed):
    """Uniform A, C, G, T with no structure: 2 bits a byte of pure entropy coding, no matches."""
    for chunk in prng(f"dna {seed}"):
        yield chunk.translate(DNA)


def gen_zeros(_seed):
    zero = bytes(CHUNK)
    while True:
        yield zero


def gen_runs(seed):
    """Runs of one random byte value; run lengths log-uniform from 1 to 8191."""
    stream, pos, buf = prng(f"runs {seed}"), 0, bytearray()
    rnd = next(stream)
    while True:
        while len(buf) < CHUNK:
            if pos + 4 > len(rnd):
                rnd, pos = next(stream), 0
            value, k, r = rnd[pos], rnd[pos + 1] % 13, int.from_bytes(rnd[pos + 2:pos + 4], "little")
            pos += 4
            buf += bytes([value]) * ((1 << k) + r % (1 << k))
        yield bytes(buf[:CHUNK])
        del buf[:CHUNK]


def gen_period(seed):
    """A short pattern repeated: member is its length; the pattern is a, b, c, ..."""
    p = int(seed)
    pattern = bytes(ord("a") + i % 26 for i in range(p))
    unit = pattern * (CHUNK // p + 1)
    stride = CHUNK - CHUNK % p
    while True:
        yield unit[:stride]


SUBSTITUTE = bytes.maketrans(b"ACGT", b"CGTA")


def gen_nearrepeat(member):
    """Reads of 150 bases from random places of a random genome, each base substituted (A to C, C to
    G, G to T, T to A) where a noise byte is 0, 1 or 2, so with p = 3/256. member is SEED:GENOME:
    a 16K genome keeps every repeat inside DEFLATE's 32 KiB window (amplicon sequencing); a 1M
    genome puts them up to megabytes apart, so only a long window finds them."""
    seed, size = member.split(":")
    genome = next(gen_dna(f"nearrepeat-genome {seed}"))[:parse_size(size)]
    rnd_stream = prng(f"nearrepeat {seed}")
    while True:
        starts, out = next(rnd_stream), bytearray()
        for i in range(0, len(starts) - 4, 4):
            start = int.from_bytes(starts[i:i + 4], "little") % (len(genome) - 150)
            out += genome[start:start + 150]
            if len(out) >= CHUNK:
                break
        del out[CHUNK:]
        noise = next(rnd_stream)
        for m in re.finditer(rb"[\x00-\x02]", noise):
            out[m.start()] = SUBSTITUTE[out[m.start()]]
        yield bytes(out)


# Look-alike generators: their parameters were measured on a real file, so a public, seeded stream can
# stand in for data that cannot be published, at any size. `compare` shows how close a generator's
# output compresses to the file it imitates.

# A base drawn from one byte: A and T 66/256, C and G 62/256 (DRR1001190: A .258, C .243, G .244, T .256).
BASES = bytes(b"ACGT"[0 if i < 66 else 1 if i < 128 else 2 if i < 190 else 3] for i in range(256))
# Qualities of DRR1001190 (all I but for short runs of 9 and *; '#' only on N bases). Reads differ:
# 31% are all I and 1% hold 61 or more other symbols, so each read draws its count of non-I symbols
# from these 50 quantiles (mean 4.06; the real mean is 4.19). Runs of them have a geometric length
# (mean 1.34, continue 0.252), start by these weights per tenth of the read, begin with 9 (0.875) or
# *, and move between 9 and * as the real transitions do when they stay off I.
NON_I_QUANTILES = (0,) * 15 + (1,) * 12 + (2,) * 7 + (3,) * 4 + (4,) * 3 + (5, 6, 7, 8, 10, 12, 17, 27, 61)
RUN_START_TENTHS = tuple(enumerate((0.1190, 0.0806, 0.0850, 0.0851, 0.0915, 0.0956, 0.1018, 0.1082, 0.1139, 0.1193)))


def gen_fastq_binned(member):
    """Short-read FASTQ like a NovaSeq run with 4-level binned qualities, from DRR1001190's measured
    patterns: 150-base reads; headers `@ZIPIRSYN1.N LH00391:586:22T352LT4:4:T:X:Y/1`
    with tiles of 14,400 reads, Y rows of about 7 reads (step 14), X sorted within a row; 14.3% of
    reads repeat an earlier read (36% of them the one before, 98.8% within 90 reads: cluster
    duplicates), 1% repeat one with a base changed after position 32; N at 2 in 100,000 bases with
    quality '#'; qualities as described above NON_I_QUANTILES."""
    rng = random.Random(int(member))
    bases = prng(f"fastq-binned {member}")
    pool, pos = next(bases), 0
    recent = collections.deque(maxlen=2000)
    n, tile, in_tile, y, row = 0, 1101, 0, 1042, []
    buf = bytearray()

    def pick(choices):
        r, acc = rng.random(), 0.0
        for value, p in choices:
            acc += p
            if r < acc:
                return value
        return choices[-1][0]

    def quality():
        q, left = bytearray(b"I" * 150), NON_I_QUANTILES[int(rng.random() * 50)]
        while left > 0:
            length = 1
            while length < left and rng.random() < 0.252:
                length += 1
            start = pick(RUN_START_TENTHS) * 15 + int(rng.random() * 15)
            sym = 57 if rng.random() < 0.875 else 42  # '9' or '*'
            for j in range(start, min(150, start + length)):
                q[j] = sym
                sym = (57 if rng.random() < 0.728 else 42) if sym == 57 else (42 if rng.random() < 0.38 else 57)
            left -= length
        return bytes(q)

    while True:
        if not row:  # the next Y row of the tile: a geometric count of reads (mean 7.1), X sorted
            if in_tile >= 14400:
                tile, in_tile, y = tile + 1, 0, 1042
            else:
                y += pick(((14, 0.987), (15, 0.012), (28, 0.001)))
            k = 1
            while rng.random() < 0.86:
                k += 1
            row = sorted(1000 + int(rng.random() * 51097) for _ in range(k))
            row.reverse()
        n, in_tile = n + 1, in_tile + 1
        x = row.pop()
        r = rng.random()
        if r < 0.143 and recent:
            bucket = pick(((1, 0.362), (2, 0.500), (11, 0.126), (91, 0.012)))
            d = bucket + int(rng.random() * {1: 1, 2: 9, 11: 80, 91: 1910}[bucket])
            seq = recent[-min(d, len(recent))]
        elif r < 0.153 and recent:
            seq = bytearray(recent[-1 - int(rng.random() * min(10, len(recent)))])
            i = 32 + int(rng.random() * 118)
            if seq[i] in b"ACGT":
                seq[i] = b"ACGT"[(b"ACGT".index(seq[i]) + 1 + int(rng.random() * 3)) % 4]
            seq = bytes(seq)
        else:
            if pos + 150 > len(pool):
                pool, pos = next(bases), 0
            seq, pos = pool[pos:pos + 150].translate(BASES), pos + 150
        qual = quality()
        if rng.random() < 0.003:
            i = int(rng.random() * 150)
            seq = seq[:i] + b"N" + seq[i + 1:]
            qual = qual[:i] + b"#" + qual[i + 1:]
        recent.append(seq)
        buf += b"@ZIPIRSYN1.%d LH00391:586:22T352LT4:4:%d:%d:%d/1\n%s\n+\n%s\n" % (n, tile, x, y, seq, qual)
        if len(buf) >= CHUNK:
            yield bytes(buf)
            buf.clear()


# name -> (generator, version)
GENERATORS = {"random": (gen_random, 1), "dna": (gen_dna, 1), "zeros": (gen_zeros, 1), "runs": (gen_runs, 1),
              "period": (gen_period, 1), "nearrepeat": (gen_nearrepeat, 1), "fastq-binned": (gen_fastq_binned, 2)}


# Views and sets -----------------------------------------------------------------------------------


def cut_view(master, out, n):
    """A reflinked copy of the master cut to n bytes; a plain copy of the prefix where reflinks fail."""
    if os.path.getsize(master) < n:
        raise ValueError(f"{rel(master)} is shorter than {n} bytes")
    r = subprocess.run(["cp", "--reflink=always", "--", master, out], capture_output=True)
    if r.returncode == 0:
        os.truncate(out, n)
        return
    with open(master, "rb") as f, open(out, "wb") as g:
        for chunk in take(read_chunks(f), 0, n):
            g.write(chunk)


def cut_items(master, size, cap):
    """Consecutive items of size bytes from the start of the master, cap bytes in all."""
    with open(master, "rb") as f:
        total = 0
        while total + size <= cap and len(item := f.read(size)) == size:
            total += size
            yield item


def capped(items, cap):
    total = 0
    for item in items:
        if total + len(item) > cap:
            return
        total += len(item)
        yield item


def tar_items(path, prefix):
    """Regular members of a tar under prefix (- for every member), in archive order."""
    prefix = "" if prefix == "-" else prefix
    with tarfile.open(path, "r:*") as t:
        for m in t:
            if m.isfile() and m.name.startswith(prefix) and m.size:
                yield t.extractfile(m).read()


SET_SOURCES = {"tar": tar_items, "zmz": lambda path, _member: zmz_arrays(path),
               "frames": lambda path, _member: frame_payloads(path)}
_natural, _natural_locks, _natural_guard = {}, {}, threading.Lock()


def natural_items(kind, path, member):
    """The first MAX_SET_CAP bytes of items of a natural set source, read once per run however many
    tiers (caps) ask for them."""
    key = (kind, str(path), member)
    with _natural_guard:
        key_lock = _natural_locks.setdefault(key, threading.Lock())
    with key_lock:
        if key not in _natural:
            _natural[key] = list(capped(SET_SOURCES[kind](path, member), MAX_SET_CAP))
    return _natural[key]


def write_set(out, items):
    n = 0
    with open(out, "wb") as f:
        for item in items:
            f.write(struct.pack("<I", len(item)))
            f.write(item)
            n += 1
    if not n:
        raise ValueError("no items")
    return {"items": n}


# Encoders and reference decoders ------------------------------------------------------------------

# tool -> (argv for level and input, True when the tool writes to standard output). The command
# lines are the ones tools/common.sh `tool_cmd` gives the benchmark harness.
ENCODE = {
    "zlib-ng": (lambda lv, i: [BIN / "zlib-ng", f"-{lv}", "-c", i], True),
    "igzip": (lambda lv, i: [BIN / "igzip", "-n", f"-{lv}", "-c", i], True),
    "libdeflate-gzip": (lambda lv, i: [BIN / "libdeflate-gzip", f"-{lv}", "-k", "-c", i], True),
    "gnu-gzip": (lambda lv, i: [GNU_GZIP, "-n", f"-{lv}", "-c", "--", i], True),
    "zlib-ng-zlib": (lambda lv, i: [BIN / "zlib-ng-zlib", "compress", "--level", lv, i], False),
    "libdeflate-zlib": (lambda lv, i: [BIN / "libdeflate-zlib", "compress", "--level", lv, i], False),
    "zlib-ng-deflate": (lambda lv, i: [BIN / "zlib-ng-deflate", "compress", "--level", lv, i], False),
    "libdeflate-deflate": (lambda lv, i: [BIN / "libdeflate-deflate", "compress", "--level", lv, i], False),
    "bgzip-libdeflate": (lambda lv, i: [BIN / "bgzip-libdeflate", "-@1", "-l", lv, "-c", i], True),
    "bgzip-zlib-ng": (lambda lv, i: [BIN / "bgzip-zlib-ng", "-@1", "-l", lv, "-c", i], True),
    "zstd-cli": (lambda lv, i: [BIN / "zstd-cli", "-T1", f"-{lv}", "--check", "-q", "-c", "--", i], True),
    "lz4-cli": (lambda lv, i: [BIN / "lz4-cli", f"-{lv}", "-c", "-q", "--", i], True),
    "snzip": (lambda lv, i: [BIN / "snzip", "-c", "-t", "framing2", i], True),
}

# The reference decoder of each format that Python's standard library cannot decode, from standard input to standard output.
DECODE = {
    "gzip": [GNU_GZIP, "-d", "-c"],
    "bgzf": [GNU_GZIP, "-d", "-c"],
    "zstd": [BIN / "zstd-cli", "-d", "-c", "-q"],
    "lz4": [BIN / "lz4-cli", "-d", "-c", "-q"],
    "snappy": [BIN / "snzip", "-d", "-c", "-t", "framing2"],
}


def compress(enc, level, src, out):
    argv, to_stdout = ENCODE[enc]
    argv = [str(a) for a in argv(level, src)]
    try:
        if to_stdout:
            with open(out, "wb") as f:
                subprocess.run(argv, stdout=f, stderr=subprocess.PIPE, check=True, timeout=TIMEOUT)
        else:
            subprocess.run([*argv, str(out)], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, check=True, timeout=TIMEOUT)
    except subprocess.CalledProcessError as e:
        raise ValueError(f"{enc} -{level} failed ({e.returncode}): {e.stderr.decode(errors='replace').strip()}") from None
    except subprocess.TimeoutExpired:
        raise ValueError(f"{enc} -{level} ran past {TIMEOUT} s") from None


def encode(fmt, enc, level, src, out):
    compress(enc, level, src, out)
    verify(fmt, out, src)


def read_records(path):
    data, out, at = Path(path).read_bytes(), [], 0
    while at < len(data):
        if len(data) - at < 4:
            raise ValueError(f"{path}: record cut short")
        n = struct.unpack_from("<I", data, at)[0]
        if len(data) - at - 4 < n:
            raise ValueError(f"{path}: record cut short")
        out.append(data[at + 4:at + 4 + n])
        at += 4 + n
    return out


def encode_records(fmt, enc, level, src, out):
    """A set compressed item by item by a records adapter, every item then decoded by the format's reference
    decoder and compared with its plaintext."""
    argv = [str(BIN / enc), "compress-records", "--level", level, str(src), str(out)]
    try:
        subprocess.run(argv, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, check=True, timeout=TIMEOUT)
    except subprocess.CalledProcessError as e:
        raise ValueError(f"{enc} compress-records -{level} failed ({e.returncode}): "
                         f"{e.stderr.decode(errors='replace').strip()}") from None
    return {"items": verify_records(fmt, out, src)}


try:
    from compression import zstd as zstd_lib  # Python 3.14: in-process zstd, for item boundaries only
except ImportError:
    zstd_lib = None


def zstd_set_ok(want, packed):
    """A whole zstd item set checked with one reference process: the pinned `zstd-cli -d` decodes the items' frames
    end to end and must give the items' plaintexts end to end, and each item decoded on its own in this process must
    give its own plaintext, so content is checked by the reference and every item boundary by its own decode. False on
    any difference, and the caller checks item by item with the reference to name the item."""
    r = subprocess.run([str(BIN / "zstd-cli"), "-d", "-c", "-q"], input=b"".join(packed), capture_output=True)
    if r.returncode != 0 or r.stdout != b"".join(want):
        return False
    try:
        return all(zstd_lib.decompress(c) == p for p, c in zip(want, packed))
    except zstd_lib.ZstdError:
        return False


def verify_records(fmt, path, plain):
    """Decode every item of a compressed record file with the format's reference decoder and compare it with the
    same item of the plaintext record file; returns the number of items."""
    want, packed = read_records(plain), read_records(path)
    if len(want) != len(packed):
        raise ValueError(f"{len(packed)} compressed items for {len(want)} plaintext items")
    if fmt == "zstd" and zstd_lib and zstd_set_ok(want, packed):
        return len(packed)
    for i, (p, c) in enumerate(zip(want, packed)):
        if fmt in ("zlib", "deflate"):
            d = zlib.decompressobj(15 if fmt == "zlib" else -15)
            got = d.decompress(c) + d.flush()
            if not d.eof or d.unused_data:
                raise ValueError(f"item {i}: the stream does not end exactly at the item's end")
        else:
            r = subprocess.run([str(a) for a in DECODE[fmt]], input=c, capture_output=True)
            if r.returncode != 0:
                raise ValueError(f"item {i}: {DECODE[fmt][0].name} failed: {r.stderr.decode(errors='replace').strip()[:120]}")
            got = r.stdout
        if got != p:
            raise ValueError(f"item {i}: the reference decoder's output differs from the plaintext")
    return len(packed)


def decoded_chunks(fmt, path):
    """The reference decoder's output for one compressed file."""
    if fmt in ("zlib", "deflate"):
        d = zlib.decompressobj(15 if fmt == "zlib" else -15)
        with open(path, "rb") as f:
            for chunk in read_chunks(f):
                if d.eof:
                    raise ValueError("bytes after the end of the stream")
                yield d.decompress(chunk)
        yield d.flush()
        if not d.eof or d.unused_data:
            raise ValueError("stream does not end exactly at the end of the file")
        return
    if fmt == "snappy":  # snzip skips a file whose name does not end in .sz, without an error
        yield from piped(DECODE[fmt], Path(path).read_bytes())
    else:
        yield from piped([*DECODE[fmt], "--", path])


def verify(fmt, path, plain):
    """Decode path with the format's reference decoder and compare every byte with plain."""
    with open(plain, "rb") as f:
        chunks = decoded_chunks(fmt, path)
        try:
            for chunk in chunks:
                if f.read(len(chunk)) != chunk:
                    raise ValueError("decoded bytes differ from the plaintext")
        finally:
            chunks.close()
        if f.read(1):
            raise ValueError("decoded output is shorter than the plaintext")
    if fmt == "bgzf":
        r = subprocess.run([str(BIN / "bgzip"), "-t", str(path)], capture_output=True)
        if r.returncode != 0:
            raise ValueError(f"bgzip -t failed: {r.stderr.decode(errors='replace').strip()}")


# Profile ------------------------------------------------------------------------------------------


def entropy(path):
    """Order-0 entropy in bits per byte."""
    data = Path(path).read_bytes()
    if not data:
        return 0.0
    n = len(data)
    return max(0.0, -sum(c / n * math.log2(c / n) for c in collections.Counter(data).values()))


# State --------------------------------------------------------------------------------------------

STATE = DATA / "built.tsv"
STATE_COLUMNS = ("path", "recipe", "bytes", "entropy", "items")


def load_state():
    if not STATE.exists():
        return {}
    return {r["path"]: r for r in read_tsv(STATE)}


def save_state(state):
    tmp = STATE.with_suffix(".tsv.part")
    with open(tmp, "w") as f:
        f.write("\t".join(STATE_COLUMNS) + "\n")
        for key in sorted(state):
            f.write("\t".join(str(state[key].get(c, "")) for c in STATE_COLUMNS) + "\n")
    os.replace(tmp, STATE)


def fresh(item, state):
    rec = state.get(str(item.path))
    return (rec is not None and rec["recipe"] == item.recipe and item.path.exists()
            and str(item.path.stat().st_size) == str(rec["bytes"]))


@contextlib.contextmanager
def lock():
    with open(DATA / ".build.lock", "w") as f:
        try:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise SystemExit(f"another build.py holds {DATA / '.build.lock'}")
        yield


def make(item):
    """Write item.path through a .part file; return the state record. Raises on any failure."""
    item.path.parent.mkdir(parents=True, exist_ok=True)
    part = item.path.with_name(item.path.name + ".part")
    try:
        extra = item.make(part) or {}
        os.replace(part, item.path)
    except BaseException:
        with contextlib.suppress(FileNotFoundError):
            os.unlink(part)
        raise
    rec = {"path": str(item.path), "recipe": item.recipe, "bytes": str(item.path.stat().st_size), "entropy": "", "items": ""}
    rec.update({k: str(v) for k, v in extra.items() if k in rec})
    return rec


# Commands -----------------------------------------------------------------------------------------


def run_pass(todo, state, jobs, failed):
    """Make items in a thread pool; an item whose inputs are not all fresh is skipped as failed."""
    ready = []
    for item in todo:
        missing = [d for d in item.deps if not fresh(d, state)]
        if missing:
            failed.append((item, f"input not built: {rel(missing[0].path)}"))
        else:
            ready.append(item)
    last = time.monotonic()
    with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as pool:
        futures = {pool.submit(make, i): i for i in ready}
        for fut in concurrent.futures.as_completed(futures):
            item = futures[fut]
            try:
                state[str(item.path)] = fut.result()
                print(f"made {rel(item.path)}", flush=True)
            except Exception as e:
                failed.append((item, e))
                print(f"FAIL {rel(item.path)}: {e}", flush=True)
            if time.monotonic() - last > SAVE_EVERY:
                save_state(state)
                last = time.monotonic()
    save_state(state)


def run_entropy(items, state, jobs):
    """Order-0 entropy of every fresh plaintext up to ENTROPY_MAX that has none yet, in processes."""
    todo = [i for i in items if i.kind in ("plain", "view") and fresh(i, state)
            and not state[str(i.path)].get("entropy") and i.path.stat().st_size <= ENTROPY_MAX]
    if not todo:
        return
    with concurrent.futures.ProcessPoolExecutor(max_workers=jobs) as pool:
        for item, h in zip(todo, pool.map(entropy, [str(i.path) for i in todo])):
            state[str(item.path)]["entropy"] = f"{h:.4f}"
    save_state(state)


def run_build(man, tiers, jobs):
    state, failed = load_state(), []
    # Masters first, one at a time (a whole-source master's size decides its views); then plan again.
    masters = [i for i in plan(man, tiers, state) if i.kind == "plain" and not fresh(i, state)]
    for item in masters:
        print(f"make {rel(item.path)}", flush=True)
        try:
            state[str(item.path)] = make(item)
        except Exception as e:
            failed.append((item, e))
            print(f"FAIL {rel(item.path)}: {e}", flush=True)
    save_state(state)
    items = plan(man, tiers, state)
    run_pass([i for i in items if i.kind in ("view", "set") and not fresh(i, state)], state, jobs, failed)
    run_pass([i for i in items if i.kind == "enc" and not fresh(i, state)], state, jobs, failed)
    run_entropy(items, state, jobs)
    write_index(man, state)
    for item, e in failed:
        print(f"failed: {rel(item.path)}: {e}", file=sys.stderr)
    return 1 if failed else 0


def run_check(man, tiers, jobs):
    state = load_state()
    items = plan(man, tiers, state)
    missing = [i for i in items if not fresh(i, state)]
    encs = [i for i in items if i.kind == "enc" and fresh(i, state)]
    failed = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as pool:
        # a set's encoding holds one stream per item and is checked item by item, as it was when built
        futures = {pool.submit(verify_records if "set" in i.meta else verify, i.meta["fmt"], i.path, i.meta["plain"].path): i
                   for i in encs}
        for fut in concurrent.futures.as_completed(futures):
            try:
                fut.result()
            except Exception as e:
                failed.append((futures[fut], e))
    for item in missing:
        print(f"missing or stale: {rel(item.path)}")
    for item, e in failed:
        print(f"FAIL {rel(item.path)}: {e}")
    print(f"checked {len(encs)} compressed files: {len(failed)} failed; {len(missing)} missing or stale")
    return 1 if failed or missing else 0


def run_list(man, tiers):
    state = load_state()
    items = plan(man, tiers, state)
    by = collections.defaultdict(lambda: [0, 0, 0, 0])  # files, built, bytes on disk, plaintext bytes
    for i in items:
        rec, ok = state.get(str(i.path)), fresh(i, state)
        if i.kind == "enc":
            plain = built_size(i.meta["plain"], state)
        elif i.kind == "set":
            plain = int(rec["bytes"]) if ok else i.meta["cap"]
        else:
            plain = built_size(i, state)
        c = by[i.kind]
        c[0] += 1
        c[1] += ok
        c[2] += int(rec["bytes"]) if ok else 0
        c[3] += plain or 0
    print(f"tiers: {', '.join(tiers)}")
    print(f"  {'kind':6} {'files':>6} {'built':>6} {'on disk MiB':>12} {'plaintext MiB':>14}")
    for kind in ("plain", "view", "set", "enc"):
        files, built, disk, plain = by[kind]
        print(f"  {kind:6} {files:6} {built:6} {disk / 2**20:12.1f} {plain / 2**20:14.1f}")
    print("  plaintext of sets not built is their cap; of whole-source shapes not built, unknown (0)")
    return 0


def write_index(man, state):
    cols = ("kind", "id", "family", "shape", "vis", "core", "size", "roles", "bytes", "format", "encoder",
            "level", "lane", "plain_bytes", "ratio", "entropy", "items", "path")
    rows = []
    for item in plan(man, list(TIERS), state):
        if not fresh(item, state):
            continue
        rec = state[str(item.path)]
        row = item.meta.get("row") or {}
        s = item.meta.get("set") or {}
        base = {"kind": item.kind, "id": row.get("id") or s.get("id"), "family": row.get("family") or s.get("family"),
                "shape": row.get("shape") or s.get("shape"), "vis": row.get("vis") or s.get("vis"),
                "core": row.get("core", "-"), "bytes": rec["bytes"], "entropy": rec["entropy"], "items": rec["items"],
                "roles": ",".join(sorted(item.roles)) or "-", "path": rel(item.path)}
        if item.kind in ("plain", "view"):
            base["size"] = size_label(int(rec["bytes"]))
        elif item.kind == "set":
            base["size"] = f"{item.meta['item']}-{size_label(item.meta['cap'])}"
        else:
            plain = item.meta["plain"]
            prec = state.get(str(plain.path))
            if not prec:
                continue
            n = int(prec["bytes"])
            size = (f"{plain.meta['item']}-{size_label(plain.meta['cap'])}" if plain.kind == "set" else size_label(n))
            # a set's ratio leaves out the 4-byte length before every item, on both sides, as measure.py's does
            framing = 4 * int(prec.get("items") or 0) if plain.kind == "set" else 0
            if plain.kind == "set":
                base["items"] = prec.get("items", "")
            base.update(size=size, roles=",".join(sorted(plain.roles)) or "-", format=item.meta["fmt"],
                        encoder=item.meta["enc"], level=item.meta["level"], lane=item.meta["lane"], plain_bytes=n,
                        ratio=f"{(n - framing) / (int(rec['bytes']) - framing):.4f}", entropy=prec.get("entropy", ""))
        rows.append(base)
    tmp = DATA / "index.tsv.part"
    with open(tmp, "w") as f:
        f.write("\t".join(cols) + "\n")
        for r in rows:
            f.write("\t".join(str(r.get(c, "")) for c in cols) + "\n")
    os.replace(tmp, DATA / "index.tsv")


def run_compare(man, real, other, size):
    """Ratios of two inputs (shape ids or paths), cut to the same size, under every encoder and level
    of the dev tier: how close a look-alike generator compresses to the data it imitates."""
    def resolve(x):
        p = DATA / "plain" / x if (DATA / "plain" / x).exists() else Path(x)
        if not p.exists():
            raise SystemExit(f"no shape master or file {x}")
        return p

    scratch = Path(tempfile.mkdtemp(prefix="zipir-data-compare.", dir="/var/tmp"))
    made = []
    try:
        inputs = []
        for name, src in (("a", resolve(real)), ("b", resolve(other))):
            cut = scratch / name
            with open(src, "rb") as f, open(cut, "wb") as g:
                g.write(f.read(size))
            made.append(cut)
            inputs.append(cut)
        n = min(p.stat().st_size for p in inputs)
        for p in inputs:
            os.truncate(p, n)
        print(f"{real} against {other}, {n} bytes each")
        print(f"{'format':8} {'encoder':18} {'level':>5} {'ratio a':>8} {'ratio b':>8} {'b vs a':>7}")
        worst = 0.0
        for e in man.encoders:
            if "dev" not in e["tiers"].split(","):
                continue
            for level, _lane in man.levels(e):
                sizes = []
                for p in inputs:
                    out = scratch / f"{p.name}.out"
                    compress(e["encoder"], level, p, out)
                    made.append(out)
                    sizes.append(out.stat().st_size)
                ra, rb = n / sizes[0], n / sizes[1]
                worst = max(worst, abs(rb / ra - 1))
                print(f"{e['format']:8} {e['encoder']:18} {level:>5} {ra:8.3f} {rb:8.3f} {100 * (rb / ra - 1):+6.1f}%")
        print(f"largest difference: {100 * worst:.1f}%")
    finally:
        for p in set(made):
            with contextlib.suppress(FileNotFoundError):
                os.unlink(p)
        scratch.rmdir()
    return 0


def run_prune(man, delete):
    """Files this builder made (recorded in built.tsv) that no tier plans any more: listed, or
    deleted with --delete, file by file, then their emptied folders under the data directory."""
    state = load_state()
    planned = {str(i.path) for i in plan(man, list(TIERS), state)}
    orphans = sorted(p for p in state if p not in planned)
    for p in orphans:
        print(f"{'delete' if delete else 'orphan'} {rel(p)}")
        if delete:
            with contextlib.suppress(FileNotFoundError):
                os.unlink(p)
            del state[p]
    if delete:
        save_state(state)
        for p in orphans:
            parent = Path(p).parent
            while parent != DATA and DATA in parent.parents:
                with contextlib.suppress(OSError):
                    parent.rmdir()  # only succeeds when empty
                parent = parent.parent
        write_index(man, state)
    print(f"{len(orphans)} files no tier plans")
    return 0


def rel(path):
    return os.path.relpath(path, DATA)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("command", choices=("list", "build", "check", "prune", "compare"))
    ap.add_argument("inputs", nargs="*", help="compare: two shape ids or paths (the real one first)")
    ap.add_argument("--tier", default="dev", help="comma-separated: " + ", ".join(TIERS))
    ap.add_argument("--jobs", type=int, default=2, help="encoders, checks and entropy run at once (default 2)")
    ap.add_argument("--delete", action="store_true", help="prune: delete the files instead of listing them")
    ap.add_argument("--size", default="16M", help="compare: bytes of each input to compress (default 16M)")
    a = ap.parse_args()
    tiers = a.tier.split(",")
    for t in tiers:
        if t not in TIERS:
            raise SystemExit(f"unknown tier {t}")
    man = Manifest()
    if a.command == "list":
        return run_list(man, tiers)
    if a.command == "compare":
        if len(a.inputs) != 2:
            raise SystemExit("compare takes two inputs")
        return run_compare(man, a.inputs[0], a.inputs[1], parse_size(a.size))
    with lock():
        if a.command == "build":
            return run_build(man, tiers, a.jobs)
        if a.command == "prune":
            return run_prune(man, a.delete)
        return run_check(man, tiers, a.jobs)


if __name__ == "__main__":
    sys.exit(main())
