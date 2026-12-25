#!/usr/bin/env python3
"""Time zipir and its peers on the corpus with zebrac, and write the results the dashboard reads.

    python3 -I bench/lib/measure.py plan [--plan demo]     what would run, and how long; times nothing (on a new
                                                            data directory it first writes the twins' empty inputs)
    python3 -I bench/lib/measure.py run  [--plan demo] [--cpu 6] [--jobs 4]
    python3 -I bench/lib/measure.py check [--plan demo] [--jobs 4]  the checks alone, timed for the estimate

This script measures nothing itself. Zebrac (0.6.2 to 0.7.x) times every command (wall time, peak RSS, cycles,
instructions per sample), and every command line comes from `zebrac_cmd` in tools/common.sh, the
same lines tools/bench.sh times. The corpus files come from index.tsv (build.py builds them).

A run has two phases:
    checks   every distinct command once, outside zebrac, several at a time (--jobs): a compressor's
             output must decode to its plaintext through the format's reference decoder, a decoder's
             output must equal the plaintext. A subject that fails is recorded and not timed.
    timing   zebrac batches, one at a time, pinned to one CPU with taskset, in a capped scope, under
             /var/tmp/zipir-measure.lock (shared by every zipir timing harness), so two timing runs never
             overlap. Inside a batch every subject runs in the same interleaved rounds.

How batches are made:
    lanes    one batch per input and lane: zipir's preset with every peer's level in that lane
             (fast, even, dense), so each preset is timed in the same rounds as its comparators.
    decode   one batch per compressed input: every decoder of the format.
    curve    peers at levels beyond their lanes (one level between each pair of lanes, or every
             level): one batch per input with zipir's three presets, or, at every level, split by
             speed into three batches per input, each with the presets as anchors.
    ladder   one batch per rung, operation and lane.
    items    one batch per small-item set and lane (compress-records) and per compressed set
             (decompress-records): every item its own stream, by tools with a records mode.
Every subject has a start-up twin in its batch: the same tool, operation and level on an empty
input (an empty plaintext, or a compressed empty stream). The twin's median is the cost of starting
the process and the codec; net time and net memory subtract it. Rounds per batch are scaled to the
batch's measured time (the plan's target seconds, between its least and most rounds), so fast
batches get many rounds and slow ones few.

Results go to the data directory's results/RUN/ (RUN is date, time, plan and commit): checks.tsv, raw/NNNN.json
(zebrac's own output), results.tsv (one row per subject and batch) and provenance.txt.
"""

import argparse
import concurrent.futures
import importlib.util
import fcntl
import hashlib
import json
import math
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))  # the other engine modules sit beside this file
from paths import DATA, MANIFESTS, ROOT  # noqa: E402
_spec = importlib.util.spec_from_file_location("build", HERE / "build.py")
build = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(build)

LOCK = Path("/var/tmp/zipir-measure.lock")
ZEBRAC = shutil.which("zebrac") or "zebrac"
EMPTY = DATA / "empty"
TIER_ORDER = ("prime", "extended", "all")
PRESET = {"1": "fast", "5": "even", "9": "dense"}  # zipir's adapters take its presets as levels 1, 5, 9
# Wall time per run outside the measured command (zebrac's own work between runs), for estimates only.
# It moves with the machine's load: 3.3 to 9.4 ms a run over three runs on the host these defaults were set on (elapsed time
# against the sum of their runs' own wall times). The estimate gives the time at both ends.
RUN_OVERHEAD_S = (0.0033, 0.0094)


def run_overhead():
    """(low, high, where): zebrac's own time between runs, from the newest three runs that recorded it (overhead.txt:
    elapsed timing less the sum of its runs' wall times, over the number of runs), else the constants above."""
    seen = []
    for path in sorted((DATA / "results").glob("*/overhead.txt"))[-3:]:
        try:
            seen.append(float(path.read_text().split()[3]))
        except (IndexError, ValueError):
            continue
    if not seen:
        return RUN_OVERHEAD_S[0], RUN_OVERHEAD_S[1], "as measured on a quiet and a loaded day"
    return min(seen), max(seen), f"as measured in the last {len(seen)} run{'s' if len(seen) > 1 else ''}"

# A plan names the corpus files and subjects of a run. size is the plaintext role from index.tsv.
# target is the seconds a batch should take; its rounds stay between rounds_min and rounds_max.
PLANS = {
    "smoke": {
        "about": "one shape at 64 KiB, prime peers: runs every code path in seconds",
        "tier": "prime", "size": "view-64K", "warmup": 0, "target": 0.05, "rounds_min": 1, "rounds_max": 2,
        "shapes": ["fastq-synthetic"], "curves": [], "ladder": [], "ladder_from": 1 << 20,
    },
    "demo": {
        "about": "every view the dashboard needs, small: ten shapes at 4 MiB, one ladder (1 to 64 MiB), one curve",
        "tier": "extended", "size": "view-4M", "warmup": 1, "target": 1.5, "rounds_min": 3, "rounds_max": 15,
        "shapes": ["fastq-synthetic", "bam", "vcf", "mzml", "float32-mzml", "text-english", "source-tree",
                   "elf", "nearrepeat-short", "random"],
        "curves": ["fastq-synthetic"], "ladder": ["fastq-synthetic"], "ladder_from": 1 << 20, "ladder_to": 64 << 20,
    },
    "showcase": {
        "about": "every shape at 4 MiB with the extended peers; curves on four shapes; ladders of three to 64 MiB",
        "tier": "extended", "size": "view-4M", "warmup": 1, "target": 1.0, "rounds_min": 3, "rounds_max": 10,
        "shapes": "all", "curves": ["fastq-synthetic", "bam", "mzml", "text-english"],
        "ladder": ["fastq-synthetic", "mzml", "source-tree"], "ladder_from": 1 << 20, "ladder_to": 64 << 20,
    },
    "dev": {
        "about": "every shape at 4 MiB, prime peers at their lanes, and zipir beside its comparators in one batch per input",
        "tier": "prime", "size": "view-4M", "warmup": 1, "target": 1.5, "rounds_min": 3, "rounds_max": 15,
        "shapes": "all", "curves": [], "ladder": [], "ladder_from": 1 << 20, "pairs": True,
    },
    "publish": {
        "about": "the publication set: public core shapes at their cut, prime peers (each engine once) at their lanes and "
                 "one level between each pair of lanes, at least 5 rounds a batch, and every core ladder rung up to 64 MiB "
                 "timed for zipir beside its comparator in each lane (the fast comparator, else the curve comparator), for gzip, BGZF, "
                 "zstd, LZ4 and Snappy (zlib and raw DEFLATE run gzip's engine with other framing, so their scaling is gzip's)",
        "tier": "prime", "size": "cut", "warmup": 1, "target": 3.0, "rounds_min": 5, "rounds_max": 10,
        "shapes": "core", "curves": "core", "curve_levels": "between", "ladder": "core", "ladder_peers": "comparators",
        "ladder_formats": ["gzip", "bgzf", "zstd", "lz4", "snappy"], "ladder_rounds_max": 6, "ladder_from": 1 << 20,
        "ladder_to": 64 << 20,
        "items": "public", "items_formats": ["zlib", "deflate", "zstd", "lz4", "snappy"], "items_cap": "1M",
        "fresh": True, "published": True,
    },
    "publish-check": {
        "about": "the publish plan's settings on three core shapes, to check its estimate against a real run",
        "tier": "prime", "size": "cut", "warmup": 1, "target": 3.0, "rounds_min": 5, "rounds_max": 10,
        "shapes": ["fastq-public", "bam", "text-english"], "curves": ["fastq-public", "bam", "text-english"],
        "curve_levels": "between", "ladder": ["bam"], "ladder_peers": "comparators",
        "ladder_formats": ["gzip", "bgzf", "zstd", "lz4", "snappy"], "ladder_rounds_max": 6, "ladder_from": 1 << 20,
        "ladder_to": 16 << 20, "items": ["fastq-public-pieces", "bam-pieces"],
        "items_formats": ["zlib", "deflate", "zstd", "lz4", "snappy"], "items_cap": "1M",
    },
    "pairs-check": {
        "about": "a zipir-only run on three core shapes at their cut: zipir beside its comparators in one batch per input, "
                 "every other peer from the store",
        "tier": "prime", "size": "cut", "warmup": 1, "target": 3.0, "rounds_min": 3, "rounds_max": 10,
        "shapes": ["fastq-public", "bam", "text-english"], "curves": [], "ladder": [], "ladder_from": 1 << 20, "pairs": True,
    },
    "bench": {
        "about": "public core shapes at their cut, every core ladder, curves on every core shape",
        "tier": "extended", "size": "cut", "warmup": 1, "target": 4.0, "rounds_min": 3, "rounds_max": 25,
        "shapes": "core", "curves": "core", "ladder": "core", "ladder_from": 1 << 20,
    },
}


# Inputs and subjects ------------------------------------------------------------------------------


def load_index():
    rows = build.read_tsv(DATA / "index.tsv")
    for r in rows:
        r["roles_set"] = set(r["roles"].split(","))
    return rows


def require_catalogued(subs):
    """The inputs of `subs` that the run must refuse, each with its reason: its shape or set is not in the catalogue
    (build.Manifest: bench/corpus and the data directory's local rows), or its file's size is not the size its index
    row recorded when it was built."""
    man = build.Manifest()
    ids = set(man.shapes) | set(man.sets)
    bad = {}
    for s in subs:
        r = s.inp
        path = DATA / r["path"]
        if r["id"] not in ids:
            bad[r["path"]] = f"{r['path']}: `{r['id']}` is in no catalogue manifest"
        elif r.get("bytes") and path.exists() and path.stat().st_size != int(r["bytes"]):
            bad[r["path"]] = f"{r['path']}: {path.stat().st_size:,} bytes on disk, {int(r['bytes']):,} when built"
    return sorted(bad.values())


