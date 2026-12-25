#!/usr/bin/env python3
"""Write report.json, the data the published report's figures and tables draw, and measurements.tsv beside it, from
one run's rows in the measurement store. Nothing is timed here.

    python3 -I bench/lib/report_data.py --run RUN [--out PATH]

Every figure compares rows timed in the same zebrac batch of that run: a time is a ratio of net wall times (wall less
the start-up twin) within one batch, a size a ratio of output bytes. Nothing is carried across batches by a fixed
speed or across runs. Each position is the median over the compressible shapes with its 10th to 90th percentile over
shapes; the incompressible shapes (aggregate.INCOMPRESSIBLE), where encoders store their input, are given apart and
enter no median. The same zipir binary timed in two batches of the run sets the run's batch spread, stated beside
the figures: a margin inside it is level.

Units: mbs is MB/s (10^6 bytes a second) of plaintext by net wall time; rss is bytes of peak resident memory, rss_net
the same less the start-up twin's (the process, its libraries and its allocator before any work); ns_per_item is
nanoseconds. A time ratio is the other tool's time over zipir's: above 1, zipir is faster. A size ratio is the other
tool's bytes over zipir's: above 1, zipir writes less.

measurements.tsv holds every row the run measured, one per subject and batch, with the medians as measured.
"""

import argparse
import json
import platform
import re
import sys
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import aggregate as ag  # noqa: E402
import build as corpus  # noqa: E402
import store  # noqa: E402
from paths import DATA  # noqa: E402

STARTUP_SHARE = 0.5   # a small timing whose start-up twin is this share of its wall time or more is flagged
NOISY_IQR = 0.5       # and one whose interquartile range is this share of its median or more


def items_index():
    """A record file's path -> (set id, item label, item count), for the set files and their encodings."""
    out = {}
    for r in corpus.read_tsv(DATA / "index.tsv"):
        if r["kind"] in ("set", "enc") and r.get("items"):
            out[r["path"]] = (r["id"], r["size"], int(r["items"]))
    return out


def label(tool, level):
    """A level as the reader should read it: bgzip with libdeflate passes -l 8 and 9 to libdeflate's levels 10 and 12."""
    if tool == "bgzip-libdeflate" and level in ("8", "9"):
        return f"bgzip -l {level} (libdeflate {10 if level == '8' else 12})"
    return f"{ag.short(tool)} {level}"


def stat(xs, digits=4):
    s = ag.spread(xs)
    return {k: round(v, digits) for k, v in s.items()} if s else None


def flags(r):
    """Why a small timing says too little: no net time, mostly start-up, or rounds far apart. Empty when it is sound."""
    return [f for f, on in (("unusable", ag.net_wall(r) is None),
                            ("start-up", r["twin_wall"] is not None and bool(r["wall"]) and r["twin_wall"] >= STARTUP_SHARE * r["wall"]),
                            ("noisy", (ag.iqr_share(r) or 0) >= NOISY_IQR)) if on]


def pair_standing(ratio, noise):
    """One pair on one shape: level when |ratio - 1| is within the pair's within-batch noise, else ahead or behind."""
    if ratio is None or noise is None:
        return None
    return "level" if abs(ratio - 1) <= noise else "ahead" if ratio > 1 else "behind"


def standing(pos, noise):
    """Where a position stands: level when its median is within its median within-batch pair noise of 1, else ahead
    (above 1: the comparator is slower, or writes more) or behind. The p10 to p90 range is given beside it."""
    if not pos or not noise:
        return None
    return "level" if abs(pos["median"] - 1) <= noise["median"] else "ahead" if pos["median"] > 1 else "behind"


def own_standing(time, size, noise):
    """Where a preset stands against its comparator's own level, when most shapes have no size at equal speed: ahead or
    behind when time and size agree, or one of them is level, and apart when the comparator is faster and writes more, or
    slower and writes less."""
    t, s = standing(time, noise), "level" if abs(size["median"] - 1) < 0.0005 else "ahead" if size["median"] > 1 else "behind"
    said = {t, s} - {"level", None}
    return "level" if not said else said.pop() if len(said) == 1 else "apart"


