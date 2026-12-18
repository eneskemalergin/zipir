#!/usr/bin/env python3
"""Write the benchmark dashboard of one run from its report.json: a single page that opens from disk.

    python3 -I bench/dashboard/dashboard.py REPORT.json [--run-dir DIR] [--public] --out PAGE

REPORT.json is what bench/lib/report_data.py writes for a run, the same file the report's figures and
table are drawn from, so the page and the report show the same numbers. The run's round-trip checks and
provenance come from run.tsv beside REPORT.json; without it, from --run-dir, the run's results folder
(default: beside the report, ../ from report/report.json).
--public is for a published page: it names the CPU and not the machine, cuts every local path in the
provenance to its file name, and leaves out the plan lines. The report's page is made with:

    python3 -I bench/dashboard/dashboard.py bench/linux-x86-avx2/report.json --public \\
        --out bench/linux-x86-avx2/dashboard.html

What the page shows, codec by codec, is each preset against one fixed comparator, named on the page:
fast against the peer whose first level is fastest, even and dense against the peer whose sweet spot
writes the least, at its middle and sweet-spot levels. One signed figure per codec and preset, where plus
always means zipir is ahead: for fast, the comparator's time over zipir's, less one (+19% is the
comparator taking 19% longer); for even and dense, the bytes the comparator would write at zipir's speed
over zipir's, less one. Each figure is the median over the run's compressible shapes with the 10th to 90th
percentile; the incompressible shapes are shown apart and enter no median. Every comparison pairs zipir and
the comparator timed in the same batch. Nothing is timed or recomputed here: every number is read from the
report.

The page embeds its data, its fonts (Inter and JetBrains Mono, OFL, from assets/fonts/, built by
assets/brand.py) and its script. It wears the Zenteomics Toolchain tokens: zipir is amber, the comparator
blue, every other peer grey; the diverging scale runs blue (a peer ahead) to amber (zipir ahead).
"""

import argparse
import base64
import html
import json
import math
import re
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
PRESETS = ("fast", "even", "dense")
SPEED_SCALE = math.log2(2.8)  # the colour scale saturates at 2.8x faster or slower
SIZE_SCALE = 0.05              # and at 5% smaller or larger
FAMILIES = ("sequencing", "ms", "general", "edge")


# ---- words and numbers ------------------------------------------------------------------------


def signed(v):
    a = 100 * v
    if abs(a) < 0.05:
        return "0.0%"  # no sign on a figure that rounds to nothing
    return f"{a:+.1f}%" if abs(a) < 9.95 else f"{a:+.0f}%"


def ahead_words(v, kind):
    a = abs(100 * v)
    figure = f"{a:.1f}%" if a < 9.95 else f"{a:.0f}%"
    if kind == "speed":
        return f"{figure} {'faster' if v >= 0 else 'slower'}"
    return f"{figure} {'smaller' if v >= 0 else 'larger'}"


def clamp(x, lo=-1.0, hi=1.0):
    return max(lo, min(hi, x))


def norm(v, kind):
    """A position on the colour scale, -1 to 1."""
    return clamp(math.log2(1 + v) / SPEED_SCALE) if kind == "speed" else clamp(v / SIZE_SCALE)


def tone(standing):
    """The colour a figure wears, from its standing in the report alone: amber ahead, grey level, blue behind."""
    return {"ahead": 0.75, "behind": -0.75, "level": 0.0}.get(standing)


def listing(xs):
    xs = list(xs)
    return xs[0] if len(xs) == 1 else ", ".join(xs[:-1]) + " and " + xs[-1] if xs else ""