def load_peers(tier):
    allowed = TIER_ORDER[:TIER_ORDER.index(tier) + 1]
    peers, lane_names = build.load_peers()
    rows = {r["tool"]: r for r in build.read_tsv(build.PEERS)}
    return ({t: {**p, "decode": rows[t]["decode"], "tier": rows[t]["tier"], "records": rows[t]["records"]} for t, p in peers.items()
             if rows[t]["tier"] in allowed}, lane_names)


def pick_shapes(spec, index, key):
    sel = spec[key]
    if not sel:
        return []
    ids = sorted({r["id"] for r in index if r["kind"] in ("plain", "view")})
    if sel == "all":
        return ids
    if sel == "core":
        return sorted({r["id"] for r in index if r["kind"] == "plain" and r["core"] == "yes" and r["vis"] == "public"})
    missing = [s for s in sel if s not in ids]
    if missing:
        raise SystemExit(f"not built: {missing}; run build.py build for the tier that holds them")
    return list(sel)


def pick_sets(spec, index):
    """The small-item set files of a plan: `items` is public, all, or a list of set ids; one file per set and item
    size, at the plan's `items_cap` when that file is built, else the largest cap built. Items batches measure the
    time per item, so a smaller cap still holds enough of them (at least 16 at 64 KiB in 1 MiB)."""
    sel = spec.get("items")
    if not sel:
        return []
    rows = [r for r in index if r["kind"] == "set" and (sel == "all" or (sel == "public" and r["vis"] == "public")
                                                        or (isinstance(sel, list) and r["id"] in sel))]
    best = {}
    for r in rows:
        item = r["size"].rsplit("-", 1)[0]
        cap = build.parse_size(r["size"].rsplit("-", 1)[1])
        want = build.parse_size(spec["items_cap"]) if spec.get("items_cap") else None
        old = best.get((r["id"], item))
        if old is None or (cap == want) or (old[0] != want and cap > old[0]):
            best[(r["id"], item)] = (cap, r)
    return [r for _, r in sorted(best.values(), key=lambda t: (t[1]["id"], t[1]["size"]))]


def plaintext_of(index, shape, role):
    rows = [r for r in index if r["id"] == shape and r["kind"] in ("plain", "view") and role in r["roles_set"]]
    if not rows:
        raise SystemExit(f"{shape}: no {role} plaintext built")
    return rows[0]


class Subject:
    """One command in one batch. empty marks a start-up twin; twin points from a subject to it."""

    def __init__(self, part, tool, op, level, lane, peer, plain, inp, fmt, empty=False):
        self.part, self.tool, self.op, self.level, self.lane = part, tool, op, level, lane
        self.peer, self.plain, self.inp, self.fmt, self.empty = peer, plain, inp, fmt, empty
        self.cmd, self.twin, self.batch = None, None, None

    @property
    def preset(self):
        return PRESET.get(self.level, "") if self.tool.startswith("zipir-") and self.op.startswith("compress") else ""

    def twin_of(self):
        """The same tool, operation and level on an empty input of the format."""
        e = empty_inputs()
        # an empty record file holds no items: the twin of an items subject starts the tool and reads nothing
        inp = e["plain"] if self.op.startswith("compress") or self.op.endswith("-records") else e[self.fmt]
        return Subject(self.part, self.tool, self.op, self.level, self.lane, self.peer, e["plain"], inp, self.fmt, True)


_empty = {}


def empty_inputs():
    """An empty plaintext, and per format a compressed empty stream written by the format's
    middle-lane encoder from encoders.tsv and checked like every corpus file."""
    if _empty:
        return _empty
    EMPTY.mkdir(exist_ok=True)
    plain = EMPTY / "plain"
    plain.touch()
    _empty["plain"] = {"path": "empty/plain", "bytes": "0", "id": "-", "family": "-", "shape": "empty", "vis": "-",
                       "size": "0", "roles": "-", "encoder": "-", "level": "-"}
    man = build.Manifest()
    for e in man.encoders:
        fmt = e["format"]
        if fmt in _empty:
            continue
        level = man.peers[e["encoder"]]["lanes"][man.middle]
        out = EMPTY / f"{fmt}.{build.EXT[fmt]}"
        made_by = EMPTY / f"{fmt}.made-by"
        recipe = f"{e['encoder']} {level} {build.tool_stamp(e['encoder'])}\n"
        if not out.exists() or not made_by.exists() or made_by.read_text() != recipe:
            build.encode(fmt, e["encoder"], level, plain, out)
            made_by.write_text(recipe)
        _empty[fmt] = {**_empty["plain"], "path": f"empty/{out.name}", "bytes": str(out.stat().st_size),
                       "encoder": e["encoder"], "level": level}
    return _empty


def anchor_map(tools):
    """format -> its anchor tool (encoders.tsv, `anchor`), for the formats whose anchor is among `tools`;
    a format left without one is named on stderr, since its batches then place zipir against nothing."""
    out = {}
    for e in build.read_tsv(MANIFESTS / "encoders.tsv"):
        if e["ladder"] == "yes" and e["anchor"] in tools:
            out[e["format"]] = e["anchor"]
        elif e["ladder"] == "yes" and any(t.startswith("zipir-") for t in tools):
            print(f"warning: {e['format']}'s anchor {e['anchor']} is not in this plan", file=sys.stderr)
    return out


def between_levels(peer, lane_names):
    """One level between each pair of neighbouring lanes, the one nearest their middle; none where the
    lanes are adjacent in the peer's level list."""
    levels = peer["levels"]
    lanes = [peer["lanes"][n] for n in lane_names]
    out = []
    for a, b in zip(lanes, lanes[1:]):
        if a not in levels or b not in levels:
            continue
        i, j = levels.index(a), levels.index(b)
        inner = levels[i + 1:j]
        if inner:
            mid = (int(a) + int(b)) / 2
            out.append((min(inner, key=lambda v: abs(int(v) - mid)), "between"))
    return out


def compressor_levels(peer, lane_names, which):
    if which == "between":
        return between_levels(peer, lane_names)
    if which == "all":
        return [(lv, next((k for k, v in peer["lanes"].items() if v == lv), "other")) for lv in peer["levels"]]
    return [(peer["lanes"][n], n) for n in lane_names if peer["lanes"][n] not in ("-", "")]


def plan_comparators(peers):
    """format -> its two comparators, {"fast": (tool, its fast level), "curve": tool}, by aggregate.run_comparators's
    rule, so a plan times beside zipir the tools its positions are read against. The rule reads the publish run in the
    store that timed the format most fully (tools and shapes), the newest among equals, so a check on a few shapes never
    stands in for a full run. In a format no publish run holds, the anchor (encoders.tsv) stands in for both."""
    import aggregate
    import store
    db, lanes = store.connect(readonly=True), aggregate.lane_table()
    out = {}
    for f, anchor in anchor_map(set(peers)).items():
        out[f] = {"fast": (anchor, peers[anchor]["lanes"]["fast"]), "curve": anchor}
        run = db.execute("select run from sample where run like '%-publish-%' and fmt = ? and part = 'lanes' and op = 'compress' "
                         "group by run order by count(distinct tool || ' ' || shape) desc, run desc limit 1", (f,)).fetchone()
        comp = aggregate.run_comparators(aggregate.run_rows(db, run[0]), f, lanes) if run else None
        if not comp:
            print(f"warning: the store has no publish run of {f}, so {anchor} stands in for its comparators; "
                  "a publish-check run finds them", file=sys.stderr)
            continue
        if comp["fast"]["tool"] in peers:
            out[f]["fast"] = (comp["fast"]["tool"], comp["fast"]["level"])
        if comp["curve"]["tool"] in peers:
            out[f]["curve"] = comp["curve"]["tool"]
    return out


def plan_decoders(peers):
    """format -> the fastest streaming decoder, zipir's decode comparator: by the report's rule (the lowest median net
    time over zipir's, decoders in the same batch) on the newest publish run in the store; none without one."""
    import aggregate
    import store
    db = store.connect(readonly=True)
    run = db.execute("select run from sample where run like '%-publish-%' order by run desc limit 1").fetchone()
    if not run:
        return {}
    lanes = aggregate.lane_table()
    by = {}
    for r in aggregate.run_rows(db, run[0]):
        if r["op"] == "decompress" and r["part"] == "lanes" and r["shape"] not in aggregate.INCOMPRESSIBLE:
            by.setdefault(r["batch"], []).append(r)
    ratios = {}
    for rs in by.values():
        z = next((r for r in rs if r["tool"].startswith("zipir-")), None)
        if not z or not aggregate.net_wall(z):
            continue
        for r in rs:
            if r is not z and aggregate.net_wall(r) and lanes.get(r["tool"], {}).get("decode") == "streaming" and r["tool"] in peers:
                ratios.setdefault((r["fmt"], r["tool"]), []).append(aggregate.net_wall(r) / aggregate.net_wall(z))
    out = {}
    for (fmt, tool), v in ratios.items():
        m = aggregate.median(v)
        if fmt not in out or m < out[fmt][1]:
            out[fmt] = (tool, m)
    return {f: t for f, (t, _) in out.items()}


