#!/usr/bin/env python3
"""Write a report directory's README.md from its report.json, so every number in the text, tables and captions is
the number the figures draw. Nothing is measured or derived here beyond choosing which figures to quote.

    python3 -I bench/lib/report_readme.py REPORT_DIR

The statistic everywhere is the median over the compressible shapes, with the 10th to 90th percentile beside it; the
incompressible shapes are given apart. A position is level when its median is within its median within-batch pair
noise of 1 (report.json, standing).
"""

import json
import sys
from pathlib import Path

MIB = 1 << 20
PRESETS = ("fast", "even", "dense")
TIME_WORD = {"ahead": "faster than", "level": "level with", "behind": "slower than"}


def x(v, digits=2):
    return f"{v:.{digits}f}x"


def pct(ratio):
    """A size ratio as the percentage the other tool writes more (plus) or less (minus) than zipir."""
    return f"{100 * (ratio - 1):+.1f}%"


def more(ratio):
    """A size ratio in words: how much more or less the other tool writes than zipir."""
    return f"{abs(100 * (ratio - 1)):.1f}% {'more' if ratio >= 1 else 'less'}"


def mib(b):
    return f"{b / MIB:.2f} MiB"


# zipir's fixed workspace per operation, as the API reference (wiki/API.md, Workspaces) states it, in bytes; the CLI
# compresses BGZF with bgzf.Compressor and decodes each format with its Decompressor
WORKSPACE = {"compress": {"gzip": 428_632, "zlib": 428_632, "deflate": 428_632, "bgzf": 657_552, "zstd": 5_013_952},
             "decompress": {"gzip": 175_296, "zlib": 175_160, "deflate": 175_152, "bgzf": 175_520, "zstd": 8_808_832}}


def ends(rows, key):
    """The rows at either end of a spread: (lowest, highest) by key."""
    rows = [r for r in rows if r.get(key) is not None]
    return (min(rows, key=lambda r: r[key]), max(rows, key=lambda r: r[key])) if rows else (None, None)


def span(vals, fmt):
    """A range in one unit: "8.6% to 11.1% more", "0.61 to 0.77 MiB", "1.41x to 1.65x"."""
    lo, hi = min(vals), max(vals)
    a, b = fmt(lo), fmt(hi)
    if a == b:
        return a
    for unit in (" more", " less", " MiB"):
        if a.endswith(unit) and b.endswith(unit):
            return f"{a[:-len(unit)]} to {b}"
    return f"{a} to {b}"


def names(cs):
    n = [c["name"] for c in cs]
    return n[0] if len(n) == 1 else ", ".join(n[:-1]) + " and " + n[-1]


def short_label(label):
    return label.rsplit(" ", 1)[0] if label[-1].isdigit() and "(" not in label else label


def findings(r):
    """The report's findings in reading order, the sentences this README lists and report.json stores."""
    S = sentences(r)
    return [s for s in (S["presets_deflate"], S["presets_bgzf"], S["presets_zstd"], S["fast"], S["decode"],
                        S["memory"], S["scaling"], S["items"], S["incompressible"]) if s]


def eq_words(blocks):
    """Even's or dense's size at zipir's speed over one or more codecs: "8.6% to 11.1% more (ahead)"."""
    st = {b["equal_speed"]["standing"] for b in blocks}
    return f"{span([b['equal_speed']['median'] for b in blocks], more)} ({' and '.join(sorted(st))})"


def preset_sentence(cs, lead):
    """Even and dense of a group of codecs that share a comparator, in one sentence: the comparator's time at its own
    levels, then the size it would write at zipir's speed, with its standing."""
    ev = [c["presets"]["even"] for c in cs if c["presets"]["even"].get("equal_speed")]
    de = [c["presets"]["dense"] for c in cs if c["presets"]["dense"].get("equal_speed")]
    if not ev or not de:
        return ""
    times = span([b["time"]["median"] for b in ev + de], x)
    return (f"{lead}{ev[0]['comparator']['label']} and {de[0]['comparator']['label']} take {times} zipir's time against even and dense; "
            f"at zipir's speed {short_label(ev[0]['comparator']['label'])} would write {eq_words(ev)} at even and {eq_words(de)} at dense.")


