#!/usr/bin/env python3
"""The aggregation behind the published report and its dashboard: one run's rows from the measurement store, every
comparison between two tools timed in the same zebrac batch. Nothing is timed here.

A time is a ratio of net wall times (wall less the start-up twin, the same command on an empty input) inside one batch,
whose rounds interleave, so both tools share the load of that moment; a size is a ratio of output bytes. Each preset
stands against one fixed comparator per codec (run_comparators). For even and dense, the comparator's bytes at zipir's
speed are read from all its measured levels: each level against zipir in its own batch, carried to the preset through
zipir's three presets timed together in the shape's curve batch (same_batch_positions). Shapes no encoder can shrink
(INCOMPRESSIBLE) are kept apart. report_data.py turns these into report.json.
"""

import math
import re
import sys
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from paths import PEERS  # noqa: E402

DEFLATE_BUDGET = 2_000_000  # peak RSS below 2 MB, as the API reference states
DEFLATE_FORMATS = ("gzip", "zlib", "deflate", "bgzf")  # one engine with four framings: the budget is theirs
FORMATS = ("gzip", "zlib", "deflate", "bgzf", "zstd", "lz4", "snappy")
TITLE = {"gzip": "gzip", "zlib": "zlib", "deflate": "raw DEFLATE", "bgzf": "BGZF", "zstd": "zstd", "lz4": "LZ4",
         "snappy": "Snappy"}
PRESETS = ("fast", "even", "dense")

NAMES = {"gnu-gzip": "GNU gzip", "std-gzip": "Zig std", "std-zlib": "Zig std", "std-zstd": "Zig std",
         "system-zlib": "host zlib", "system-deflate": "host zlib", "zstd-cli": "zstd CLI", "klauspost-zstd": "klauspost",
         "lz4-cli": "lz4 CLI", "aocl-lz4": "AOCL", "google-snappy": "Google snappy", "klauspost-snappy": "klauspost",
         "golang-snappy": "golang/snappy",
         "bgzip-libdeflate": "bgzip+libdeflate", "bgzip-zlib-ng": "bgzip+zlib-ng", "structured-zstd": "structured-zstd",
         "flate2-miniz": "flate2, miniz", "flate2-zlib-rs": "flate2, zlib-rs"}


def short(tool):
    if tool.startswith("zipir-"):
        return "zipir"
    return NAMES.get(tool, re.sub(r"-(gzip|zlib|deflate|bgzf|lz4|snappy)$", "", tool))


# What a reader has to know about a format's peers to read its positions, in the report where there is something: beside
# the presets, and beside decompression (without its full stop, as the report adds the figures it has).
PEER_NOTE = {"lz4": "Every LZ4 peer writes blocks that stand alone, of 64 KiB at its first level and of 4 MiB above it; "
                    "zipir's hold 64 KiB, alone at fast and each referring to the one before at even and dense."}
DECODE_NOTE = {"lz4": "An LZ4 peer decodes into memory for whole blocks of up to 4 MiB. Taking that memory costs the same for every "
                      "larger file, so the peer's time comes closer to zipir's as the input grows"}


def gmean(xs):
    xs = [x for x in xs if x is not None and x > 0]
    return math.exp(sum(math.log(x) for x in xs) / len(xs)) if xs else None


def median(xs):
    xs = sorted(x for x in xs if x is not None)
    if not xs:
        return None
    m = len(xs) // 2
    return xs[m] if len(xs) % 2 else (xs[m - 1] + xs[m]) / 2


def quantile(xs, q):
    xs = sorted(x for x in xs if x is not None)
    return xs[int(round(q * (len(xs) - 1)))] if xs else None


def read_tsv(path):
    rows, header = [], None
    for line in path.read_text().splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        cells = line.split("\t")
        if header is None:
            header = cells
        else:
            rows.append(dict(zip(header, cells)))
    return rows


# Peers ----------------------------------------------------------------------------------------------


def lane_table():
    """tools/peers.tsv: every tool's lanes (level per fast, even, dense) and decode mode."""
    return {r["tool"]: r for r in read_tsv(PEERS)}


# Same-batch positions: one run, every ratio between rows timed in the same batch --------------------------------

INCOMPRESSIBLE = ("random", "compressed")  # shapes no encoder can shrink: shown apart, never in a median with the rest
ZIPIR_LEVEL = {"fast": "1", "even": "5", "dense": "9"}


def run_rows(db, run):
    """Every row one run measured, as dicts; nothing from another run."""
    return [dict(r) for r in db.execute("select * from sample where run = ?", (run,))]