def comparator_subjects(part, fmt, peers, lane_names, plain, comp):
    """The comparators of zipir's positions on one input, for one batch: the curve comparator at its lanes and the
    level between each pair of lanes, and the fast comparator at its fast level."""
    curve, fast = comp["curve"], comp["fast"]
    p = peers[curve]
    levels = {}
    for lv, lane in compressor_levels(p, lane_names, "lanes") + between_levels(p, lane_names):
        levels.setdefault(lv, lane)  # a level that stands in two lanes is timed once
    subs = [Subject(part, curve, "compress", lv, lane, p, plain, plain, fmt) for lv, lane in levels.items()]
    if not any(s.tool == fast[0] and s.level == fast[1] for s in subs):
        subs.append(Subject(part, fast[0], "compress", fast[1], "fast", peers[fast[0]], plain, plain, fmt))
    return subs


def plan_subjects(spec):
    """Groups of subjects, each group one batch before speed splitting: (part, key, [Subject])."""
    index = load_index()
    peers, lane_names = load_peers(spec["tier"])
    formats = sorted({p["format"] for p in peers.values()})
    groups = []

    def compressors(fmt):
        return [(t, p) for t, p in sorted(peers.items()) if p["format"] == fmt and p["levels"]]

    ladder_encoder = {e["format"]: e["encoder"] for e in build.read_tsv(MANIFESTS / "encoders.tsv") if e["ladder"] == "yes"}

    seen_bytes = {}

    def decode_groups(shape, plain, part, only_middle=False, only_formats=None):
        for r in index:
            if r["kind"] != "enc" or r["id"] != shape or r["size"] != plain["size"]:
                continue
            # a ladder decodes the ladder encoder's middle lane only, so every rung reads the same kind of file
            if only_middle and (r["lane"] != lane_names[1] or r["encoder"] != ladder_encoder.get(r["format"])):
                continue
            fmt = r["format"]
            if only_formats is not None and fmt not in only_formats:
                continue
            # a file whose bytes another file of this shape, size and format already has is timed once
            # (on incompressible input a peer writes the same bytes at several levels)
            digest = (part, shape, plain["size"], fmt, hashlib.sha256((DATA / r["path"]).read_bytes()).hexdigest())
            if digest in seen_bytes:
                seen_bytes[digest].setdefault("same_bytes_as", []).append(f"{r['encoder']}-{r['level']}")
                continue
            seen_bytes[digest] = r
            subs = [Subject(part, t, "decompress", "-", "-", p, plain, r, fmt)
                    for t, p in sorted(peers.items()) if p["format"] == fmt]
            groups.append((part, f"decompress.{fmt}.{shape}.{plain['size']}.{r['encoder']}-{r['level']}", subs))

    comps = plan_comparators(peers) if spec.get("pairs") or spec.get("curves") or spec.get("ladder_peers") == "comparators" else {}
    if spec.get("pairs"):
        # one batch per input holding zipir's presets and its comparators, timed together on every run, so every
        # position of a zipir-only run is read inside one batch; every other peer is read from the store
        for shape in pick_shapes(spec, index, "shapes"):
            plain = plaintext_of(index, shape, spec["size"])
            for fmt in formats:
                z = [(t, p) for t, p in compressors(fmt) if t.startswith("zipir-")]
                if not z or fmt not in comps:
                    continue
                subs = [Subject("pairs", t, "compress", lv, lane, p, plain, plain, fmt) for t, p in z for lv, lane in compressor_levels(p, lane_names, "lanes")]
                subs += comparator_subjects("pairs", fmt, peers, lane_names, plain, comps[fmt])
                groups.append(("pairs", f"compress.{fmt}.{shape}.{plain['size']}", subs))
    for shape in pick_shapes(spec, index, "shapes"):
        plain = plaintext_of(index, shape, spec["size"])
        for fmt in formats:
            for lane in lane_names:
                subs = [Subject("lanes", t, "compress", p["lanes"][lane], lane, p, plain, plain, fmt)
                        for t, p in compressors(fmt) if p["lanes"][lane] not in ("-", "")]
                groups.append(("lanes", f"compress.{fmt}.{shape}.{plain['size']}.{lane}", subs))
        decode_groups(shape, plain, "lanes")
    for shape in pick_shapes(spec, index, "curves"):
        plain = plaintext_of(index, shape, spec["size"])
        for fmt in formats:
            subs = []
            for t, p in compressors(fmt):
                for lv, lane in compressor_levels(p, lane_names, "lanes" if t.startswith("zipir-") else spec.get("curve_levels", "all")):
                    subs.append(Subject("curve", t, "compress", lv, lane, p, plain, plain, fmt))
            # the comparators at every level they are read at, so equal speed is read inside this one batch
            if fmt in comps:
                have = {(s.tool, s.level) for s in subs}
                subs += [s for s in comparator_subjects("curve", fmt, peers, lane_names, plain, comps[fmt])
                         if (s.tool, s.level) not in have]
            groups.append(("curve", f"compress.{fmt}.{shape}.{plain['size']}", subs))
    ladder_formats = spec.get("ladder_formats", formats)
    lanes_at_cut = set(pick_shapes(spec, index, "shapes")) if spec["size"] == "cut" else set()
    for shape in pick_shapes(spec, index, "ladder"):
        top = spec.get("ladder_to", 1 << 62)
        rungs = sorted((r for r in index if r["id"] == shape and r["kind"] in ("plain", "view")
                        and "ladder" in r["roles_set"] and spec["ladder_from"] <= int(r["bytes"]) <= top),
                       key=lambda r: int(r["bytes"]))
        # the rungs are the powers of 4 from ladder_from to the shape's top: a missing one is a gap in the curve
        ladder_top = max((int(r["bytes"]) for r in index if r["id"] == shape and "ladder" in r["roles_set"]), default=0)
        want = [1 << k for k in range(0, 64, 2) if spec["ladder_from"] <= (1 << k) <= min(top, ladder_top)]
        gaps = sorted(set(want) - {int(r["bytes"]) for r in rungs})
        if gaps:
            message = f"{shape}: ladder rungs not built: {', '.join(build.size_label(n) for n in gaps)}"
            if spec.get("published"):
                raise SystemExit(message + "; build the tier that holds them (bench/lib/build.py build)")
            print("warning: " + message, file=sys.stderr)
        for rung in rungs:
            # the cut is also a rung: the lanes already time it, with every peer in the same rounds
            if shape in lanes_at_cut and "cut" in rung["roles_set"]:
                continue
            for fmt in [f for f in formats if f in ladder_formats]:
                for lane in lane_names:
                    # zipir's preset in every lane; with ladder_peers "comparators", beside it the comparator its position
                    # in that lane is read against (the fast comparator, else the curve comparator at the lane's level), so
                    # every rung compares inside its batch; otherwise peers in the middle lane only (scaling, not ranking)
                    if spec.get("ladder_peers") == "comparators":
                        comp = comps.get(fmt)
                        cmp_tool = None if not comp else comp["fast"][0] if lane == lane_names[0] else comp["curve"]
                        keep = lambda t, cmp_tool=cmp_tool: t.startswith("zipir-") or t == cmp_tool
                    else:
                        keep = lambda t, lane=lane: t.startswith("zipir-") or lane == lane_names[1]
                    subs = [Subject("ladder", t, "compress", p["lanes"][lane], lane, p, rung, rung, fmt)
                            for t, p in compressors(fmt) if keep(t) and p["lanes"][lane] not in ("-", "")]
                    groups.append(("ladder", f"compress.{fmt}.{shape}.{rung['size']}.{lane}", subs))
            decode_groups(shape, rung, "ladder", only_middle=True, only_formats=ladder_formats)
    # small items: each set of the plan's sets compressed and decoded item by item, every item its own stream,
    # by zipir and every peer with a records mode (tools/peers.tsv), in the formats the plan names
    item_formats = spec.get("items_formats", [])
    for set_row in pick_sets(spec, index):
        for fmt in [f for f in formats if f in item_formats]:
            for lane in lane_names:
                subs = [Subject("items", t, "compress-records", p["lanes"][lane], lane, p, set_row, set_row, fmt)
                        for t, p in compressors(fmt)
                        if p["records"] == "yes" and p["lanes"][lane] not in ("-", "")]
                if subs:
                    groups.append(("items", f"compress.{fmt}.{set_row['id']}.{set_row['size']}.{lane}", subs))
            encoded = [r for r in index if r["kind"] == "enc" and r["id"] == set_row["id"] and r["size"] == set_row["size"]
                       and r["format"] == fmt]
            if not encoded:  # a decode half lost without a word would read as complete coverage
                raise SystemExit(f"set {set_row['id']} {set_row['size']} has no {fmt} encodings in the index: "
                                 f"build.py build --tier with the tier that holds them (the index lists only the tiers built last)")
            for r in encoded:
                subs = [Subject("items", t, "decompress-records", "-", "-", p, set_row, r, fmt)
                        for t, p in sorted(peers.items()) if p["format"] == fmt and p["records"] in ("yes", "decode")]
                if subs:
                    groups.append(("items", f"decompress.{fmt}.{set_row['id']}.{set_row['size']}.{r['encoder']}-{r['level']}", subs))
    subs = [s for _, _, ss in groups for s in ss]
    # every input comes from the corpus index and must be on disk as built
    absent = sorted({s.inp["path"] for s in subs if not (DATA / s.inp["path"]).exists()})
    if absent:
        raise SystemExit(f"{len(absent)} inputs of this plan are in index.tsv but not on disk, e.g. {absent[0]}; "
                         "rebuild with bench/lib/build.py build")
    # and every input belongs to the catalogue (bench/corpus and the data directory's local rows) as built: an index row
    # whose shape or set the catalogue no longer lists, or a file whose size differs from its index row, is refused
    uncatalogued = require_catalogued(subs)
    if uncatalogued:
        raise SystemExit(f"{len(uncatalogued)} inputs of this plan are not in the data catalogue as built, e.g. {uncatalogued[0]}; "
                         "a run times only catalogued inputs: rebuild with bench/lib/build.py build, or add the shape to bench/corpus")
    for s in subs:
        s.twin = s.twin_of()
    attach_commands(subs + [s.twin for s in subs])
    return groups