def preset_block(shapes, preset, comp, lanes):
    c = comp["fast"] if preset == "fast" else comp["curve"]
    level = lanes[c["tool"]][preset]
    main = [s for s in shapes if not s["incompressible"]]
    gaps = []
    for s in main:
        a, lo = s.get("equal_speed"), s.get("equal_speed_lanes_only")
        gaps.append({"shape": s["shape"], "all_levels": round(a, 4) if a else None, "lane_levels_only": round(lo, 4) if lo else None,
                     "where": s.get("where", "")})
    beyond = [{"shape": s["shape"], "where": s["where"], "edge_time": round(s["edge_time"], 4), "edge_size": round(s["edge_size"], 4)}
              for s in main if s.get("where")]
    block = {
        "comparator": {"tool": c["tool"], "level": level, "label": label(c["tool"], level)},
        "zipir": {"level": ag.ZIPIR_LEVEL[preset], "mbs": stat([s["zipir_mbs"] for s in main], 1),
                  "ratio": stat([s["zipir_ratio"] for s in main]), "rss": stat([s["zipir_rss"] for s in main], 0),
                  "rss_net": stat([s["zipir_rss_net"] for s in main], 0)},
        "comparator_point": {"mbs": stat([s["comparator_mbs"] for s in main], 1), "ratio": stat([s["comparator_ratio"] for s in main]),
                             "rss": stat([s["comparator_rss"] for s in main], 0), "rss_net": stat([s["comparator_rss_net"] for s in main], 0)},
        "time": stat([s["time"] for s in main]),
        "size": stat([s["size"] for s in main]),
        "memory": stat([s["comparator_rss"] / s["zipir_rss"] for s in main if s["zipir_rss"]]),
        "memory_net": stat([s["comparator_rss_net"] / s["zipir_rss_net"] for s in main if s["zipir_rss_net"] and s["comparator_rss_net"]]),
        "noise": stat([s["noise"] for s in main]),
        "shapes": [{**{k: (round(v, 4) if isinstance(v, float) else v) for k, v in s.items() if k != "batch"},
                    "time_standing": pair_standing(s["time"], s["noise"]),
                    **({"equal_speed_standing": pair_standing(s.get("equal_speed"), s["noise"])} if preset != "fast" else {})}
                   for s in shapes],
    }
    block["time"]["standing"] = standing(block["time"], block["noise"])
    if preset != "fast":
        found = [s["equal_speed"] for s in main if s.get("equal_speed")]
        # a median needs most of the shapes; without them the preset is read against the comparator's own level
        block["equal_speed"] = stat(found) if 2 * len(found) > len(main) else None
        if block["equal_speed"]:
            block["equal_speed"]["standing"] = standing(block["equal_speed"], block["noise"])
        else:
            sides = [s["where"].split(" ")[0] for s in main if s.get("where")]
            block["own_level"] = {**block["size"], "standing": own_standing(block["time"], block["size"], block["noise"]),
                                  "zipir_is": max(sorted(set(sides)), key=sides.count) if sides else None, "shapes": len(sides)}
            for s in block["shapes"]:
                s["own_standing"] = own_standing(*({"median": s[k]} for k in ("time", "size", "noise")))
        block["equal_speed_lanes_only"] = stat([s.get("equal_speed_lanes_only") for s in main])
        block["equal_speed_shapes"] = gaps
        block["equal_speed_beyond"] = beyond  # shapes where no comparator level brackets zipir's speed: in no median
    block["incompressible"] = [{"shape": s["shape"], "time": round(s["time"], 4), "size": round(s["size"], 4),
                                "zipir_mbs": round(s["zipir_mbs"], 1)} for s in shapes if s["incompressible"]]
    return block


def batch_spread(rows):
    """The same zipir subject timed in two batches of the run (a lanes batch and a curve batch): how far apart its
    net wall times are, |one over the other - 1|, median and 90th percentile over subjects."""
    seen = defaultdict(list)
    for r in rows:
        if r["tool"].startswith("zipir-") and r["op"] == "compress" and r["part"] in ("lanes", "curve") and ag.net_wall(r):
            seen[(r["tool"], r["level"], r["input_sha"])].append(ag.net_wall(r))
    d = [abs(max(v) / min(v) - 1) for v in seen.values() if len(v) > 1]
    return {"median": round(ag.median(d), 4), "p90": round(ag.quantile(d, 0.9), 4), "subjects": len(d)} if d else None