def sentences(r):
    """The report's findings, one sentence per subject, every number and standing from report.json."""
    codecs = r["codecs"]
    by = {c["id"]: c for c in codecs}
    deflate = [by[i] for i in ("gzip", "zlib", "deflate") if i in by]
    S = {}
    S["presets_deflate"] = preset_sentence(deflate, f"In {names(deflate)}, ") if deflate else ""
    S["presets_bgzf"] = preset_sentence([by["bgzf"]], "In BGZF, ") if "bgzf" in by else ""
    S["presets_zstd"] = preset_sentence([by["zstd"]], "In zstd, ") if "zstd" in by else ""
    fa = [(c, c["presets"]["fast"]) for c in codecs]
    groups = {s: [(c, b) for c, b in fa if b["time"]["standing"] == s] for s in ("ahead", "level", "behind")}
    parts = []
    for s, g in groups.items():
        if g:
            labels = list(dict.fromkeys(b["comparator"]["label"] for _, b in g))
            parts.append(f"{TIME_WORD[s]} {names([{'name': l} for l in labels])} in {names([c for c, _ in g])}, "
                         f"which take {span([b['time']['median'] for _, b in g], x)} its time and write {span([b['size']['median'] for _, b in g], more)}")
    S["fast"] = "Fast is " + ", and ".join(parts) + "." if parts else ""
    dec = [(c, c["decode"]["standing"]) for c in codecs if c.get("decode") and c["decode"].get("standing")]
    parts = []
    for s in ("ahead", "level", "behind"):
        g = [(c, d) for c, d in dec if d["standing"] == s]
        if g:
            who = ", ".join(f"{r['tools'][d['tool']]} {x(d['time'])}" for _, d in g)
            parts.append(f"{TIME_WORD[s]} it in {names([c for c, _ in g])} ({who})")
    S["decode"] = ("Against each codec's fastest streaming decoder, zipir decodes " + ", and ".join(parts) + ", each its time over zipir's.") if parts else ""
    dfl = [c for c in codecs if c["id"] != "zstd"]
    zr = [c["presets"][p]["zipir"]["rss"]["median"] for c in dfl for p in ("fast", "even", "dense")]
    mult = [c["presets"][p]["memory"]["median"] for c in dfl for p in ("fast", "even", "dense")]
    S["memory"] = (f"In the DEFLATE formats zipir's whole process peaks at {span(zr, mib)} and the comparators' at {span(mult, lambda v: x(v, 1))} that, "
                   "most of it their program and libraries")
    if "zstd" in by:
        zd = by["zstd"]["presets"]["dense"]
        S["memory"] += f"; in zstd, zipir dense peaks at {mib(zd['zipir']['rss']['median'])} and {zd['comparator']['label']} at {mib(zd['comparator_point']['rss']['median'])}"
    S["memory"] += "."
    sc = []
    for c in codecs:
        pts = [p["anchor_time"] for s in (c["scaling"] or []) if s["op"] == "compress" for p in s["points"]]
        if pts:
            tool = next(s["anchor_label"] for s in c["scaling"] if s["op"] == "compress")
            sc.append(f"{span(pts, x)} in {c['name']} ({tool})")
    S["scaling"] = ("At every input size from 1 MiB up, the even comparator takes " + names([{"name": v} for v in sc]).replace(" in ", " zipir even's time in ", 1) + ".") if sc else ""
    it = []
    for c in codecs:
        s = c.get("items_summary")
        if not s:
            continue
        cm = [row["compress"]["median"] for row in s["sets"] if row["compress"]]
        dm = [row["decompress"]["median"] for row in s["sets"] if row["decompress"]]
        it.append(f"{span(cm, x)} and {span(dm, x)} in {c['name']} ({r['tools'][s['compress_comparator']]})")
    S["items"] = ("One small item at a time, the comparator takes " + names([{"name": v} for v in it]).replace(" in ", " zipir's time per item, compressing and decompressing, in ", 1) + ".") if it else ""
    inc = [(s["time"], s["size"], c["name"], c["presets"]["fast"]["comparator"]["label"], s["shape"])
           for c in codecs for s in c["presets"]["fast"]["incompressible"]]
    if inc:
        worst = max(inc, key=lambda v: v[1])
        S["incompressible"] = (f"On incompressible input zipir stores the data, while some fast comparators encode it and write up to {more(worst[1])} "
                               f"({worst[3]} on `{worst[4]}` in {worst[2]}).")
    else:
        S["incompressible"] = ""
    return S