def attach_commands(subs):
    """Every subject's zebrac command string, from tools/common.sh `zebrac_cmd` (one bash run)."""
    lines = []
    for s in subs:
        level = s.level if s.op.startswith("compress") else "-"
        lines.append(f"zebrac_cmd {s.tool} {s.op} {level} {DATA / s.inp['path']} {s.plain['bytes']}")
    script = "set -euo pipefail\nsource tools/common.sh\n" + "\n".join(lines) + "\n"
    r = subprocess.run(["bash", "-s"], input=script, cwd=ROOT, capture_output=True, text=True)
    if r.returncode != 0:
        raise SystemExit(f"tools/common.sh zebrac_cmd failed: {r.stderr.strip()}")
    out = r.stdout.splitlines()
    if len(out) != len(subs):
        raise SystemExit("zebrac_cmd gave a different number of commands than asked")
    for s, cmd in zip(subs, out):
        s.cmd = cmd


def cli_cmd(binary, s, adapters=None):
    """The zipir command of a subject: the CLI every zipir build is timed through, or for small items (which the
    CLI does not take) the records adapter built from the same source."""
    path = DATA / s.inp["path"]
    # a path adapter takes IN OUT, as tools/common.sh's zebrac_cmd gives the peers: /dev/null under zebrac,
    # a real file in the checks
    if s.op == "compress-records":
        return f"{adapters[s.fmt]} compress-records --level {s.level} {path} /dev/null"
    if s.op == "decompress-records":
        return f"{adapters[s.fmt]} decompress-records {path} /dev/null"
    if s.op == "compress":
        return f"{binary} compress --format {s.fmt} --{PRESET[s.level]} {path}"
    return f"{binary} decompress --format {'auto' if s.fmt == 'bgzf' else s.fmt} {path}"


def use_cli(groups, binary, adapters):
    """zipir's subjects timed through build `binary` and its records adapters; item subjects whose format has no
    adapter for this build are left out of the plan, named on stderr."""
    out, dropped = [], 0
    for part, key, subs in groups:
        keep = []
        for s in subs:
            if s.tool.startswith("zipir-"):
                if s.op.endswith("-records") and s.fmt not in adapters:
                    dropped += 1
                    continue
                s.cmd, s.twin.cmd = cli_cmd(binary, s, adapters), cli_cmd(binary, s.twin, adapters)
            keep.append(s)
        if keep:
            out.append((part, key, keep))
    if dropped:
        print(f"warning: {dropped} zipir item subjects left out: this build has no records adapter", file=sys.stderr)
    return out


def drop_stored(groups, zipir, n_sentinels, write=True):
    """Leave out every subject the store already holds on this host: a peer binary and an input
    measured once are never timed again. A few stored peer subjects stay as sentinels, spread over the
    formats and operations, so a run shows whether this machine still gives the cycles it gave.
    Groups left with zipir alone merge per input, so its presets share one batch, each with its anchor."""
    import store
    db = store.connect()
    hst = store.host()
    fp_of, keyed = {}, []
    for _, _, subs in groups:
        for s in subs:
            if s.tool.startswith("zipir-") and zipir:
                # items run through the records adapters, keyed by their sources too (builds.adapter_key)
                fp = zipir[3] if s.op.endswith("-records") else zipir[0]
            else:
                binary = s.cmd.split(" ")[0]
                if binary not in fp_of:
                    fp_of[binary] = (store.adapter_fp(db, binary) if s.tool.startswith("zipir-")
                                     else store.peer_fp(db, s.tool, binary))
                fp = fp_of[binary]
            s.key = (fp, s.fmt, s.op, s.level, store.sha(db, DATA / s.inp["path"]))
            keyed.append(s)
    # hashes and peer identities learned here are kept for later runs, never by a plan, which writes nothing
    db.commit() if write else db.rollback()
    held = store.have(db, hst, {s.key for s in keyed})
    peers_held = sorted({s.key: s for s in keyed if s.key in held and not s.tool.startswith("zipir-") and s.part == "lanes"}.values(),
                        key=lambda s: hashlib.sha1(repr(s.key).encode()).hexdigest())
    picked, seen = [], set()
    for s in peers_held:
        if len(picked) < n_sentinels and (s.fmt, s.op) not in seen:
            picked.append(s)
            seen.add((s.fmt, s.op))
    keep_keys = {s.key for s in picked}
    # every batch that still times zipir keeps its anchor, the format's reference encoder at the batch's
    # level (or its decoder): speeds across runs are ratios to the anchor inside one batch, chained
    anchor_of = anchor_map({s.tool for s in keyed})
    # a zipir decode batch also keeps the fastest streaming decoder, zipir's decode comparator, so its position is
    # read inside the batch
    decoder_of = plan_decoders({s.tool for s in keyed})
    out, merged, planned = [], {}, set()
    for part, key, subs in groups:
        # a subject the plan already holds (zipir's curve levels are its lane subjects) is timed once
        # zipir stays in its curve batches although its lanes time the same subjects: it is their anchor
        # a pairs batch is timed whole on every run: its positions are read inside it, never against the store
        fresh = (list(subs) if part == "pairs" else
                 [s for s in subs if (s.key not in held or s.key in keep_keys)
                  and (s.key not in planned or (part == "curve" and s.tool.startswith("zipir-")))])
        planned.update(s.key for s in fresh)
        if not fresh:
            continue
        timed_zipir = any(s.tool.startswith("zipir-") for s in fresh)
        # (ladders compare a tool with itself over sizes, in cycles, and need no anchor)
        anchors = [s for s in subs if timed_zipir and part != "ladder" and s not in fresh
                   and (s.tool == anchor_of.get(s.fmt) or (s.op == "decompress" and s.tool == decoder_of.get(s.fmt)))]
        left = fresh + anchors
        if all(s.tool.startswith("zipir-") or s in anchors for s in fresh) and part != "curve":
            mk = (part, left[0].op, left[0].fmt, left[0].inp["path"])
            if mk in merged:
                have_keys = {x.key for x in merged[mk][2]}
                merged[mk][2].extend(x for x in left if x.key not in have_keys)
                continue
            merged[mk] = (part, key.rsplit(".", 1)[0] if left[0].op == "compress" else key, left)
            out.append(merged[mk])
            continue
        out.append((part, key, left))
    # one anchor per batch is enough (every member of a batch reads the same input): keep its middle lane
    for i, (part, key, subs) in enumerate(out):
        if part == "pairs":
            continue  # its comparators stay at every level they are read at
        anchors = [x for x in subs if x.tool == anchor_of.get(x.fmt) and x.op == "compress" and (x.key in held and x.key not in keep_keys)]
        if len(anchors) > 1:
            keep = next((x for x in anchors if x.lane == build.load_peers()[1][1]), anchors[0])
            out[i] = (part, key, [x for x in subs if x not in anchors or x is keep])
    n_all, n_left = len(keyed), sum(len(g[2]) for g in out)
    print(f"store: {n_all - n_left:,} of {n_all:,} subjects already measured on this host and left out; "
          f"{len(picked)} sentinels kept", flush=True)
    return out, [s.key for s in picked]


# Batches and rounds -------------------------------------------------------------------------------


def batches_from(groups, seconds, split_curves=False):
    """[(batch id, part, [Subject incl. twins])]: every group is one batch, so everything timed on one input
    shares its rounds. split_curves (a plan that times every level of every peer) splits a curve group into
    three by speed, each with zipir's presets as anchors, so the fastest levels are not held to the rounds
    the slowest allow. seconds(subject) gives a run's time."""
    out = []
    for part, key, subs in groups:
        subs = [s for s in subs if seconds(s) is not None]
        if not subs:
            continue
        if part == "curve" and split_curves:
            anchors = [s for s in subs if s.tool.startswith("zipir-")]
            others = sorted((s for s in subs if not s.tool.startswith("zipir-")), key=seconds)
            third = math.ceil(len(others) / 3) or 1
            for k, cls in enumerate(("fast", "middle", "slow")):
                chunk = others[k * third:(k + 1) * third]
                if chunk:
                    out.append((f"curve.{key}.{cls}", part, anchors + chunk))
        else:
            out.append((f"{part}.{key}", part, subs))
    return [(bid, part, [x for s in subs for x in (s, s.twin) if seconds(x) is not None or x is s])
            for bid, part, subs in out]


def rounds_for(subs, seconds, spec):
    per_round = sum(seconds(s) or 0.0 for s in subs)
    # a ladder compares one tool with itself over sizes, in cycles, whose spread is small: fewer rounds
    most = spec.get("ladder_rounds_max", spec["rounds_max"]) if subs and subs[0].part == "ladder" else spec["rounds_max"]
    want = math.ceil(spec["target"] / per_round) if per_round > 0 else most
    return max(spec["rounds_min"], min(most, want)), per_round


# Estimate -----------------------------------------------------------------------------------------