def round_spread(rows):
    """The spread of a subject's rounds inside its batch, interquartile range over median, over the same rows the batch
    spread compares (zipir's compress subjects in the lanes and curve batches): median and 90th percentile over rows."""
    v = [ag.iqr_share(r) for r in rows
         if r["tool"].startswith("zipir-") and r["op"] == "compress" and r["part"] in ("lanes", "curve") and ag.net_wall(r)]
    v = [x for x in v if x is not None]
    return {"median": round(ag.median(v), 4), "p90": round(ag.quantile(v, 0.9), 4), "rows": len(v)} if v else None


def decode_block(rows, fmt, lanes):
    """Decoders on the same compressed input in one batch: each peer's net time over zipir's, over the compressible
    shapes and every input; zipir's own speed; memory raw and net."""
    by = defaultdict(list)
    for r in rows:
        if r["fmt"] == fmt and r["op"] == "decompress" and r["part"] == "lanes":
            by[r["batch"]].append(r)
    ratios, zmbs, zrss, zrss_net, inputs, noise = defaultdict(list), [], [], [], set(), defaultdict(list)
    per_shape = defaultdict(list)
    peer_rss, peer_rss_net = defaultdict(list), defaultdict(list)
    for b, rs in by.items():
        z = next((r for r in rs if r["tool"].startswith("zipir-")), None)
        if not z or not ag.net_wall(z):
            continue
        inputs.add(f"{z['input_encoder']} {z['input_level']}")
        if z["shape"] in ag.INCOMPRESSIBLE:
            continue
        zmbs.append(z["plain_bytes"] / ag.net_wall(z) * 1e3)
        zrss.append(z["rss"])
        zrss_net.append(ag.rss_net(z))
        for r in rs:
            if r is not z and ag.net_wall(r):
                ratios[r["tool"]].append(ag.net_wall(r) / ag.net_wall(z))
                tr, nz = ag.net_wall(r) / ag.net_wall(z), max(ag.iqr_share(r) or 0, ag.iqr_share(z) or 0)
                per_shape[r["tool"]].append({"shape": z["shape"], "input": f"{z['input_encoder']} {z['input_level']}",
                                             "time": round(tr, 4), "noise": round(nz, 4), "standing": pair_standing(tr, nz)})
                noise[r["tool"]].append(max(ag.iqr_share(r) or 0, ag.iqr_share(z) or 0))
                peer_rss[r["tool"]].append(r["rss"])
                peer_rss_net[r["tool"]].append(ag.rss_net(r))
    if not zmbs:
        return None
    peers = [{"tool": t, "mode": lanes.get(t, {}).get("decode", "streaming"),
              "time": {**stat(v), "standing": standing(stat(v), stat(noise[t]))}, "noise": stat(noise[t]), "shapes": sorted(per_shape[t], key=lambda s: (s["shape"], s["input"])),
              "rss": stat(peer_rss[t], 0), "rss_net": stat(peer_rss_net[t], 0)} for t, v in sorted(ratios.items())]
    stream = [q for q in peers if q["mode"] == "streaming"]
    fastest = min(stream, key=lambda q: q["time"]["median"]) if stream else None
    # the codec's decode standing: zipir against its fastest streaming decoder
    return {"inputs": sorted(inputs), "zipir": {"mbs": stat(zmbs, 1), "rss": stat(zrss, 0), "rss_net": stat(zrss_net, 0)},
            "standing": {"tool": fastest["tool"], "time": fastest["time"]["median"], "standing": fastest["time"]["standing"]} if fastest else None,
            "peers": peers}