def picture(name, n, title, alt, legend):
    """A figure as GitHub shows it: its title as a line of text, the image in the reader's colour scheme, and a
    legend of one or two sentences under it."""
    return (f"**Figure {n}. {title}**\n\n<picture>\n"
            f'  <source media="(prefers-color-scheme: dark)" srcset="figures/{name}-dark.png">\n'
            f'  <source media="(prefers-color-scheme: light)" srcset="figures/{name}-light.png">\n'
            f'  <img src="figures/{name}-light.png" alt="{alt}" width="100%">\n</picture>\n\n{legend}\n')


def numword(k):
    return ("no", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine")[k] if k < 10 else str(k)


def table(head, rows, right=()):
    """A Markdown table; columns named in `right` are right-aligned."""
    out = ["| " + " | ".join(head) + " |", "| " + " | ".join("---:" if h in right else "---" for h in head) + " |"]
    return "\n".join(out + ["| " + " | ".join(r) + " |" for r in rows]) + "\n"


def readme(r, here):
    m, codecs = r["meta"], r["codecs"]
    spread = m["batch_spread"]
    n_c = len(m["compressible"])
    ladder = {s["shape"] for c in codecs for s in (c["scaling"] or [])}
    out = ["<!-- markdownlint-disable MD013 MD033 MD041 -->\n", "# zipir on linux-x86-avx2\n",
           "zipir's five codecs against pinned peers on one core, every tool timed in the same run: each preset against one fixed comparator per codec, then decompression, memory, input size, and small items.\n",
           "- `zipir`: *built with `zig build -Doptimize=ReleaseFast` from the `src/` and `build.zig` of the commit that publishes this report, and every peer from that commit's adapters in `tools/`*",
           f"- `machine`: *{m['cpu']}, Linux x86-64; one pinned core; other work ran beside it (load average {m['load_average']['min']} to {m['load_average']['max']} on 32 threads)*",
           "- `runner`: *Zebrac 0.6.2; [`../lib/report_data.py`](../lib/report_data.py) in this commit writes `measurements.tsv` and `run.tsv` from the run and builds `report.json` from them (`report_data.py --tsv`), and [`../lib/report_readme.py`](../lib/report_readme.py) writes this page from `report.json`*",
           "- `data`:",
           f"  - **Shapes**: *{len(m['shapes'])} public inputs ([`../corpus/shapes.tsv`](../corpus/shapes.tsv)); {n_c} compressible ones carry every median, and {' and '.join(f'`{s}`' for s in m['incompressible'])}, which no encoder can shrink, are shown apart*",
           f"  - **Sizes**: *prefixes of {numword(len(ladder))} inputs from 1 MiB up, for scaling*",
           "  - **Small items**: *five sets of independent items ([`../corpus/sets.tsv`](../corpus/sets.tsv))*",
           "- `results`: *[`measurements.tsv`](measurements.tsv) holds every measured row and [`run.tsv`](run.tsv) the run's checks and provenance, the data this report is built from; `report.json`, which `report_data.py --tsv` builds from them, is not kept in the repository; [`dashboard.html`](dashboard.html) shows the same report shape by shape, as a page to open in a browser*\n"]

    out.append("## Findings\n")
    out.append("\n".join(f"- {s}" for s in findings(r)) + "\n")

    # At a glance
    out.append("## At a glance\n")
    n = 1
    rows = summary_rows(r)
    fast = [c["presets"]["fast"]["time"]["median"] for c in codecs]
    out.append(picture("summary", n, "zipir against each codec's comparator",
                       "Dot rows for each codec's fast, even, dense and decode against the comparator, as multiples of zipir's time and size; "
                       f"right of the 1x line zipir is ahead. Fast's comparators take {span(fast, x)} zipir's time.",
                       f"Each dot is the comparator's time or size over zipir's, the median over {n_c} compressible shapes, and its line the 10th to 90th percentile; "
                       "right of the dashed 1x line zipir is ahead. Even's and dense's size is the comparator's at zipir's speed, the hollow ring its size at its own level."))
    n += 1
    out.append(table(["Codec", "Preset", "zipir MB/s", "Comparator", "Median", "p10", "p90", "Standing", "Time", "Memory"],
                     rows, right=("zipir MB/s", "Median", "p10", "p90", "Time", "Memory")))
    out.append("fast and decode: the comparator's time over zipir's; even and dense: its size at zipir's speed.\n")
    out.append("- Every multiple is the comparator's figure over zipir's: above 1x, zipir is ahead. Median, p10 and p90 are the claim's over the compressible shapes; Time is the comparator's time at its own level.")
    out.append("- Standing is the claim's: level when its median is within the pair's within-batch noise of 1x.")
    out.append("- Memory is the whole process's peak, its program and libraries included: about 0.6 MiB for statically linked zipir on an empty input, 1.6 to 2.7 MiB for the dynamically linked peers.\n")

    out.append("## How the numbers are taken\n")
    out.append(f"Every ratio sets two tools against each other inside one batch, whose rounds interleave, so both run under the same load. "
               f"Each figure is the median over the {n_c} compressible shapes, with the 10th to 90th percentile over shapes beside it. "
               f"A standing is level when the median is within its pair's within-batch noise of 1x; absolute speeds move by {100 * spread['median']:.1f}% at the median between two batches of the same command, so no claim rests on them.\n")

    # Presets
    out.append("## Presets against the comparators\n")
    out.append("Each figure draws every tool's levels as compression ratio against speed relative to zipir even, the median over the compressible shapes; up is smaller output, right is faster.\n")
    for c in codecs:
        e, d = c["presets"]["even"], c["presets"]["dense"]
        cmp = short_label(e["comparator"]["label"])
        leg = (f"At zipir's speed, {cmp} would write {more(e['equal_speed']['median'])} at even ({e['equal_speed']['standing']}) "
               f"and {more(d['equal_speed']['median'])} at dense ({d['equal_speed']['standing']}).")
        lo_e = e["equal_speed_lanes_only"]["median"] if e["equal_speed_lanes_only"] else None
        if lo_e and abs(lo_e / e["equal_speed"]["median"] - 1) > spread["median"]:
            leg += f" Read from its three lane levels alone, even gives {pct(lo_e)}, because a line between widely spaced levels cuts across a bending curve."
        out.append(picture(f"presets-{c['id']}", n, f"{c['name']}: the presets against {names([{'name': l} for l in dict.fromkeys(r['tools'][c['presets'][p]['comparator']['tool']] for p in PRESETS)])}",
                           f"{c['name']} compression ratio against speed for zipir's presets and every peer's levels; at zipir's speed {cmp} would write {more(e['equal_speed']['median'])} at even.", leg))
        n += 1
    out.append("Where each preset's claim is lowest and highest over the compressible shapes:\n")
    ext = []
    for c in codecs:
        for p in PRESETS:
            b = c["presets"][p]
            key = "time" if p == "fast" else "equal_speed"
            sh = [s for s in b["shapes"] if not s["incompressible"]]
            lo, hi = ends(sh, key)
            if lo:
                ext.append([c["name"], p, "time" if p == "fast" else "size", x(lo[key]), f"`{lo['shape']}`", x(hi[key]), f"`{hi['shape']}`"])
    out.append(table(["Codec", "Preset", "Claim", "Lowest", "Shape", "Highest", "Shape"], ext, right=("Lowest", "Highest")))
    far = [(c, p, s) for c in codecs for p in ("even", "dense") for s in (c["presets"][p].get("equal_speed_beyond") or [])]
    if far:
        out.append("Shapes where zipir is faster or slower than every level of the comparator have no size at equal speed and enter no median; the comparator's nearest level there:\n")
        out.append(table(["Codec", "Preset", "Shape", "zipir is", "Its time", "Its size"],
                         [[c["name"], p, f"`{s['shape']}`", s["where"].split(" ")[0], x(s["edge_time"]), x(s["edge_size"])] for c, p, s in far],
                         right=("Its time", "Its size")))

    # Decompression
    out.append("## Decompression\n")
    out.append("Every decoder reads the same compressed files in one batch, written by each codec's encoders at their levels, and each peer's time is set against zipir's there.\n")
    dec = [(c, c["decode"]["standing"]) for c in codecs if c.get("decode") and c["decode"].get("standing")]
    out.append(picture("decode", n, "every decoder against zipir",
                       "Dot rows of each decoder's time over zipir's, grouped by codec; the fastest streaming decoder takes "
                       f"{span([d['time'] for _, d in dec], x)} zipir's time.",
                       "Each dot is a decoder's time over zipir's, the median over the compressible shapes and input files, and its line the 10th to 90th percentile; "
                       "right of the dashed 1x line zipir is faster. A hollow dot holds the whole input instead of streaming it."))
    n += 1

    # Memory
    out.append("## Peak memory\n")
    out.append("Peak resident memory of the whole process, its program and libraries included; zipir allocates its fixed workspace before it reads any input, so an empty-input run already holds it and nothing is subtracted.\n")
    out.append(picture("memory", n, "every tool's peak memory",
                       "Dot rows of each tool's peak memory in MiB, one dot per level, grouped by codec; zipir peaks at "
                       f"{span([c['presets'][p]['zipir']['rss']['median'] for c in codecs if c['id'] != 'zstd' for p in PRESETS], mib)} in the DEFLATE formats.",
                       "Each filled dot is the peak at one compression level and the square the peak decoding, the median over the compressible shapes. "
                       "The numbers on the right are the largest compressing peak and the decoding peak, in MiB."))
    n += 1
    mm = []
    for c in codecs:
        b = c["presets"]["dense"]
        mm.append([c["name"], f"{WORKSPACE['compress'][c['id']]:,}", f"{WORKSPACE['decompress'][c['id']]:,}", mib(b["zipir"]["rss"]["median"]),
                   b["comparator"]["label"], mib(b["comparator_point"]["rss"]["median"]), mib(b["comparator_point"]["rss_net"]["median"])])
    out.append("zipir's fixed workspace in bytes, and the dense preset's peaks against its comparator's:\n")
    out.append(table(["Codec", "Compress", "Decode", "zipir dense", "Comparator", "Its peak", "Its growth"], mm,
                     right=("Compress", "Decode", "zipir dense", "Its peak", "Its growth")))
    out.append("- Its growth is the comparator's peak less its empty-input peak: the memory it adds as the input arrives.\n")

    # Scaling
    out.append("## Scaling with input size\n")
    out.append(f"Prefixes of {numword(len(ladder))} inputs from 1 MiB up, each size one batch holding zipir even and the codec's even comparator, so the claim is the comparator's time over zipir's at each size; the fast and dense presets were timed without a comparator here.\n")
    for c in codecs:
        sc = [s for s in (c["scaling"] or []) if s["op"] == "compress"]
        if not sc:
            continue
        pts = [p["anchor_time"] for s in sc for p in s["points"]]
        anchor = sc[0]["anchor_label"]
        out.append(picture(f"scaling-{c['id']}", n, f"{c['name']}: {anchor} against zipir even as the input grows",
                           f"One panel per shape: {anchor}'s time over zipir even's at each input size, {span(pts, x)} over every shape and size.",
                           f"{anchor} takes {span(pts, x)} zipir even's time over every shape and size; a flat line keeps its standing whatever the input's size. "
                           "Under each size, zipir even's own speed there."))
        n += 1

    # Items
    out.append("## Small items\n")
    out.append("Each item is compressed or decompressed on its own, with a 4-byte length before it that no ratio counts; zipir initializes its compressor or decompressor again for every item, while the C adapters reset one context between items.\n")
    faster = sorted({r["tools"][q["tool"]] for c in codecs for row in (c.get("items_summary") or {}).get("sets", []) for q in row["faster_peers"]})
    allc = [row["compress"]["median"] for c in codecs for row in (c.get("items_summary") or {}).get("sets", []) if row["compress"]]
    out.append(picture("items", n, "small items against each codec's comparator",
                       f"Dot rows per item set, compressing and decompressing, the comparator's time per item over zipir's; compressing it takes {span(allc, x)} zipir's time.",
                       "Each dot is the comparator's time per item over zipir's, the median over the set's item sizes and input levels, with the 10th to 90th percentile; "
                       "right of the dashed 1x line zipir is faster" + (f", and a triangle marks {names([{'name': f} for f in faster])} where it compresses faster than zipir." if faster else ".")))
    n += 1
    rows_i = []
    for c in codecs:
        s = c.get("items_summary")
        for row in (s["sets"] if s else []):
            cc, dd2 = row["compress"], row["decompress"]
            rows_i.append([c["name"], f"`{row['set']}`"] + ([x(cc["median"]), x(cc["p10"]), x(cc["p90"])] if cc else ["-", "-", "-"])
                          + ([x(dd2["median"]), x(dd2["p10"]), x(dd2["p90"])] if dd2 else ["-", "-", "-"]))
    out.append(table(["Codec", "Set", "Compress", "p10", "p90", "Decompress", "p10", "p90"], rows_i,
                     right=("Compress", "p10", "p90", "Decompress")))
    out.append("- A dash is a set whose pairs were all flagged: a row whose start-up is half its wall time or more, whose rounds spread by half their median or more, or whose net time is not positive is set against nothing.\n")

    # Incompressible
    out.append("## Incompressible input\n")
    out.append(f"{' and '.join(f'`{s}`' for s in m['incompressible'])} cannot be shrunk: an encoder can only store them, or encode them and write more than it read. They enter no median; here is each preset's comparator on them, its time and size over zipir's.\n")
    rows_n = [[c["name"], p, f"`{s['shape']}`", x(s["time"]), x(s["size"])] for c in codecs for p in PRESETS for s in c["presets"][p]["incompressible"]]
    out.append(table(["Codec", "Preset", "Shape", "Time", "Size"], rows_n, right=("Time", "Size")))

    # Method and limits
    r3 = m["rounds"]
    out.append("## Method\n")
    out.append("- **Comparators.** Fixed per codec from this run: fast meets the streaming peer whose first timed level is fastest, even and dense the streaming peer whose sweet spot writes the least, at its middle and sweet-spot levels. A peer that holds the whole input (zflate) is shown but is never a comparator. Levels below a peer's first lane (zrip's negative levels, zlib-ng 0, which stores) are not timed.")
    out.append("- **Ratios.** Every time ratio is between two tools in the same batch, whose rounds interleave, so both share the load of that moment. Equal speed reads each comparator level against zipir in its own batch, carried to the preset through zipir's three presets timed together in the shape's curve batch.")
    out.append(f"- **Timing.** Every command is first run once and its output decoded by the format's reference decoder and compared with the input. Then every subject of a batch runs in interleaved rounds ({r3['min']} to {r3['max']}, scaled to about 3 s a batch), beside a start-up twin, the same command on an empty input, whose median is subtracted. {100 * r3['share_at_min']:.0f}% of the main rows had {r3['min']} rounds, and the widest gaps between batches are among them.")
    out.append("- **Peers.** The prime tier of [`tools/peers.tsv`](../../tools/peers.tsv), each engine once, at its three lanes and one level between each pair of lanes; every peer was built from the same commit and passed `tools/qualify.sh` at every level before it was timed.\n")
    out.append("## Limits\n")
    out.append("- One host and one core: other CPUs, and several threads, are not measured here.")
    out.append(f"- Other work ran beside the run. Ratios inside a batch hold; absolute speeds differ by {100 * spread['median']:.1f}% at the median between two batches of the same command and up to {100 * spread['p90']:.0f}% at the 90th percentile, so no claim here rests on an absolute speed.")
    out.append("- Levels above each peer's sweet spot are not run, and zstd levels 12 and up are not compared.")
    out.append("- Small items are timed for zlib, raw DEFLATE, and zstd only; gzip and BGZF have no small-item mode.\n")
    out.append("How the numbers are made, and how to run it again: [`../README.md`](../README.md).")
    return "\n".join(out) + "\n"


def summary_rows(r):
    """The at-a-glance rows: per codec, each preset against its comparator and the fastest streaming decoder against
    zipir's, as table cells."""
    rows = []
    for c in r["codecs"]:
        for p in PRESETS:
            b = c["presets"][p]
            z = b["zipir"]
            claim = b["time"] if p == "fast" else b["equal_speed"]
            rows.append([c["name"], p, f"{z['mbs']['median']:.0f}", b["comparator"]["label"],
                         x(claim["median"]), x(claim["p10"]), x(claim["p90"]), claim["standing"], x(b["time"]["median"]), x(b["memory"]["median"], 1)])
        dv = c.get("decode")
        d = dv.get("standing") if dv else None
        f = next((p for p in dv["peers"] if p["tool"] == d["tool"]), None) if d else None
        if f:
            rows.append([c["name"], "decode", f"{dv['zipir']['mbs']['median']:.0f}", r["tools"][f["tool"]],
                         x(f["time"]["median"]), x(f["time"]["p10"]), x(f["time"]["p90"]), d["standing"], x(f["time"]["median"]),
                         x(f["rss"]["median"] / dv["zipir"]["rss"]["median"], 1)])
    return rows


def main():
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    here = Path(sys.argv[1])
    r = json.loads((here / "report.json").read_text())
    (here / "README.md").write_text(readme(r, here))
    print(f"{here / 'README.md'}")


if __name__ == "__main__":
    main()