def median(xs):
    xs = sorted(xs)
    n = len(xs)
    return None if not n else xs[n // 2] if n % 2 else (xs[n // 2 - 1] + xs[n // 2]) / 2


def read_tsv(path):
    rows, head = [], None
    for line in path.read_text().splitlines():
        if not line or line.startswith("#"):
            continue
        cells = line.split("\t")
        if head is None:
            head = cells
        else:
            rows.append(dict(zip(head, cells)))
    return rows


def state(standing):
    """The report's standing (ahead, level or behind: level when the median is within its pair's noise of 1) as words."""
    return {"ahead": "ahead of", "level": "level with", "behind": "behind"}.get(standing, "level with")


# ---- the page's data, read from the report ----------------------------------------------------------


def stat_v(stat):
    """A {median, p10, p90} multiple as positions (multiple less one)."""
    return {k: stat[k] - 1 for k in ("median", "p10", "p90")} if stat and stat.get("median") is not None else None


def cell(report, c, p):
    """One preset's standing against its comparator: the median and spread over compressible shapes, every shape's
    position, and the incompressible shapes apart."""
    v = c["presets"].get(p)
    if not v:
        return None
    kind = "speed" if p == "fast" else "size"
    own = v.get("own_level") if kind == "size" else None  # set where most shapes have no size at equal speed
    stat = stat_v(v["time"] if kind == "speed" else own or v.get("equal_speed"))
    if not stat:
        return None
    cmp_label, cmp_tool = v["comparator"]["label"], v["comparator"]["tool"]
    cname = report["tools"].get(cmp_tool, cmp_tool)
    shapes = []
    beyond = {b["shape"]: b for b in v.get("equal_speed_beyond") or []} if not own else {}
    for r in v["shapes"]:
        if r.get("incompressible"):
            continue
        if kind == "speed":
            x, sec = r["time"] - 1, r["size"] - 1
            text = f"{ahead_words(x, 'speed')} than {cmp_label}; it writes {ahead_words(sec, 'size').replace('smaller', 'more').replace('larger', 'less')} than zipir"
            tag = f"size {signed(sec)}"
        elif own:
            x, sec = r["size"] - 1, r["size"] - 1
            text = f"{ahead_words(x, 'size')} than {cmp_label} at its own level, which takes {r['time']:.2f}x zipir's time"
            tag = f"{r['time']:.2f}x"
        else:
            if r.get("equal_speed") is None:
                continue
            x, sec = r["equal_speed"] - 1, r["size"] - 1
            text = (f"{ahead_words(x, 'size')} than {cname} at zipir's speed; against {cmp_label} itself "
                    f"{ahead_words(sec, 'size')}, which takes {r['time']:.2f}x zipir's time")
            tag = f"{signed(sec)}, {r['time']:.1f}x"
        sst = r.get("time_standing" if kind == "speed" else "own_standing" if own else "equal_speed_standing")
        shapes.append({"shape": r["shape"], "v": x, "sec": sec, "speed": r["time"], "norm": tone(sst), "standing": sst, "noise": r.get("noise"), "mtext": signed(x),
                       "text": text, "tag": tag, "peer": cmp_tool, "level": v["comparator"]["level"], "where": r.get("where") or ""})
    shapes.sort(key=lambda r: r["v"])
    apart = []
    for r in v.get("incompressible") or []:
        x = (r["time"] if kind == "speed" else r["size"]) - 1
        apart.append({"shape": r["shape"], "v": x, "mtext": signed(x),
                      "text": f"{ahead_words(x, kind)} than {cmp_label}" if kind == "speed" else
                      f"{ahead_words(x, 'size')} than {cmp_label} at its own level"})
    med, lo, hi = stat["median"], stat["p10"], stat["p90"]
    standing = (v["time"] if kind == "speed" else own or v["equal_speed"]).get("standing")  # the report's, never recomputed
    st = state(standing)
    out = {"fmt": c["id"], "preset": p, "kind": kind, "n": len(shapes), "value": med, "number": signed(med),
           "word": "level" if st == "level with" else ahead_words(med, kind).split(" ", 1)[1], "norm": tone(standing), "standing": standing,
           "noise": (v.get("noise") or {}).get("median"), "spread": f"{signed(lo)} to {signed(hi)}",
           "range": {"lo": lo, "hi": hi, "nlo": norm(lo, kind), "nhi": norm(hi, kind), "tlo": signed(lo), "thi": signed(hi)},
           "comparator": {"tool": cmp_tool, "name": cname if kind == "size" else cmp_label}, "shapes": shapes, "apart": apart,
           "beyond": [{"shape": s, "where": b.get("where", "")} for s, b in beyond.items()]}
    T = c["name"]
    spread = f"{signed(lo)} to {signed(hi)} over the shapes (10th to 90th percentile)"
    if kind == "speed":
        size = stat_v(v["size"])
        out["context"] = f"with {cmp_label}, inside the noise" if st == "level with" else f"than {cmp_label}"
        out["sub"] = f"size {signed(size['median'])}" if size else ""
        out["headline"] = (f"{T} fast runs {ahead_words(med, 'speed')} than {cmp_label}, the fastest first level"
                           if st != "level with" else f"{T} fast is level with {cmp_label}, the fastest first level, inside the measurement's noise")
        out["detail"] = (f"The median shape's figure; {spread}." + (f" {cmp_label} writes {ahead_words(size['median'], 'size').replace('smaller', 'more').replace('larger', 'less')} than zipir fast." if size else ""))
        out["axis"] = {"label": f"{cmp_label}'s time against zipir's", "left": "slower", "right": "faster", "tag": "size vs it"}
    elif own:
        time, side = v["time"], "slow" if own["zipir_is"] == "slower" else "fast"
        out.update(own=True, word=ahead_words(med, kind).split(" ", 1)[1], noise=None)
        out["comparator"]["name"] = cmp_label
        out["context"] = f"than {cmp_label}, which takes {time['median']:.2f}x its time"
        out["sub"] = f"no level as {side} as zipir"
        out["headline"] = f"{T} {p} writes {ahead_words(med, 'size')} than {cmp_label}, which takes {time['median']:.2f}x its time"
        out["detail"] = (f"The median shape's figure; {spread}. On {own['shapes']} of {len(shapes)} shapes no level of {cname} is as {side} "
                         "as zipir, so there is no size at equal speed to compare.")
        out["axis"] = {"label": f"zipir's size against {cmp_label} at its own level", "left": "larger", "right": "smaller", "tag": "its time"}
    else:
        size, time = stat_v(v["size"]), v["time"]
        out["context"] = f"with {cname} at equal speed, inside the noise" if st == "level with" else f"than {cname} at equal speed"
        out["sub"] = f"{signed(size['median'])} vs {cmp_label}, {time['median']:.1f}x" if size else ""
        out["headline"] = (f"At the same speed, {T} {p} writes {ahead_words(med, 'size')} than {cname}" if st != "level with" else
                           f"At the same speed, {T} {p} is level with {cname}: {cname} would write {abs(100 * med):.1f}% "
                           f"{'more' if med >= 0 else 'less'}, inside the measurement's noise")
        out["detail"] = (f"The median shape's figure; {spread}. Against {cmp_label} itself it writes "
                         f"{ahead_words(size['median'], 'size')} and {cmp_label} takes {time['median']:.2f}x its time." if size else spread)
        if beyond:
            out["detail"] += (f" On {listing(sorted(beyond))} zipir is outside the range of {cname}'s levels, so those shapes enter no median.")
        out["axis"] = {"label": f"zipir's size against {cname} at the same speed", "left": "larger", "right": "smaller",
                       "tag": f"against {cmp_label}: size, time"}
    return out


def decode_view(report, c):
    dv = c.get("decode")
    if not dv or not dv.get("peers"):
        return None
    peers = []
    per_shape = defaultdict(dict)
    st_of = defaultdict(dict)
    for p in dv["peers"]:
        peers.append({"tool": p["tool"], "mode": p["mode"], "time": p["time"], "standing": p["time"].get("standing"),
                      "rss": p["rss"]["median"] if p.get("rss") else None})
        by = defaultdict(list)
        for s in p.get("shapes") or []:
            by[s["shape"]].append(s)
        for shape, rows in by.items():
            mid = sorted(rows, key=lambda s: s["time"])[len(rows) // 2]  # the median input's row, with its own standing
            per_shape[shape][p["tool"]] = mid["time"]
            st_of[shape][p["tool"]] = mid.get("standing")
    by_shape = {}
    modes = {p["tool"]: p["mode"] for p in dv["peers"]}
    for shape, tools in per_shape.items():
        stream = {t: x for t, x in tools.items() if modes[t] == "streaming"}
        if not stream:
            continue
        best = min(stream, key=stream.get)  # the peer closest to zipir, or ahead of it: the smallest time multiple
        r = stream[best]
        name = report["tools"].get(best, best)
        by_shape[shape] = {"tools": tools, "best": best, "ratio": r, "norm": tone(st_of[shape].get(best)), "mtext": signed(r - 1),
                           "text": f"{ahead_words(r - 1, 'speed')} than {name}, the fastest streaming peer on this shape"}
    stream = [p for p in peers if p["mode"] == "streaming" and p["time"].get("median") is not None]
    best = min(stream, key=lambda p: p["time"]["median"]) if stream else None
    ds = dv.get("standing")  # the report's: zipir against the fastest streaming decoder
    if ds and best and ds.get("tool") != best["tool"]:
        best = next((p for p in stream if p["tool"] == ds["tool"]), best)
    if ds and best:
        best = {**best, "time": {**best["time"], "standing": ds.get("standing")}}
    zm = dv["zipir"]["mbs"]["median"] if dv.get("zipir") else None
    head = detail = ""
    if best:
        b = best["time"]
        bn = report["tools"].get(best["tool"], best["tool"])
        head = (f"zipir decompresses {c['name']} level with {bn}, the fastest streaming peer, inside the measurement's noise"
                if b.get("standing") == "level" else
                f"zipir decompresses {c['name']} {ahead_words(b['median'] - 1, 'speed')} than {bn}, the fastest streaming peer")
        detail = (f"{bn} takes {b['median']:.2f}x zipir's time on the median shape and input ({b['p10']:.2f}x to {b['p90']:.2f}x). "
                  f"zipir decodes at a median {zm:.0f} MB/s of output. Inputs: {', '.join(dv['inputs'])}."
                  + (f" {c['decode_note']}" if c.get("decode_note") else ""))
    out = {"peers": peers, "inputs": dv["inputs"], "zipir_mbs": zm, "best": best["tool"] if best else None,
           "headline": head, "detail": detail, "by_shape": by_shape}
    if best:
        b = best["time"]
        x = b["median"] - 1
        level = b.get("standing") == "level"
        out["cell"] = {"kind": "speed", "value": x, "number": signed(x), "standing": b.get("standing"), "norm": tone(b.get("standing")),
                       "word": "level" if level else ("faster" if x >= 0 else "slower"),
                       "context": f"with {bn}, inside the noise" if level else f"than {bn}, the fastest streaming peer",
                       "sub": "", "spread": f"{signed(b['p10'] - 1)} to {signed(b['p90'] - 1)}",
                       "noise": (next((p for p in dv["peers"] if p["tool"] == best["tool"]), {}).get("noise") or {}).get("median"),
                       "shapes": sorted(({"shape": s, "v": d["ratio"] - 1, "norm": d["norm"], "mtext": d["mtext"], "text": d["text"]}
                                         for s, d in by_shape.items()), key=lambda r: r["v"])}
    return out


def items_view(report, c):
    s = c.get("items_summary")
    if not s or not s.get("sets"):
        return None
    nm = lambda t_: report["tools"].get(t_, t_)
    return {"compress": nm(s["compress_comparator"]), "decompress": nm(s["decompress_comparator"]),
            "sets": [{"set": st["set"], "compress": st.get("compress"), "decompress": st.get("decompress"),
                      "faster": [{"tool": nm(f["tool"]), "time": f["time"]} for f in st.get("faster_peers") or []]} for st in s["sets"]]}


def memory_view(report, c):
    mv = c.get("memory")
    if not mv or not mv.get("rows"):
        return None
    rows = []
    for r in mv["rows"]:
        levels = {k: v["rss"]["median"] for k, v in r["levels"].items() if k != "decode" and v.get("rss")}
        base = [v["rss"]["median"] - v["rss_net"]["median"] for v in r["levels"].values() if v.get("rss") and v.get("rss_net")]
        dec = r["levels"].get("decode", {}).get("rss")
        rows.append({"tool": r["tool"], "levels": levels, "decompress": dec["median"] if dec else None,
                     "base": min(base) if base else None})
    peak = lambda r: max(list(r["levels"].values()) + [r["decompress"] or 0])
    rows.sort(key=lambda r: (not r["tool"].startswith("zipir-"), peak(r)))
    z = next((r for r in rows if r["tool"].startswith("zipir-")), None)
    budget = mv.get("budget")
    pb = [r["base"] for r in rows if not r["tool"].startswith("zipir-") and r["base"]]
    head = detail = ""
    if z:
        zp = peak(z)
        head = f"zipir peaks at {zp / 2**20:.2f} MiB" + (f", inside the {budget / 1e6:.0f} MB budget" if budget and zp < budget else "")
        detail = (f"Whole-process peak, the median over the compressible shapes. Before any input zipir's process holds "
                  f"{(z['base'] or 0) / 2**20:.2f} MiB" + (f", a peer's {min(pb) / 2**20:.2f} to {max(pb) / 2**20:.2f} MiB (runtime and shared libraries)." if pb else "."))
    zlv = {c["presets"][p]["zipir"]["level"]: p for p in PRESETS if c["presets"].get(p)}
    return {"rows": rows, "budget": budget, "headline": head, "detail": detail, "zipir_levels": zlv}


def scaling_view(report, c):
    """The codec's compress ladders by preset, each against that preset's own comparator. A series without a lane is
    even's, the one lane a ladder had when only zipir even was timed beside a comparator."""
    lanes = {}
    for s in c.get("scaling") or []:
        if s["op"] == "compress" and len(s["points"]) > 1:
            lanes.setdefault(s.get("lane") or "even", []).append(s)
    if not lanes:
        return None
    return {"lanes": {p: {"anchor": v[0]["anchor_label"], "shapes": [s["shape"] for s in v],
                          "series": [{"shape": s["shape"], "points": [{"bytes": q["bytes"], "time": q["anchor_time"], "zipir_mbs": q["zipir_mbs"],
                                                                         "zipir_rss": q.get("zipir_rss")} for q in s["points"]]}
                                     for s in sorted(v, key=lambda s: s["shape"])]}
                      for p, v in ((p, lanes[p]) for p in PRESETS if p in lanes)}}


def frontier_view(report, c):
    zl = {c["presets"][p]["zipir"]["level"]: p for p in PRESETS if c["presets"].get(p)}
    def pt(f, shape=None):
        z = f["tool"].startswith("zipir-")
        sp = f["speed_vs_zipir_even"]
        return {"shape": shape, "tool": f["tool"], "level": f["level"], "preset": zl.get(f["level"]) if z else "",
                "speed": sp["median"] if isinstance(sp, dict) else sp,
                "ratio": f["ratio"]["median"] if isinstance(f["ratio"], dict) else f["ratio"]}
    fr = c["frontier"]
    return {"shapes": fr["shapes"], "median": [pt(f) for f in fr["median"]],
            "points": [pt(f, f["shape"]) for f in fr["points"]]}


def shape_meta(report, run_dir):
    notes = {}
    for m in (ROOT / "bench" / "corpus" / "shapes.tsv", ):
        if m.exists():
            notes = {r["id"]: r for r in read_tsv(m)}
    out = {}
    inc = set(report["meta"].get("incompressible") or [])
    for s in report["meta"]["shapes"]:
        n = notes.get(s, {})
        out[s] = {"family": "edge" if s in inc else n.get("family", ""), "shape": n.get("shape", s), "vis": n.get("vis", ""),
                  "note": n.get("note", ""), "incompressible": s in inc}
    return out


def public(text):
    """`text` with every absolute or data-folder path cut to its last component, for a published page."""
    return re.sub(r"(?:/[\w.+-]+)+/([\w.+-]+)|\btmp/(?:[\w.+-]+/)*([\w.+-]+)", lambda m: m.group(1) or m.group(2), text)


def run_record(run_tsv, run_dir, published):
    """The run's round-trip count and provenance: (ok, total, provenance text). From run.tsv beside the report, which
    report_data.py writes already scrubbed for publishing, else from the run's folder; (None, None, "") with neither."""
    if run_tsv and run_tsv.exists():
        rows = read_tsv(run_tsv)
        field = lambda k: next((r["value"] for r in rows if r["field"] == k), None)
        ok, total = field("checks_zipir_ok"), field("checks_zipir_total")
        return (int(ok) if ok else None, int(total) if total else None,
                "\n".join(r["value"] for r in rows if r["field"] == "provenance"))
    ok = total = None
    checks = run_dir / "checks.tsv" if run_dir else None
    if checks and checks.exists():
        rows = [r for r in read_tsv(checks) if r["tool"].startswith("zipir-") and not r["input"].startswith("empty")]
        ok, total = sum(r["ok"] == "yes" for r in rows), len(rows)
    prov = ""
    p = run_dir / "provenance.txt" if run_dir else None
    if p and p.exists():
        prov = p.read_text()
        if published:
            prov = public("\n".join(re.sub(r"^tools: .* at (\w+)$", r"tools: the checkout at \1", line)
                                    for line in prov.splitlines() if not line.startswith("plan:")))
    return ok, total, prov


def receipt(report, run_tsv, run_dir, published):
    meta = report["meta"]
    lines = [("$", f"dashboard.py report.json  (run {meta['run']})")]
    ok, total, prov = run_record(run_tsv, run_dir, published)
    if total is not None:
        lines.append(("ok" if ok == total else "warn", f"{ok:,} of {total:,} zipir outputs decoded back to their input"))
    bs, la, rd = meta.get("batch_spread") or {}, meta.get("load_average") or {}, meta.get("rounds") or {}
    rs = meta.get("round_spread") or {}
    if rs:
        lines.append(("..", f"spread of a subject's rounds inside its batch (interquartile range over median): {100 * rs['median']:.1f}% at the "
                            f"median subject, {100 * rs['p90']:.0f}% at the 90th percentile"))
    if bs:
        lines.append(("..", f"the same command timed in two batches differs by {100 * bs['median']:.1f}% at the median, {100 * bs['p90']:.0f}% at the "
                            "90th percentile, as other work slowed whole batches; every ratio here compares tools inside one batch"))
    if rd:
        lines.append(("..", f"rounds per batch {rd['min']} to {rd['max']}; load average {la.get('min', '?')} to {la.get('max', '?')}"))
    lines.append(("..", f"{len(meta.get('compressible') or [])} compressible shapes; {listing(meta.get('incompressible') or [])} apart"))
    lines.append(("..", meta.get("cpu", "")))
    return [{"tag": t, "text": x} for t, x in lines if x], prov


def h1(standing, report):
    parts, apart = [], []
    for p in PRESETS:
        cells = {c["name"]: standing[c["id"]][p] for c in report["codecs"] if standing[c["id"]].get(p)}
        if not cells:
            continue
        by = defaultdict(list)
        for n, cl in cells.items():
            by[cl.get("standing") or "level"].append(n)
        bits = [f"{w} in {listing(v) if len(v) < len(cells) else 'every codec'}" for w, v in
                (("ahead", by["ahead"]), ("level", by["level"]), ("behind", by["behind"]), ("apart", by["apart"])) if v]
        apart += by["apart"]
        parts.append(f"{p} is {listing(bits)}")
    s = "; ".join(parts) + ", level meaning inside the measurement's noise" + (
        " and apart that the comparator trades size for time and has no level at zipir's speed." if apart else ".")
    return s[0].upper() + s[1:]


def build_data(report, run_tsv, run_dir, published):
    formats = [c["id"] for c in report["codecs"]]
    standing = {c["id"]: {p: cell(report, c, p) for p in PRESETS} for c in report["codecs"]}
    views = {}
    for c in report["codecs"]:
        views[c["id"]] = {"standing": standing[c["id"]], "decode": decode_view(report, c), "memory": memory_view(report, c),
                          "scaling": scaling_view(report, c), "frontier": frontier_view(report, c), "items": items_view(report, c),
                          "context": {p: {"mbs": v["zipir"]["mbs"]["median"], "ratio": v["zipir"]["ratio"]["median"], "level": v["zipir"]["level"]}
                                      for p, v in c["presets"].items()} | ({"decode": {"mbs": c["decode"]["zipir"]["mbs"]["median"]}} if c.get("decode") else {}),
                          "incompressible": {p: {"comparator": v["comparator"]["label"], "shapes": v.get("incompressible") or []}
                                             for p, v in c["presets"].items()},
                          "comparators": {k: {"tool": v["tool"], "level": v["level"], "label": v["label"]} for k, v in c["comparators"].items()}}
    grid = defaultdict(dict)
    for f, v in views.items():
        for p in PRESETS:
            cl = v["standing"][p]
            for r in (cl["shapes"] if cl else []):
                grid[r["shape"]][f"{f}:{p}"] = {"norm": r["norm"], "mtext": r["mtext"], "text": r["text"]}
            for r in (cl["apart"] if cl else []):  # incompressible: shown apart, no standing
                grid[r["shape"]][f"{f}:{p}"] = {"norm": None, "mtext": r["mtext"], "text": r["text"]}
            for b in (cl["beyond"] if cl else []):  # measured, but zipir is outside the comparator's levels there
                grid[b["shape"]][f"{f}:{p}"] = {"norm": None, "mtext": "beyond", "text":
                    f"zipir {p} is {b['where'] or 'outside the range'} of {cl['comparator']['name']}, so it has no equal-speed figure on this shape"}
        for shape, d in (v["decode"]["by_shape"].items() if v["decode"] else []):
            grid[shape][f"{f}:decode"] = {"norm": d["norm"], "mtext": d["mtext"], "text": d["text"]}
    meta = shape_meta(report, run_dir)
    rc, prov = receipt(report, run_tsv, run_dir, published)
    m = report["meta"]
    return {"run": m["run"], "formats": formats, "title": {c["id"]: c["name"] for c in report["codecs"]}, "presets": PRESETS,
            "views": {"net": views}, "names": report["tools"], "shapes": meta, "grid": {"net": grid},
            "families": [f for f in FAMILIES if any(x["family"] == f for x in meta.values())],
            "h1": {"net": h1(standing, report)}, "receipt": rc, "provenance": prov,
            "summary": (f"Run {m['run']}: {len(m.get('compressible') or [])} compressible shapes and {listing(m.get('incompressible') or [])} apart, "
                        f"{len(formats)} codecs, every tool timed in the same batches as zipir. Plus means zipir is ahead."),
            "scale": {"speed": round(2 ** SPEED_SCALE, 2), "size": SIZE_SCALE}, "history": {"builds": [], "rows": []},
            **({"notes": notes} if (notes := {c["id"]: c["note"] for c in report["codecs"] if c.get("note")}) else {}),
            "findings": report.get("findings") or []}


# ---- the page -----------------------------------------------------------------------------------


def compact(x):
    """The page's data with every float at 4 significant digits: finer than a pixel on any chart here, and every
    figure the page prints is formatted before it is embedded. Integers (bytes, counts) are kept whole."""
    if isinstance(x, float):
        return float(f"{x:.4g}") if math.isfinite(x) else x
    if isinstance(x, dict):
        return {k: compact(v) for k, v in x.items()}
    if isinstance(x, (list, tuple)):
        return [compact(v) for v in x]
    return x


def favicon():
    """The zipir icon as a data URI, so the page carries its own tab icon."""
    path = ROOT / "assets" / "zipir-icon.svg"
    return "data:image/svg+xml;base64," + base64.b64encode(path.read_bytes()).decode() if path.exists() else ""


def font_face(file, family):
    data = base64.b64encode((ROOT / "assets" / "fonts" / file).read_bytes()).decode()
    return (f"@font-face {{ font-family: '{family}'; src: url(data:font/woff2;base64,{data}) format('woff2'); "
            f"font-weight: 100 900; font-style: normal; font-display: block; }}")


def icon(name="zipir-icon.svg"):
    """A logo file from assets/ (the icon, or the wordmark), inline and without its own title, for the top bar."""
    path = ROOT / "assets" / name
    if not path.exists():
        return ""
    svg = re.sub(r"<title[^>]*>.*?</title>|<desc[^>]*>.*?</desc>", "", path.read_text(), flags=re.S)
    return re.sub(r'\s(width|height)="[^"]*"|\srole="img"|\saria-labelledby="[^"]*"', "", svg, count=4).strip()


TEMPLATE = (HERE / "page.html.in").read_text() if (HERE / "page.html.in").exists() else ""


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("report", type=Path, help="the run's report.json (bench/lib/report_data.py)")
    ap.add_argument("--run-dir", type=Path, help="the run's results folder, for provenance and checks when no run.tsv sits beside the report (default: beside the report)")
    ap.add_argument("--public", action="store_true", help="for a published page: no machine name, local paths or plan lines")
    ap.add_argument("--out", type=Path, required=True, help="the page to write")
    a = ap.parse_args()
    report = json.loads(a.report.read_text())
    run_dir = a.run_dir or (a.report.resolve().parent.parent if a.report.resolve().parent.name == "report" else None)
    data = build_data(report, a.report.resolve().parent / "run.tsv", run_dir, a.public)
    payload = json.dumps(compact(data), separators=(",", ":")).replace("</", "<\\/")
    fonts = font_face("Inter-latin.woff2", "Inter") + "\n" + font_face("JetBrainsMono-latin.woff2", "JetBrains Mono")
    page = (TEMPLATE.replace("__FONTS__", fonts).replace("__ICON__", icon()).replace("__WORDMARK__", icon("wordmark.svg"))
            .replace("__TITLE__", html.escape(f"zipir benchmark, run {report['meta']['run']}")).replace("__FAVICON__", favicon())
            .replace("__DATA__", payload))
    a.out.write_text(page)
    print(f"{a.out} ({a.out.stat().st_size // 1024} KiB)")


if __name__ == "__main__":
    main()