def memory_block(rows, fmt):
    """Peak memory per tool and level on the compressible shapes, raw and less the start-up twin, medians over shapes."""
    by = defaultdict(lambda: defaultdict(list))
    for r in rows:
        if r["fmt"] == fmt and r["part"] == "lanes" and r["shape"] not in ag.INCOMPRESSIBLE and r["rss"]:
            key = r["level"] if r["op"] == "compress" else "decode"
            by[r["tool"]][key].append(r)
    return {"budget": ag.BUDGET if fmt in ag.BUDGET_FORMATS else None,
            "rows": [{"tool": t, "levels": {lv: {"rss": stat([r["rss"] for r in rs], 0), "rss_net": stat([ag.rss_net(r) for r in rs], 0)}
                                            for lv, rs in sorted(v.items())}} for t, v in sorted(by.items())]}


def frontier_block(rows, fmt):
    """Every tool and level against zipir's even preset on each shape: speed relative to zipir even (above 1, faster)
    from the row's own batch, carried to zipir even through the zipir presets timed together in the shape's curve
    batch, and ratio. Per shape, then the median over the compressible shapes for each tool and level."""
    by = defaultdict(dict)
    for r in rows:
        if r["fmt"] == fmt and r["op"] == "compress" and r["part"] in ("lanes", "curve"):
            by[r["batch"]][(r["tool"], r["level"])] = r
    zt = f"zipir-{fmt}"
    curve = {}
    for m in by.values():
        r0 = next(iter(m.values()))
        if r0["part"] == "curve":
            curve[r0["shape"]] = m
    pts = []
    for b, m in by.items():
        r0 = next(iter(m.values()))
        shape, cur = r0["shape"], curve.get(r0["shape"])
        ze_row = cur.get((zt, "5")) if cur else None
        if not ze_row or not ag.net_wall(ze_row):
            continue
        ze = ag.net_wall(ze_row)
        if r0["part"] == "curve":
            zb = zc = None
        else:
            zl = ag.ZIPIR_LEVEL[ag.batch_lane(b)]
            zb, zc = m.get((zt, zl)), cur.get((zt, zl))
            if not zb or not zc or not ag.net_wall(zb) or not ag.net_wall(zc):
                continue
        for (tool, lv), r in m.items():
            if not ag.net_wall(r) or not r["out_bytes"]:
                continue
            if tool == zt and r0["part"] == "lanes":
                continue  # zipir's presets come from the curve batch, where all three sit together
            t = ag.net_wall(r) if zb is None else ag.net_wall(r) / ag.net_wall(zb) * ag.net_wall(zc)
            pts.append({"shape": shape, "tool": tool, "level": lv, "speed_vs_zipir_even": round(ze / t, 4),
                        "ratio": round(r["plain_bytes"] / r["out_bytes"], 4)})
    by_point = defaultdict(list)
    for p in pts:
        if p["shape"] not in ag.INCOMPRESSIBLE:
            by_point[(p["tool"], p["level"])].append(p)
    shapes = {p["shape"] for p in pts if p["shape"] not in ag.INCOMPRESSIBLE}
    full = {k: v for k, v in by_point.items() if {p["shape"] for p in v} == shapes}
    return {"shapes": len(shapes),
            "median": [{"tool": t, "level": lv, "speed_vs_zipir_even": stat([p["speed_vs_zipir_even"] for p in v]),
                        "ratio": stat([p["ratio"] for p in v])} for (t, lv), v in sorted(full.items())],
            "points": sorted(pts, key=lambda p: (p["shape"], p["tool"], p["level"]))}