# Prices for a subject never measured in any form, in seconds per plaintext byte: the medians of every
# stored compress and decompress subject of 1 MiB and more on the host these defaults were set on. A plan says how much of
# its estimate rests on them.
UNMEASURED_S_PER_BYTE = {"compress": 25e-9, "decompress": 1.5e-9}
# Preparing a published run, for estimates only, on the host these defaults were set on: `tools/install.sh --rebuild`
# per tool (20 adapters in 225 s with their build caches warm), `tools/qualify.sh --levels all --class
# sanity,small,medium` per tool three at a time (15 publish peers in 469 s of wall time), `build.py build` per
# compressed input whose encoder was rebuilt (1,340 in 341 s at --jobs 3: every input is stamped with its encoder's
# binary), and a zipir build, the CLI (25.8 s) and its three records adapters (12.6 s) with Zig's cache warm.
PREP_S = {"install": 11.3, "qualify": 31.3, "encode": 0.25, "zipir": 38.4}
START_S = 0.001  # a process start, when no start-up twin of the tool was ever measured


class Estimate:
    """Seconds a subject takes, from the store's measurements on this host, most precise first: the same
    subject (tool, operation, level, format, input); the same tool and setting on the same shape at another
    size, scaled by plaintext bytes; on any shape, scaled; else UNMEASURED_S_PER_BYTE. each subject keeps
    the kind of price it got (`priced_by`), so a plan shows how much of its estimate was measured."""

    def __init__(self):
        import store
        self.exact, self.rate_shape, self.rate_any, self.start = {}, {}, {}, {}
        db = store.connect(readonly=True)
        rows = db.execute("select tool, op, level, fmt, shape, input, plain_bytes, wall, twin_wall from sample "
                          "where host = ? and wall > 0", (store.host(),)).fetchall()
        by = {"exact": {}, "shape": {}, "any": {}, "start": {}}
        for r in rows:
            t = (r["wall"] or 0) / 1e9
            tw = (r["twin_wall"] or 0) / 1e9
            k = (r["tool"], r["op"], r["level"], r["fmt"])
            by["exact"].setdefault(k + (r["input"],), []).append(t)
            if tw:
                by["start"].setdefault(r["tool"], []).append(tw)
            if (r["plain_bytes"] or 0) >= 1 << 20:
                rate = max(t - tw, 0.0) / r["plain_bytes"]
                by["shape"].setdefault(k + (r["shape"],), []).append(rate)
                by["any"].setdefault(k, []).append(rate)
        med = lambda v: sorted(v)[len(v) // 2]
        self.exact = {k: med(v) for k, v in by["exact"].items()}
        self.rate_shape = {k: med(v) for k, v in by["shape"].items()}
        self.rate_any = {k: med(v) for k, v in by["any"].items()}
        self.start = {k: med(v) for k, v in by["start"].items()}

    def __call__(self, s):
        n = int(s.plain["bytes"])
        k = (s.tool, s.op, s.level if s.op.startswith("compress") else "-", s.fmt)
        start = self.start.get(s.tool, START_S)
        if k + (s.inp["path"],) in self.exact:
            t, kind = self.exact[k + (s.inp["path"],)], "same subject"
        elif k + (s.plain.get("id", s.plain.get("shape", "")),) in self.rate_shape:
            t, kind = start + n * self.rate_shape[k + (s.plain["id"],)], "same tool and shape"
        elif k in self.rate_any:
            t, kind = start + n * self.rate_any[k], "same tool"
        else:
            t, kind = start + n * UNMEASURED_S_PER_BYTE[s.op.removesuffix("-records")], "unmeasured"
        s.priced_by = kind
        return t


def print_plan(name, spec, batches, seconds, label):
    by, total, quiet, kinds = {}, 0.0, 0.0, {}
    low, high, where = run_overhead()
    for bid, part, subs in batches:
        r, per = rounds_for(subs, seconds, spec)
        for x in subs:
            k = getattr(x, "priced_by", "measured in this run's checks")
            kinds[k] = kinds.get(k, 0.0) + (spec["warmup"] + r) * (seconds(x) or 0.0)
        cost = (spec["warmup"] + r) * (per + len(subs) * high)
        quiet += (spec["warmup"] + r) * (per + len(subs) * low)
        b = by.setdefault((part, subs[0].op), [0, 0, 0, 0.0])
        b[0] += 1
        b[1] += sum(not s.empty for s in subs)
        b[2] += r
        b[3] += cost
        total += cost
    print(f"  {'part':7} {'op':10} {'batches':>7} {'subjects':>8} {'mean rounds':>11} {'time':>8}")
    for (part, op), (nb, ns, rr, cost) in sorted(by.items()):
        print(f"  {part:7} {op:10} {nb:7} {ns:8} {rr / nb:11.1f} {cost / 60:7.1f}m")
    print(f"timing {label}: {quiet / 60:.1f} to {total / 60:.1f} min on the pinned core "
          f"(zebrac's own time between runs {low * 1000:.2f} to {high * 1000:.2f} ms a run, {where}; "
          f"the table shows the high end)")
    priced = sum(kinds.values()) or 1.0
    print("priced by: " + ", ".join(f"{k} {100 * v / priced:.0f}%" for k, v in sorted(kinds.items(), key=lambda t: -t[1])))
    return quiet, total


# Run ----------------------------------------------------------------------------------------------


# A check runs the command and then decodes its output through the format's reference decoder and compares it:
# 1.84 times the command's own run time over the 3,914 checks of a publish run (939 s of job time for 510 s of runs),
# used for a command no earlier run checked.
CHECK_OVER_RUN = 1.84


def checked_before():
    """command -> its whole check's seconds in the newest earlier run that recorded them (checks.tsv check_seconds)."""
    out = {}
    for path in sorted((DATA / "results").glob("*/checks.tsv")):
        try:
            rows = build.read_tsv(path)
        except (SystemExit, ValueError):  # a file this estimate cannot read prices nothing
            continue
        for r in rows:
            if r.get("check_seconds"):
                out[r["command"]] = float(r["check_seconds"])
    return out


def run_once(cmd, s, scratch, n):
    """One command once with its real output, checked; (ok, out_bytes, seconds, error, check seconds): seconds is the
    command's own run, check seconds the whole check, its reference decode and comparison included."""
    out = scratch / f"{n}.out"
    argv = cmd.split(" ")
    t = time.monotonic()
    try:
        if argv[-1] == "/dev/null":  # path adapter: give it a real output file
            subprocess.run(argv[:-1] + [str(out)], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, check=True, timeout=build.TIMEOUT)
        else:
            with open(out, "wb") as f:
                subprocess.run(argv, stdout=f, stderr=subprocess.PIPE, check=True, timeout=build.TIMEOUT)
        sec = time.monotonic() - t
        plain = DATA / s.plain["path"]
        if s.op == "compress-records":
            build.verify_records(s.fmt, out, plain)
        elif s.op == "compress":
            build.verify(s.fmt, out, plain)
        else:
            with open(out, "rb") as a, open(plain, "rb") as b:
                while True:
                    x, y = a.read(build.CHUNK), b.read(build.CHUNK)
                    if x != y:
                        raise ValueError("decoded bytes differ from the plaintext")
                    if not x:
                        break
        return True, out.stat().st_size, sec, "", time.monotonic() - t
    except subprocess.CalledProcessError as e:
        sec = time.monotonic() - t
        return False, 0, sec, f"exit {e.returncode}: {e.stderr.decode(errors='replace').strip()[:200]}", sec
    except Exception as e:  # noqa: BLE001 - every failure is recorded, none stops the run
        sec = time.monotonic() - t
        return False, 0, sec, str(e)[:200], sec
    finally:
        try:
            out.unlink()
        except FileNotFoundError:
            pass


def shown(path):
    """A path relative to the repository when it is inside it, absolute otherwise (host tools)."""
    return path.relative_to(ROOT) if path.is_relative_to(ROOT) else path


ENGINE = ("bench/lib", "bench/corpus")


def engine_files():
    """The engine's own files (this code and its manifests), tracked or not, as repository-relative paths."""
    out = subprocess.run(["git", "ls-files", "-co", "--exclude-standard", "-z", "--", *ENGINE], cwd=ROOT,
                         capture_output=True, check=True).stdout.decode().split("\0")
    return sorted(n for n in out if n and (ROOT / n).is_file())


def engine_hash(files):
    """SHA-256 over every engine file's path and bytes: the code a run's numbers came from, whether or not it is
    committed, so the same files committed later give the same hash."""
    h = hashlib.sha256()
    for n in files:
        h.update(n.encode() + b"\0" + (ROOT / n).read_bytes() + b"\0")
    return h.hexdigest()


def git_state():
    """(HEAD, clean or dirty, untracked engine files). Every file that decides a result counts: zipir's sources, the
    tools and their adapters, the engine and its manifests. A tracked file changed, or an untracked file anywhere but
    in the engine, makes the tree dirty; an untracked engine is allowed, since provenance records its hash."""
    head = subprocess.run(["git", "rev-parse", "--short", "HEAD"], cwd=ROOT, capture_output=True, text=True).stdout.strip()
    lines = subprocess.run(["git", "status", "--porcelain", "--untracked-files=all", "--",
                            "src", "build.zig", "build.zig.zon", "tools", *ENGINE],
                           cwd=ROOT, capture_output=True, text=True).stdout.splitlines()
    untracked_engine = [l[3:] for l in lines if l.startswith("?? ") and l[3:].startswith(tuple(e + "/" for e in ENGINE))]
    dirty = [l for l in lines if l[3:] not in untracked_engine]
    return head, "dirty" if dirty else "clean", untracked_engine


def cpu_model():
    for line in Path("/proc/cpuinfo").read_text().splitlines():
        if line.startswith("model name"):
            return line.split(":", 1)[1].strip()
    return platform.processor()


def run(name, spec, groups, cpu, jobs, zipir=None, sentinels=(), resume=None, checks_only=False):
    """Times a plan; returns how many subjects were not timed (each listed in missing.tsv). checks_only stops after the
    checks (`check`, which measures them for the estimate and publishes nothing) and returns how many failed."""
    head, dirty, untracked_engine = git_state()
    if spec.get("published") and not checks_only:
        problems = require_qualified(groups)
        if problems:
            raise SystemExit("a published run times only qualified tools; tools/qualify.sh first:\n  " + "\n  ".join(problems))
    if spec.get("published") and dirty == "dirty" and not checks_only:
        raise SystemExit("a published run needs a clean tree (src, build.zig, tools, bench/lib, bench/corpus; the engine "
                         "may be untracked): "
                         "commit or set aside the changes first, so the results name the code that made them")
    if resume:
        out_dir = DATA / "results" / resume
        if not (out_dir / "checks.tsv").exists():
            raise SystemExit(f"cannot resume {resume}: no checks.tsv in {out_dir}")
        run_id = resume
    else:
        run_id = time.strftime("%Y%m%d-%H%M%S") + f"-{name}-{head}"
        out_dir = DATA / "results" / run_id
        (out_dir / "raw").mkdir(parents=True)
    every = [x for _, _, subs in groups for s in subs for x in (s, s.twin)]
    tools = sorted({s.tool for s in every if not (zipir and s.tool.startswith("zipir-"))})
    zver = subprocess.run([ZEBRAC, "--version"], capture_output=True, text=True).stdout.strip()
    if resume:
        return timing(name, spec, groups, cpu, out_dir, run_id, read_checks(out_dir, every), zipir, sentinels)
    efiles = engine_files()
    for n in efiles:  # the engine as it ran, so its hash can be checked and the same files committed later
        (out_dir / "engine" / n).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(ROOT / n, out_dir / "engine" / n)
    (out_dir / "provenance.txt").write_text(
        f"run: {run_id}\nplan: {name}: {spec['about']}\ncommit: {head} ({dirty} src, build.zig, tools)\n"
        f"engine: sha256 {engine_hash(efiles)} over {len(efiles)} files of {', '.join(ENGINE)}"
        f"{f' ({len(untracked_engine)} untracked)' if untracked_engine else ''}; a copy is in engine/\n"
        f"host: {cpu_model()}; {platform.system()} {platform.release()}\nzebrac: {zver}; pinned CPU {cpu}; "
        f"{spec['warmup']} warm-up round; rounds scaled to {spec['target']} s a batch, {spec['rounds_min']} to {spec['rounds_max']}\n"
        f"peers: tier {spec['tier']}, command lines from tools/common.sh zebrac_cmd\n"
        + (f"zipir: {zipir[0]} {shown(zipir[1])} (the zipir CLI, {zipir[2]})\n" if zipir else "")
        + (f"zipir adapters: {zipir[3]} (the records adapters, for small items)\n" if zipir else "")
        + (f"sentinels: {len(sentinels)} stored peer subjects measured again\n" if sentinels else "")
        + "".join(f"tool {t}: {shown(Path(os.path.realpath(build.BIN / t)))} {build.stamp(Path(os.path.realpath(build.BIN / t)))}\n"
                  for t in tools)
        + "".join(f"compiler {t}: {c}\n" for t in tools if (c := installed_receipt(os.path.realpath(build.BIN / t)).get("compiler"))))
    # Where the tool definitions came from, and every input by content, so inputs built again by build.py can be
    # compared with what was timed.
    tools_head = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "--short=12", "HEAD"],
                                capture_output=True, text=True).stdout.strip()
    inputs = sorted({x.inp["path"] for x in every if not x.empty})
    with open(out_dir / "provenance.txt", "a") as f:
        f.write(f"tools: {ROOT} at {tools_head}\n")
        for path in inputs:
            h = hashlib.sha256()
            with open(DATA / path, "rb") as g:
                while chunk := g.read(1 << 20):
                    h.update(chunk)
            f.write(f"input {h.hexdigest()} {(DATA / path).stat().st_size} {path}\n")

    # Checks: every distinct command once (a twin or an anchor shared by batches runs once).
    unique = {}
    for s in every:
        unique.setdefault(s.cmd, s)
    scratch = Path(tempfile.mkdtemp(prefix="zipir-measure.", dir="/var/tmp"))
    t0 = time.monotonic()
    # the checks hold the timing lock, so they never run beside another timing run; the batches take it one by one
    with open(LOCK, "a") as lock:
        print("checks: waiting for the timing lock" if not _try_lock(lock) else "checks: holding the timing lock", flush=True)
        fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as pool:
                res = dict(zip(unique, pool.map(lambda kv: run_once(kv[0], kv[1], scratch, kv[2]),
                                                [(c, s, n) for n, (c, s) in enumerate(unique.items())])))
        finally:
            fcntl.flock(lock, fcntl.LOCK_UN)
            scratch.rmdir()
    with open(out_dir / "checks.tsv", "w") as f:
        f.write("tool\top\tlevel\tinput\tok\tout_bytes\tseconds\tcheck_seconds\terror\tcommand\n")
        for cmd, s in unique.items():
            ok, nbytes, sec, err, csec = res[cmd]
            err = " ".join(err.split())  # one TSV cell: a tool's message may hold tabs and newlines
            f.write(f"{s.tool}\t{s.op}\t{s.level}\t{s.inp['path']}\t{'yes' if ok else 'no'}\t{nbytes}\t{sec:.4f}\t{csec:.4f}\t{err}\t{cmd}\n")
    bad = [(c, s) for c, s in unique.items() if not res[c][0]]
    print(f"checks: {len(unique) - len(bad)} of {len(unique)} commands passed in {time.monotonic() - t0:.0f} s", flush=True)
    for c, s in bad:
        print(f"  FAIL {s.tool} {s.op} {s.level} on {s.inp['path']}: {res[c][3]}", flush=True)
    if checks_only:
        return len(bad)
    if bad and spec.get("published"):
        raise SystemExit(f"{len(bad)} commands failed their checks (checks.tsv): a published run times every subject "
                         "or none; fix the tools or the inputs first")
    return timing(name, spec, groups, cpu, out_dir, run_id, res, zipir, sentinels)