def net_wall(r):
    """Wall time less the start-up twin's, in ns; None when that is not positive (the twin outlasted the command)."""
    if not r["wall"]:
        return None
    w = r["wall"] - r["twin_wall"] if r["twin_wall"] is not None else r["wall"]
    return w if w > 0 else None


def rss_net(r):
    """Peak RSS less the start-up twin's: the memory the work itself took, without the process and its libraries."""
    return r["rss"] - r["twin_rss"] if r["rss"] and r["twin_rss"] is not None else None


def iqr_share(r):
    """The spread of one subject's rounds: interquartile range over the median."""
    return (r["wall_q3"] - r["wall_q1"]) / r["wall"] if r["wall"] and r["wall_q1"] is not None and r["wall_q3"] is not None else None


def spread(xs):
    """Median and 10th to 90th percentile of xs."""
    xs = [x for x in xs if x is not None]
    return {"median": median(xs), "p10": quantile(xs, 0.1), "p90": quantile(xs, 0.9)} if xs else None


def batch_lane(batch):
    return batch.rsplit(".", 1)[1]


def run_comparators(rows, fmt, lanes):
    """The rule of comparators(), on one run's lanes rows: fast is the streaming peer whose first level is fastest over
    the shapes (geometric mean of net speed, for the choice only), curve the streaming peer whose sweet spot writes the
    least, the fastest among equal sizes. A peer that holds the whole input (peers.tsv decode full-buffer) is never one."""
    enc = [r for r in rows if r["fmt"] == fmt and r["op"] == "compress" and r["part"] == "lanes" and not r["tool"].startswith("zipir-")
           and lanes.get(r["tool"], {}).get("decode") != "full-buffer" and net_wall(r)]
    first, sweet = defaultdict(list), defaultdict(list)
    for r in enc:
        lt = lanes[r["tool"]]
        if r["level"] == lt["fast"]:
            first[r["tool"]].append(r)
        if r["level"] == lt["dense"]:
            sweet[r["tool"]].append(r)
    if not first or not sweet:
        return None
    ft = max(first, key=lambda t: gmean([r["plain_bytes"] / net_wall(r) for r in first[t]]))
    size = {t: gmean([r["out_bytes"] / r["plain_bytes"] for r in v]) for t, v in sweet.items()}
    least = min(size.values())
    ct = max((t for t in sweet if size[t] <= least * (1 + 1e-9)), key=lambda t: gmean([r["plain_bytes"] / net_wall(r) for r in sweet[t]]))
    return {"fast": {"tool": ft, "level": lanes[ft]["fast"]}, "curve": {"tool": ct, "level": lanes[ct]["dense"]}}


def size_at_one(pts):
    """pts: [(comparator time over zipir's, comparator bytes over zipir's)], one per comparator level. (bytes, where,
    edge): the bytes where the time ratio is 1, on log size against log time between the two levels around it. When
    no level brackets zipir's speed there is no size at equal speed: bytes is None, where says which side zipir falls
    on, and edge is the nearest level's (time, bytes), so a speed lead never enters a size figure."""
    pts = sorted(p for p in pts if p[0] and p[1])
    if not pts:
        return None, "", None
    if pts[0][0] >= 1:
        return None, "faster than every level", pts[0]
    if pts[-1][0] <= 1:
        return None, "slower than every level", pts[-1]
    for (x0, s0), (x1, s1) in zip(pts, pts[1:]):
        if x0 <= 1 <= x1:
            t = -math.log(x0) / (math.log(x1) - math.log(x0)) if x1 > x0 else 0.0
            return math.exp(math.log(s0) + t * (math.log(s1) - math.log(s0))), "", None
    return None, "", None