def scaling_block(rows, fmt):
    """The size ladder, one batch per rung: per shape, operation and lane, zipir against the anchor timed with it, as
    the anchor's net time over zipir's at each rung (the comparison the run supports), with each tool's net wall MB/s
    and peak memory beside it as context (absolute speeds move with the run's batch spread). A flagged pair gives no point."""
    by = defaultdict(list)
    for r in rows:
        if r["fmt"] == fmt and r["part"] == "ladder" and ag.net_wall(r):
            by[r["batch"]].append(r)
    series = defaultdict(list)
    for b, rs in by.items():
        z = next((r for r in rs if r["tool"].startswith("zipir-")), None)
        if not z:
            continue
        for r in rs:
            if r is z or flags(r) or flags(z):
                continue
            series[(z["shape"], z["op"], ag.batch_lane(b), r["tool"], r["level"], z["level"])].append((z, r))
    out = []
    for (shape, op, lane, tool, lv, zl), pairs in sorted(series.items()):
        pts = sorted(({"bytes": z["plain_bytes"], "anchor_time": round(ag.net_wall(a) / ag.net_wall(z), 4),
                       "zipir_mbs": round(z["plain_bytes"] / ag.net_wall(z) * 1e3, 1), "anchor_mbs": round(a["plain_bytes"] / ag.net_wall(a) * 1e3, 1),
                       "zipir_rss": z["rss"], "anchor_rss": a["rss"], "zipir_rss_net": ag.rss_net(z), "anchor_rss_net": ag.rss_net(a)}
                      for z, a in pairs), key=lambda p: p["bytes"])
        if len(pts) > 1:
            out.append({"shape": shape, "op": op, "lane": lane, "zipir_level": zl, "anchor": tool, "anchor_level": lv,
                        "anchor_label": label(tool, lv), "points": pts})
    return out or None


def decode_note(codec):
    """The format's note on decompression (aggregate.DECODE_NOTE), with the fastest streaming decoder's time over zipir's
    at the smallest and the largest size of the ladders, each the median over the shapes that have it."""
    text, tool = ag.DECODE_NOTE[codec["id"]], codec["decode"]["standing"]["tool"]
    at = defaultdict(list)
    for s in codec["scaling"] or []:
        if s["op"] == "decompress" and s["anchor"] == tool:
            for p in s["points"]:
                at[p["bytes"]].append(p["anchor_time"])
    if len(at) < 2:
        return text + "."
    lo, hi = min(at), max(at)
    return f"{text}: {ag.short(tool)} takes {ag.median(at[lo]):.2f}x zipir's time at {lo >> 20} MiB and {ag.median(at[hi]):.2f}x at {hi >> 20} MiB."


def items_block(rows, fmt, items_of):
    """Small items, batch by batch: zipir and every peer on one record file, time per item net and raw, the peer's
    net time over zipir's, ratio without the 4-byte length before each item. A row whose net time is not positive is
    unusable; one whose start-up is half its wall time or more, or whose interquartile range is half its median or
    more, is flagged, and a flagged pair gets no time ratio."""
    by = defaultdict(list)
    for r in rows:
        if r["fmt"] == fmt and r["part"] == "items":
            by[r["batch"]].append(r)
    out = []
    for b, rs in sorted(by.items()):
        r0 = rs[0]
        key = items_of.get(r0["input"])
        if not key:
            continue
        set_id, size, n = key
        framing = 4 * n

        def entry(r):
            net = ag.net_wall(r)
            ratio = ((r["plain_bytes"] - framing) / (r["out_bytes"] - framing)
                     if r["op"] == "compress-records" and r["out_bytes"] and r["out_bytes"] > framing else None)
            return {"tool": r["tool"], "level": r["level"], "ns_per_item": round(net / n, 1) if net else None,
                    "ns_per_item_raw": round(r["wall"] / n, 1) if r["wall"] else None,
                    "ratio": round(ratio, 4) if ratio else None, "flags": flags(r)}
        z = next((r for r in rs if r["tool"].startswith("zipir-")), None)
        ze = entry(z) if z else None
        peers = []
        for r in rs:
            if r is z:
                continue
            e = entry(r)
            if ze and ze["ns_per_item"] and e["ns_per_item"] and not ze["flags"] and not e["flags"]:
                e["time"] = round(e["ns_per_item"] / ze["ns_per_item"], 4)
                e["time_raw"] = round(e["ns_per_item_raw"] / ze["ns_per_item_raw"], 4)
            peers.append(e)
        out.append({"set": set_id, "items": size, "item_count": n, "op": r0["op"].removesuffix("-records"),
                    "lane": ag.batch_lane(b) if r0["op"] == "compress-records" else "",
                    "input": f"{r0['input_encoder']} {r0['input_level']}" if r0["op"] != "compress-records" else "",
                    "zipir": ze, "peers": peers})
    return out or None