def same_build_sources(commit, head):
    """Whether `commit` and `head` hold the same files a peer's build reads, tools/ (its adapters, the pinned versions
    and the build scripts): a commit that touched only zipir's own sources, the engine or the docs keeps every installed
    peer valid. zipir's own adapters read src/ as well, but they are built per run and never pass through this gate."""
    if not commit:
        return False
    r = subprocess.run(["git", "diff", "--quiet", commit, head, "--", "tools"], cwd=ROOT)
    return r.returncode == 0


def installed_receipt(binary):
    """What tools/install.sh wrote down about a tool: {key: value} of the receipt beside its bin folder, or {}."""
    receipt = Path(binary).resolve().parent.parent / "receipt.tsv"
    return dict(l.split("\t", 1) for l in receipt.read_text().splitlines() if "\t" in l) if receipt.exists() else {}


def require_qualified(groups):
    """Every peer a published run times must hold a passing tools/qualify.sh receipt of the current schema for its
    current binary, made on every category of the qualify corpus and at least its sanity and small classes (as
    tools/bench.sh requires by default), covering the levels it is timed at and, when it times small items, its
    records mode, and installed by tools/install.sh on a clean tree from a commit whose build sources equal this
    one's, so the binaries qualified are the ones built from the code being published. zipir's own adapters are built per run and checked by its checks
    phase instead. Returns the problems found, one line each."""
    need = {}
    for _, _, subs in groups:
        for s in subs:
            if s.tool.startswith("zipir-") or s.empty:
                continue
            n = need.setdefault(s.tool, {"levels": set(), "records": False})
            if s.op.startswith("compress"):
                n["levels"].add(s.level)
            n["records"] |= s.op.endswith("-records")
    script = "set -euo pipefail\nsource tools/common.sh\n" + "".join(f"tool_identity {t}\n" for t in sorted(need))
    r = subprocess.run(["bash", "-s"], input=script, cwd=ROOT, capture_output=True, text=True)
    if r.returncode != 0:
        return [f"tools/common.sh tool_identity failed: {r.stderr.strip()}"]
    identity = dict(zip(sorted(need), r.stdout.splitlines()))
    head = subprocess.run(["git", "rev-parse", "HEAD"], cwd=ROOT, capture_output=True, text=True).stdout.strip()
    problems = []
    for tool, n in sorted(need.items()):
        receipt = build.BIN.parent / ".local" / "qualify" / tool / "receipt.tsv"
        if not receipt.exists():
            problems.append(f"{tool}: never qualified (tools/qualify.sh {tool})")
            continue
        rec = dict(l.split("\t", 1) for l in receipt.read_text().splitlines() if "\t" in l)
        if rec.get("schema") != "zipir-qualify-v3":
            problems.append(f"{tool}: its qualify receipt is of an older schema (tools/qualify.sh {tool})")
        if rec.get("category") != "all" or not {"sanity", "small"} <= set(rec.get("classes", "").split()):
            problems.append(f"{tool}: qualified on {rec.get('category')} files of classes {rec.get('classes')}; "
                            f"needs every category and at least sanity and small")
        if rec.get("status") != "pass":
            problems.append(f"{tool}: its qualify receipt did not pass")
        elif rec.get("binary") != identity.get(tool):
            problems.append(f"{tool}: its binary changed since it was qualified")
        missing = n["levels"] - set(rec.get("levels", "").split())
        if missing:
            problems.append(f"{tool}: levels {' '.join(sorted(missing))} were not qualified")
        if n["records"] and rec.get("records") != "pass":
            problems.append(f"{tool}: its records mode was not qualified")
        binary = rec.get("binary", "").split(" ")[0]
        inst = installed_receipt(binary) if binary else {}
        if inst.get("suite_dirty") != "false" or not same_build_sources(inst.get("suite_commit", ""), head):
            problems.append(f"{tool}: installed from {inst.get('suite_commit', 'an unknown commit')[:12]}"
                            f"{' (dirty)' if inst.get('suite_dirty') == 'true' else ''}, whose build sources differ from {head[:12]}'s: "
                            f"tools/install.sh --rebuild {tool}, then tools/qualify.sh {tool}")
    return problems