def same_batch_positions(rows, fmt, comp, lanes):
    """Per preset, every shape's position against its comparator, from rows timed in the same batch:
    time (comparator net wall over zipir's), size (comparator bytes over zipir's), the pair's noise (the larger
    interquartile share of the two), and for even and dense the comparator's bytes at zipir's speed, from its levels
    beside the preset in the shape's curve batch. A lane level that this batch lacks is read against zipir in its lanes
    batch, whose ratio is carried to the preset through the zipir presets of the curve batch. Returns
    {preset: [per-shape dicts]}."""
    by = defaultdict(dict)
    for r in rows:
        if r["fmt"] == fmt and r["op"] == "compress":
            by[r["batch"]][(r["tool"], r["level"])] = r
    zt = f"zipir-{fmt}"
    lanes_b = {}  # (shape, lane) -> batch
    curve_b = {}  # shape -> batch
    for b, m in by.items():
        r0 = next(iter(m.values()))
        if r0["part"] == "lanes":
            lanes_b[(r0["shape"], batch_lane(b))] = b
        elif r0["part"] == "curve":
            curve_b[r0["shape"]] = b
    out = {}
    for preset in PRESETS:
        c = comp["fast"] if preset == "fast" else comp["curve"]
        clevel = lanes[c["tool"]][preset]
        shapes = []
        for (shape, lane), b in sorted(lanes_b.items()):
            if lane != preset:
                continue
            m = by[b]
            z, cr = m.get((zt, ZIPIR_LEVEL[preset])), m.get((c["tool"], clevel))
            if not z or not cr or not net_wall(z) or not net_wall(cr):
                continue
            row = {"shape": shape, "incompressible": shape in INCOMPRESSIBLE, "time": net_wall(cr) / net_wall(z),
                   "size": cr["out_bytes"] / z["out_bytes"], "noise": max(iqr_share(z) or 0, iqr_share(cr) or 0),
                   "zipir_mbs": z["plain_bytes"] / net_wall(z) * 1e3, "zipir_ratio": z["plain_bytes"] / z["out_bytes"],
                   "comparator_mbs": cr["plain_bytes"] / net_wall(cr) * 1e3, "comparator_ratio": cr["plain_bytes"] / cr["out_bytes"],
                   "zipir_rss": z["rss"], "zipir_rss_net": rss_net(z), "comparator_rss": cr["rss"], "comparator_rss_net": rss_net(cr),
                   "batch": b}
            if preset != "fast" and shape in curve_b:
                cur = by[curve_b[shape]]
                P = cur.get((zt, ZIPIR_LEVEL[preset]))
                pts_all, pts_lane = [], []
                if P and net_wall(P):
                    timed = {lv for (tool, lv), L in cur.items() if tool == c["tool"] and net_wall(L)}
                    for ln in PRESETS:
                        lb = lanes_b.get((shape, ln))
                        if not lb or lanes[c["tool"]][ln] in timed:
                            continue
                        L, Z, Zc = by[lb].get((c["tool"], lanes[c["tool"]][ln])), by[lb].get((zt, ZIPIR_LEVEL[ln])), cur.get((zt, ZIPIR_LEVEL[ln]))
                        if L and Z and Zc and net_wall(L) and net_wall(Z) and net_wall(Zc):
                            p = (net_wall(L) / net_wall(Z) * net_wall(Zc) / net_wall(P), L["out_bytes"] / P["out_bytes"])
                            pts_all.append(p)
                            pts_lane.append(p)
                    lane_levels = {lanes[c["tool"]][ln] for ln in PRESETS}
                    for (tool, lv), L in cur.items():
                        if tool == c["tool"] and lv in timed:
                            p = (net_wall(L) / net_wall(P), L["out_bytes"] / P["out_bytes"])
                            pts_all.append(p)
                            if lv in lane_levels:
                                pts_lane.append(p)
                    row["equal_speed"], row["where"], edge = size_at_one(pts_all)
                    if edge:
                        row["edge_time"], row["edge_size"] = edge
                    row["equal_speed_lanes_only"], _, _ = size_at_one(pts_lane)
            shapes.append(row)
        out[preset] = shapes
    return out


def pairs_positions(rows, fmt, comp, lanes):
    """Per preset, every shape's position read inside its pairs batch (zipir's presets beside its comparators, timed
    together in a zipir-only run): time and size against the comparator's level for the preset, and for even and dense
    the comparator's bytes at zipir's speed from all its levels in that batch. Returns {preset: [per-shape dicts]}."""
    by = defaultdict(dict)
    for r in rows:
        if r["fmt"] == fmt and r["op"] == "compress" and r["part"] == "pairs":
            by[r["batch"]][(r["tool"], r["level"])] = r
    zt = f"zipir-{fmt}"
    out = {p: [] for p in PRESETS}
    for b, m in sorted(by.items()):
        shape = next(iter(m.values()))["shape"]
        for preset in PRESETS:
            c = comp["fast"] if preset == "fast" else comp["curve"]
            z, cr = m.get((zt, ZIPIR_LEVEL[preset])), m.get((c["tool"], lanes[c["tool"]][preset]))
            if not z or not cr or not net_wall(z) or not net_wall(cr):
                continue
            row = {"shape": shape, "incompressible": shape in INCOMPRESSIBLE, "time": net_wall(cr) / net_wall(z),
                   "size": cr["out_bytes"] / z["out_bytes"], "noise": max(iqr_share(z) or 0, iqr_share(cr) or 0), "batch": b}
            if preset != "fast":
                pts = [(net_wall(L) / net_wall(z), L["out_bytes"] / z["out_bytes"]) for (tool, lv), L in m.items()
                       if tool == comp["curve"]["tool"] and net_wall(L)]
                row["equal_speed"], row["where"], _ = size_at_one(pts)
            out[preset].append(row)
    return out