def items_summary(items, comp_even, decode):
    """Small items per set, against the codec's comparator: compressing at even, the even comparator's time per item
    over zipir's; decompressing, the fastest streaming decoder's (from the same codec's decode). Each is the median over
    the set's item sizes and input levels, with p10 and p90; flagged pairs carry no time and are left out. Peers that
    beat zipir on a set, by median, are listed with it."""
    if not items:
        return None
    fast_dec = min((p for p in decode["peers"] if p["mode"] == "streaming" and p["time"]), key=lambda p: p["time"]["median"])["tool"] if decode else None
    sets = sorted({it["set"] for it in items})
    out = {"compress_comparator": comp_even, "decompress_comparator": fast_dec, "sets": []}
    for s in sets:
        row = {"set": s}
        for op, tool, lane in (("compress", comp_even, "even"), ("decompress", fast_dec, None)):
            ts = [p["time"] for it in items if it["set"] == s and it["op"] == op and (lane is None or it["lane"] == lane)
                  for p in it["peers"] if p["tool"] == tool and "time" in p]
            row[op] = stat(ts)
        faster = defaultdict(list)
        for it in items:
            if it["set"] == s and it["op"] == "compress" and it["lane"] == "even":
                for p in it["peers"]:
                    if "time" in p:
                        faster[p["tool"]].append(p["time"])
        row["faster_peers"] = [{"tool": t, "time": stat(v)} for t, v in sorted(faster.items()) if ag.median(v) < 1]
        out["sets"].append(row)
    return out


MEASURED = ("format", "part", "op", "tool", "level", "shape", "size", "input", "input_encoder", "input_level",
            "plain_bytes", "input_bytes", "output_bytes", "rounds", "wall_median_ns", "wall_q1_ns", "wall_q3_ns",
            "startup_wall_ns", "net_wall_ns", "cycles_median", "startup_cycles", "instructions_median", "peak_rss_bytes",
            "startup_rss_bytes", "run", "batch", "build", "load", "cpu", "items")


def provenance_cpu(run):
    """The CPU the run timed on, from its provenance (`host: MODEL; KERNEL`), never from the host building a report."""
    for line in (DATA / "results" / run / "provenance.txt").read_text().splitlines():
        if line.startswith("host: "):
            return line[len("host: "):].split(";", 1)[0].strip()
    raise SystemExit(f"{run}: no host line in its provenance")


def count_peaks(rows, run):
    """Put the peaks of the run's peaks.tsv, which are exact, in place of zebrac's, which are rounded (peaks.py)."""
    path = DATA / "results" / run / "peaks.tsv"
    if not path.exists():
        raise SystemExit(f"{run} has no peaks.tsv; count its memory first: python3 -I bench/lib/peaks.py {run}")
    peaks = {(p["tool"], p["op"], p["level"], p["input"]): int(p["peak_bytes"]) for p in corpus.read_tsv(path)}
    for r in rows:
        whole = r["op"] == "decompress"
        empty = f"empty/{r['fmt']}.{corpus.EXT[r['fmt']]}" if whole else "empty/plain"
        r["rss"], r["twin_rss"] = (peaks[r["tool"], r["op"], r["level"], path] for path in (r["input"], empty))


def measured_rows(rows, cpu, items_of):
    """Every measured subject, one row each, as a reader opens them: what ran on what, its medians as measured
    (start-up twin beside it, net time = wall less start-up), the build that ran it, the load before its batch, the
    CPU, and for a record file its item count. No speed or position is derived here."""
    def n(x):
        return "" if x is None else f"{x:.0f}" if isinstance(x, float) else str(x)
    out = []
    for r in sorted(rows, key=lambda r: (r["fmt"], r["part"], r["op"], r["tool"], str(r["level"]), r["shape"], r["size"], r["input"], r["batch"])):
        net = r["wall"] - r["twin_wall"] if r["wall"] is not None and r["twin_wall"] is not None else None
        items = items_of.get(r["input"], (None, None, None))[2] if r["op"].endswith("-records") else None
        out.append([r["fmt"], r["part"], r["op"], r["tool"], r["level"], r["shape"], r["size"], r["input"], r["input_encoder"],
                    r["input_level"], n(r["plain_bytes"]), n(r["input_bytes"]), n(r["out_bytes"]), n(r["n"]), n(r["wall"]),
                    n(r["wall_q1"]), n(r["wall_q3"]), n(r["twin_wall"]), n(net), n(r["cycles"]), n(r["twin_cycles"]),
                    n(r["instr"]), n(r["rss"]), n(r["twin_rss"]), r["run"], r["batch"], r["fp"],
                    "" if r["load"] is None else f"{r['load']:.2f}", cpu, "" if items is None else str(items)])
    return out