def _try_lock(f):
    try:
        fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return True
    except BlockingIOError:
        return False


def read_checks(out_dir, every):
    """A run's check results, read back from checks.tsv: command -> (ok, out_bytes, seconds, error)."""
    res = {}
    for r in build.read_tsv(out_dir / "checks.tsv"):
        res[r["command"]] = (r["ok"] == "yes", int(r["out_bytes"] or 0), float(r["seconds"]), r["error"],
                             float(r.get("check_seconds") or r["seconds"]))
    lost = sorted({s.cmd for s in every} - set(res))
    if lost:
        raise SystemExit(f"cannot resume: {len(lost)} commands of this plan were never checked in {out_dir.name}")
    return res


def timing(name, spec, groups, cpu, out_dir, run_id, res, zipir, sentinels):
    """The timed batches, resuming after any whose zebrac output is already on disk; returns how many
    subjects were not timed."""

    est = Estimate()

    def measured(s):
        """A subject's price for its rounds: the store's measurements, or this run's check when it has none
        (the checks ran several at a time, so their times are the rougher source)."""
        ok, _, sec, _, _ = res[s.cmd]
        if not ok:
            return None
        t = est(s)
        return t if s.priced_by != "unmeasured" else sec

    batches = batches_from(groups, measured, spec.get("curve_levels", "all") == "all")
    print_plan(name, spec, batches, measured, "from the checks (they ran several at a time)")
    listing = "\n".join(f"{i:04d}\t{bid}\t{len(subs)}" for i, (bid, _, subs) in enumerate(batches)) + "\n"
    if (out_dir / "batches.tsv").exists() and (out_dir / "batches.tsv").read_text() != listing:
        raise SystemExit(f"cannot resume {run_id}: the plan's batches differ from the run's batches.tsv")
    (out_dir / "batches.tsv").write_text(listing)

    # every subject of the plan whose check failed (batches_from has already left them out), and every subject
    # timed without its start-up twin, so without net figures
    rows, missing = [], []
    for s in {s.cmd: s for _, _, subs in groups for s in subs}.values():
        if not res[s.cmd][0]:
            missing.append((s, "check failed: " + res[s.cmd][3]))
        elif s.twin and not res[s.twin.cmd][0]:
            missing.append((s, "net figures: its start-up twin failed its check: " + res[s.twin.cmd][3]))
    t0 = time.monotonic()
    timed_s, timed_runs, timed_wall = 0.0, 0, 0.0  # the batches timed here, for overhead.txt
    for i, (bid, part, subs) in enumerate(batches):
        rounds, _ = rounds_for(subs, measured, spec)
        raw = out_dir / "raw" / f"{i:04d}.json"
        done = None
        if raw.exists():
            try:
                done = json.loads(raw.read_text())["results"]
            except (ValueError, KeyError):
                done = None
        if done is not None and [z["command"] for z in done] == [s.cmd for s in subs]:
            loads = raw.with_suffix(".load")
            lb, la = map(float, loads.read_text().split()) if loads.exists() else (None, None)
            by_cmd = {s.cmd: z for s, z in zip(subs, done)}
            for s, z in zip(subs, done):
                twin = by_cmd.get(s.twin.cmd) if s.twin else None
                # the rounds it was timed with, from its own output: the store may price it differently now
                rows.append(result_row(run_id, i, bid, z["sample_count"], s, z, twin, res[s.cmd][1], lb, la))
            continue
        load_before = os.getloadavg()[0]
        batch_t0 = time.monotonic()
        argv = ["flock", str(LOCK), "systemd-run", "--user", "--scope", "-q", "-p", "CPUQuota=100%", "-p", "MemoryMax=2G",
                "taskset", "-c", str(cpu), ZEBRAC, "--color", "never", "-q", "-w", str(spec["warmup"]), "-i", str(rounds),
                "-a", str(rounds), "-d", "1", f"--json={raw}", "--", *[s.cmd for s in subs]]
        r = subprocess.run(argv, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        load_after = os.getloadavg()[0]
        if r.returncode != 0:
            print(f"zebrac failed on {bid}: {r.stderr.strip()[:300]}", flush=True)
            missing.extend((s, f"batch {bid}: zebrac exit {r.returncode}") for s in subs if not s.empty)
            raw.unlink(missing_ok=True)
            continue
        raw.with_suffix(".load").write_text(f"{load_before} {load_after}\n")
        results = json.loads(raw.read_text())["results"]
        timed_s += time.monotonic() - batch_t0
        for z in results:
            n = z["sample_count"] + spec["warmup"]
            timed_runs += n
            timed_wall += z["wall_time"]["median"] * n / 1e9
        if [z["command"] for z in results] != [s.cmd for s in subs]:
            raise SystemExit(f"zebrac result order does not match the batch {bid}")
        by_cmd = {s.cmd: z for s, z in zip(subs, results)}
        for s, z in zip(subs, results):
            twin = by_cmd.get(s.twin.cmd) if s.twin else None
            rows.append(result_row(run_id, i, bid, rounds, s, z, twin, res[s.cmd][1], load_before, load_after))
        print(f"[{i + 1}/{len(batches)}] {bid}: {sum(not s.empty for s in subs)} subjects, {rounds} rounds, "
              f"{time.monotonic() - t0:.0f} s so far", flush=True)
    write_results(out_dir / "results.tsv", rows)
    if timed_runs:  # elapsed s, runs, their wall s, overhead s a run: what the next estimate prices between runs
        (out_dir / "overhead.txt").write_text(
            f"{timed_s:.1f} {timed_runs} {timed_wall:.1f} {max(0.0, timed_s - timed_wall) / timed_runs:.6f}\n")
    print(f"results: {out_dir.relative_to(DATA)}/results.tsv, {len(rows)} rows")
    with open(out_dir / "missing.tsv", "w") as f:
        f.write("tool\top\tlevel\tinput\treason\n")
        for s, why in missing:
            f.write(f"{s.tool}\t{s.op}\t{s.level}\t{s.inp['path']}\t{' '.join(str(why).split())}\n")
    if missing:
        print(f"NOT TIMED: {len(missing)} subjects (missing.tsv); the run is incomplete", flush=True)
    import store
    db = store.connect()
    where = "host = ? and fp = ? and fmt = ? and op = ? and level = ? and input_sha = ?"
    before = {k: store.latest(db, where, (store.host(), *k)) for k in sentinels}
    n, replaced, skipped = store.import_run(db, out_dir)
    print(f"store: {n:,} subjects stored, {replaced:,} of them replacing this run's earlier rows" + (f"; not stored (binary changed during the run): {', '.join(skipped)}" if skipped else ""))
    drift = []
    for k, old in before.items():
        new = store.latest(db, where + " and run = ?", (store.host(), *k, run_id))
        if old and new and old[0]["cycles"] and new[0]["cycles"]:
            drift.append(new[0]["cycles"] / old[0]["cycles"] - 1)
    if drift:
        drift.sort()
        med = drift[len(drift) // 2]
        line = f"sentinels: {len(drift)} stored peer subjects moved by a median of {100 * med:+.2f}% in cycles (range {100 * drift[0]:+.1f}% to {100 * drift[-1]:+.1f}%)"
        print(("WARNING: " if abs(med) > 0.03 else "") + line)
        with open(out_dir / "provenance.txt", "a") as f:
            f.write(line + "\n")
    return len(missing)


COLUMNS = ("run", "batch", "batch_id", "part", "format", "op", "tool", "tier", "level", "preset", "lane", "decode_mode",
           "shape_id", "family", "shape", "vis", "size", "roles", "input", "input_encoder", "input_level",
           "plain_bytes", "input_bytes", "output_bytes", "ratio", "rounds", "samples", "failed_samples",
           "wall_median_ns", "wall_mean_ns", "wall_min_ns", "wall_max_ns", "wall_q1_ns", "wall_q3_ns", "wall_std_ns",
           "rss_median_bytes", "rss_max_bytes", "cycles_median", "instructions_median", "minor_faults_median",
           "startup_median_ns", "startup_rss_median_bytes", "net_median_ns", "net_rss_bytes",
           "mbs", "net_mbs", "ghz", "same_bytes_as", "load_before", "load_after")


def result_row(run_id, i, bid, rounds, s, z, twin, out_bytes, lb, la):
    w, m = z["wall_time"], z["peak_rss"]
    plain = int(s.plain["bytes"])
    enc = s.inp if s.op.startswith("decompress") else {}
    # a record file frames each item with a 4-byte length; ratios compare the items' bytes alone
    framing = 4 * int(s.plain.get("items") or 0) if s.op.endswith("-records") else 0
    net = rss_net = None
    if twin and not s.empty:
        net = w["median"] - twin["wall_time"]["median"]
        rss_net = m["median"] - twin["peak_rss"]["median"]
    return {
        "run": run_id, "batch": f"{i:04d}", "batch_id": bid, "part": "startup" if s.empty else s.part,
        "format": s.fmt, "op": s.op, "tool": s.tool, "tier": s.peer["tier"], "level": s.level, "preset": s.preset,
        "lane": s.lane, "decode_mode": s.peer["decode"] if s.op.startswith("decompress") else "-",
        "shape_id": s.plain["id"], "family": s.plain["family"], "shape": s.plain["shape"], "vis": s.plain["vis"],
        "size": s.plain["size"], "roles": s.plain["roles"], "input": s.inp["path"],
        "input_encoder": enc.get("encoder", "-"), "input_level": enc.get("level", "-"),
        "plain_bytes": plain, "input_bytes": s.inp["bytes"], "output_bytes": out_bytes,
        "ratio": (f"{(plain - framing) / (out_bytes - framing):.4f}"
                  if s.op.startswith("compress") and out_bytes and out_bytes > framing and plain > framing else ""),
        "rounds": rounds, "samples": z["sample_count"], "failed_samples": z["failed_sample_count"],
        "wall_median_ns": int(w["median"]), "wall_mean_ns": int(w["mean"]), "wall_min_ns": int(w["min"]),
        "wall_max_ns": int(w["max"]), "wall_q1_ns": int(w["q1"]), "wall_q3_ns": int(w["q3"]), "wall_std_ns": int(w["std_dev"]),
        "rss_median_bytes": int(m["median"]), "rss_max_bytes": int(m["max"]),
        "cycles_median": int(z["cpu_cycles"]["median"]), "instructions_median": int(z["instructions"]["median"]),
        "minor_faults_median": int(z["minor_faults"]["median"]),
        "startup_median_ns": int(twin["wall_time"]["median"]) if twin and not s.empty else "",
        "startup_rss_median_bytes": int(twin["peak_rss"]["median"]) if twin and not s.empty else "",
        "net_median_ns": int(net) if net is not None else "",
        "net_rss_bytes": int(rss_net) if rss_net is not None else "",
        "mbs": f"{plain / (w['median'] / 1e9) / 1e6:.2f}" if w["median"] and plain else "",
        "net_mbs": f"{plain / (net / 1e9) / 1e6:.2f}" if net and net > 0 and plain else "",
        # cycles per wall second: the core's effective clock while the subject ran; a core shared with other work,
        # or a slowed clock, shows here per subject, where the load average only describes the whole machine
        "ghz": f"{z['cpu_cycles']['median'] / w['median']:.3f}" if w["median"] else "",
        "same_bytes_as": ",".join(s.inp.get("same_bytes_as", [])),
        "load_before": f"{lb:.2f}" if lb is not None else "", "load_after": f"{la:.2f}" if la is not None else "",
    }


def write_results(path, rows):
    with open(path, "w") as f:
        f.write("\t".join(COLUMNS) + "\n")
        for r in rows:
            f.write("\t".join(str(r[c]) for c in COLUMNS) + "\n")


def require_zebrac():
    """Stop unless zebrac is there in a version whose numbers hold: 0.6.0 and 0.6.1 count the CPU events of earlier runs too."""
    version = subprocess.run([ZEBRAC, "--version"], capture_output=True, text=True).stdout.strip() if Path(ZEBRAC).exists() else "none"
    if not re.fullmatch(r"zebrac 0\.(6\.[2-9]|7\.\d+)", version):
        raise SystemExit(f"a run needs zebrac 0.6.2 to 0.7.x, found: {version or 'an unknown version'}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("command", choices=("plan", "run", "check"))
    ap.add_argument("--plan", default="demo", choices=sorted(PLANS))
    ap.add_argument("--cpu", type=int, default=6, help="CPU zebrac is pinned to (default 6)")
    ap.add_argument("--jobs", type=int, default=4, help="checks run at once (default 4)")
    ap.add_argument("--zipir", default="wt", help="zipir build to time: a revision builds.py takes (default wt, the "
                    "working tree), or 'adapters' for the installed tools/bin adapters")
    ap.add_argument("--fresh", action="store_true", help="measure every subject, even those the store holds")
    ap.add_argument("--sentinels", type=int, default=6, help="stored peer subjects measured again to catch drift (default 6)")
    ap.add_argument("--resume", metavar="RUN", help="continue run RUN (a folder under the data directory's results/): "
                    "its checks and finished batches are kept, the rest is timed")
    a = ap.parse_args()
    if a.command == "run":
        require_zebrac()
    if a.command in ("run", "check") and not os.environ.get("ZIPIR_MEASURE_SCOPE"):
        # every check, build and batch of a run inside one capped scope: as many cores as it runs checks at once
        # (the timed batches use one of them), and 4 GB; the batches add their own one-core scope inside it
        os.environ["ZIPIR_MEASURE_SCOPE"] = "1"
        argv = ["systemd-run", "--user", "--scope", "-q", "-E", "ZIPIR_MEASURE_SCOPE=1",
                "-p", f"CPUQuota={100 * (a.jobs + 1)}%", "-p", "MemoryMax=4G", sys.executable, "-I", *sys.argv]
        os.execvp(argv[0], argv)
    spec = PLANS[a.plan]
    groups = plan_subjects(spec)
    zipir = None
    if a.zipir != "adapters":
        import builds
        # a plan builds nothing: it uses the build when it exists, and prices zipir from the store otherwise
        zipir = builds.build(a.zipir) if a.command in ("run", "check") else builds.find(a.zipir)
        if zipir:
            have_items = any(s.op.endswith("-records") for _, _, subs in groups for s in subs)
            # a plan only prices: an adapter not built yet stands in as the installed one
            adapters = (builds.adapters(zipir[0]) if a.command in ("run", "check") else
                        {**{f: build.BIN / f"zipir-{f}" for f in builds.RECORD_FORMATS},
                         **builds.adapters_found(zipir[0])}) if have_items else {}
            groups = use_cli(groups, zipir[1], adapters)
            zipir = (*zipir, builds.adapter_key(zipir[0]))
        else:
            print(f"plan: zipir {a.zipir} is not built yet; its subjects are priced from earlier zipir measurements")
    sentinels = ()
    # a plan meant for publication times every tool in the same rounds: it never reads the store's cache
    if spec.get("fresh"):
        a.fresh = True
    if not a.fresh:
        groups, sentinels = drop_stored(groups, zipir, a.sentinels, write=a.command in ("run", "check"))
    seconds = Estimate()
    print(f"plan {a.plan}: {spec['about']}")
    print(f"peers: tier {spec['tier']}; {spec['warmup']} warm-up round; rounds scaled to {spec['target']} s a batch "
          f"({spec['rounds_min']} to {spec['rounds_max']}); plaintext role {spec['size']}")
    batches = batches_from(groups, seconds, spec.get("curve_levels", "all") == "all")
    quiet, loaded = print_plan(a.plan, spec, batches, seconds, "estimate from this host's measurements in the store")
    # before the timing: every distinct command checked once, --jobs at a time (zebrac's start-up between
    # batches is inside the per-run time above)
    unique = {x.cmd: x for _, _, subs in batches for x in subs}
    done = checked_before()
    checks = sum(done.get(x.cmd) or (seconds(x) or 0.0) * CHECK_OVER_RUN for x in unique.values()) / max(a.jobs, 1)
    build_note = "" if zipir or a.zipir == "adapters" else f", plus building zipir {a.zipir}"
    print(f"checks before the timing: {len(unique):,} commands, about {checks / 60:.1f} min at --jobs {a.jobs}{build_note}")
    # the measuring run (checks and timing) is what the plan's time budget covers; preparing a commit for a published
    # run (its peers installed and qualified again, its zipir build) is done once per commit and kept
    prep = 0.0
    if spec.get("published") and a.command == "plan":
        problems = require_qualified(groups)
        stale = sorted({line.split(":", 1)[0] for line in problems})
        if stale:
            # every corpus input written by a rebuilt encoder is stale after it, and built again
            inputs = sum(1 for r in build.read_tsv(DATA / "index.tsv") if r["kind"] == "enc" and r["encoder"] in stale)
            prep = len(stale) * (PREP_S["install"] + PREP_S["qualify"]) + inputs * PREP_S["encode"]
            print(f"before the run: {len(stale)} tools to install from this commit and qualify again, and {inputs:,} "
                  f"inputs they wrote to build again, about {prep / 60:.0f} min (`tools/install.sh --rebuild` one at a "
                  f"time, `tools/qualify.sh --levels all --class sanity,small,medium` three at a time, then "
                  f"`build.py build` for the tiers in use): {' '.join(stale)}")
    prep += PREP_S["zipir"] if build_note else 0.0
    print(f"total: the measuring run {(quiet + checks) / 60:.0f} to {(loaded + checks) / 60:.0f} min; "
          f"preparing this commit {prep / 60:.0f} min{' (its zipir build included)' if build_note else ''}, "
          f"once per commit")
    if a.command == "run":
        not_timed = run(a.plan, spec, groups, a.cpu, a.jobs, zipir, sentinels, a.resume)
        return 1 if not_timed else 0
    if a.command == "check":
        return 1 if run(a.plan, spec, groups, a.cpu, a.jobs, zipir, sentinels, checks_only=True) else 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