def read_measured(path):
    """measurements.tsv back as rows in the store's names, the only input a report is built from."""
    def num(x, f=float):
        return f(x) if x != "" else None
    rows = []
    for r in corpus.read_tsv(path):
        rows.append({"fp": r["build"], "tool": r["tool"], "op": r["op"], "level": r["level"], "input_sha": r["input"],
                     "input": r["input"], "fmt": r["format"], "shape": r["shape"], "size": r["size"], "part": r["part"],
                     "plain_bytes": num(r["plain_bytes"], int), "input_bytes": num(r["input_bytes"], int),
                     "out_bytes": num(r["output_bytes"], int), "input_encoder": r["input_encoder"], "input_level": r["input_level"],
                     "n": num(r["rounds"], int), "cycles": num(r["cycles_median"]), "instr": num(r["instructions_median"]),
                     "wall": num(r["wall_median_ns"]), "wall_q1": num(r["wall_q1_ns"]), "wall_q3": num(r["wall_q3_ns"]),
                     "rss": num(r["peak_rss_bytes"]), "twin_wall": num(r["startup_wall_ns"]), "twin_cycles": num(r["startup_cycles"]),
                     "twin_rss": num(r["startup_rss_bytes"]), "run": r["run"], "batch": r["batch"], "load": num(r["load"]),
                     "cpu": r["cpu"], "items": num(r["items"], int)})
    return rows


PUBLIC_PATH = re.compile(r"(?:/[\w.+-]+)+/([\w.+-]+)|\btmp/(?:[\w.+-]+/)*([\w.+-]+)")


def run_lines(run):
    """run.tsv: what a report page shows of the run beyond its measurements: how many of zipir's outputs decoded back
    (checks.tsv, the empty start-up inputs left out), how many of every tool's (with them), and the provenance lines, with every path cut to its last
    component, the tools checkout named only by its commit and the plan's private lines left out."""
    d = DATA / "results" / run
    every = corpus.read_tsv(d / "checks.tsv")
    rows = [r for r in every if r["tool"].startswith("zipir-") and not r["input"].startswith("empty")]
    out = [(f"checks_{who}_{k}", str(v)) for who, rs in (("zipir", rows), ("all", every))
           for k, v in (("ok", sum(r["ok"] == "yes" for r in rs)), ("total", len(rs)))]
    for line in (d / "provenance.txt").read_text().splitlines():
        if line.startswith("plan:"):
            continue
        line = re.sub(r"^tools: .* at (\w+)$", r"tools: the checkout at \1", line)
        out.append(("provenance", PUBLIC_PATH.sub(lambda m: m.group(1) or m.group(2), line)))
    return out


def build_report(rows):
    """report.json from measurements.tsv's rows alone (read_measured)."""
    run = rows[0]["run"]
    lanes = ag.lane_table()
    items_of = {r["input"]: (r["shape"], r["size"], r["items"]) for r in rows if r["items"]}
    zipir_keys = sorted({r["fp"] for r in rows if r["tool"].startswith("zipir-") and "#adapters-" not in r["fp"]})
    shapes = sorted({r["shape"] for r in rows if r["part"] == "lanes" and r["op"] == "compress"})
    loads = [r["load"] for r in rows if r["load"] is not None]
    rounds = [r["n"] for r in rows if r["part"] == "lanes" and r["n"]]
    curve = [r["n"] for r in rows if r["part"] == "curve" and r["n"]]
    ghz = [r["cycles"] / r["wall"] for r in rows if r["cycles"] and r["wall"]]
    codecs = []
    for fmt in ag.FORMATS:
        comp = ag.run_comparators(rows, fmt, lanes)
        if not comp:
            print(f"warning: {fmt} left out of the report: no streaming peer was timed at its fast and dense lanes",
                  file=sys.stderr)
            continue
        pos = ag.same_batch_positions(rows, fmt, comp, lanes)
        codecs.append({
            "id": fmt, "name": ag.TITLE[fmt],
            "comparators": {k: {**v, "label": label(v["tool"], v["level"])} for k, v in comp.items()},
            "presets": {p: preset_block(pos[p], p, comp, lanes) for p in ag.PRESETS},
            "decode": decode_block(rows, fmt, lanes), "memory": memory_block(rows, fmt),
            "frontier": frontier_block(rows, fmt), "scaling": scaling_block(rows, fmt), "items": items_block(rows, fmt, items_of)})
        codecs[-1]["items_summary"] = items_summary(codecs[-1]["items"], comp["curve"]["tool"], codecs[-1]["decode"])
        if fmt in ag.PEER_NOTE:
            codecs[-1]["note"] = ag.PEER_NOTE[fmt]
        if fmt in ag.DECODE_NOTE and (codecs[-1]["decode"] or {}).get("standing"):
            codecs[-1]["decode_note"] = decode_note(codecs[-1])
    meta = {"run": run, "zipir_build": zipir_keys, "cpu": rows[0]["cpu"], "machine": platform.machine(),
            "date": run[:15], "basis": "net wall time, every ratio inside one batch",
            "shapes": shapes, "compressible": [s for s in shapes if s not in ag.INCOMPRESSIBLE],
            "incompressible": [s for s in shapes if s in ag.INCOMPRESSIBLE], "batch_spread": batch_spread(rows),
            "round_spread": round_spread(rows),
            "load_average": {"min": round(min(loads), 1), "max": round(max(loads), 1)} if loads else None,
            "rounds": ({"min": min(rounds), "max": max(rounds), "share_at_min": round(sum(n == min(rounds) for n in rounds) / len(rounds), 3),
                        "curve_share_at_min": round(sum(n == min(rounds) for n in curve) / len(curve), 3) if curve else None}
                       if rounds else None),
            "ghz_median": round(ag.median(ghz), 3) if ghz else None}
    report = {"meta": meta, "tools": {t: ag.short(t) for t in sorted({r["tool"] for r in rows})}, "codecs": codecs}
    import report_readme
    report["findings"] = report_readme.findings(report)  # the README's words, so the page needs to compute none
    return report


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    src = ap.add_mutually_exclusive_group(required=True)
    src.add_argument("--run", help="write DIR's measurements.tsv and run.tsv from this run in the store, then report.json")
    src.add_argument("--tsv", metavar="DIR", help="build DIR/report.json from DIR/measurements.tsv alone; no store")
    ap.add_argument("--out", help="the report.json to write (default: DIR/report.json, or the run folder's report/)")
    a = ap.parse_args()
    if a.run:
        out = Path(a.out) if a.out else DATA / "results" / a.run / "report" / "report.json"
        out.parent.mkdir(parents=True, exist_ok=True)
        db = store.connect(readonly=True)
        rows = ag.run_rows(db, a.run)
        if not rows:
            raise SystemExit(f"the store holds no rows of run {a.run}")
        count_peaks(rows, a.run)
        table = measured_rows(rows, provenance_cpu(a.run), items_index())
        out.with_name("measurements.tsv").write_text("\t".join(MEASURED) + "\n" + "".join("\t".join(map(str, r)) + "\n" for r in table))
        out.with_name("run.tsv").write_text("field\tvalue\n" + "".join(f"{k}\t{v}\n" for k, v in run_lines(a.run)))
    else:
        out = Path(a.out) if a.out else Path(a.tsv) / "report.json"
    rows = read_measured(out.with_name("measurements.tsv") if a.run else Path(a.tsv) / "measurements.tsv")
    report = build_report(rows)
    out.write_text(json.dumps(report, indent=1, sort_keys=False) + "\n")
    print(f"{out}: {len(report['codecs'])} codecs, {len(report['meta']['shapes'])} shapes, from {len(rows):,} measured rows")


if __name__ == "__main__":
    main()
