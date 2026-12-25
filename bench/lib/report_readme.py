#!/usr/bin/env python3
"""Write a report directory's README.md from its report.json, so every number in the text, tables and captions is
the number the figures draw. Nothing is measured or derived here beyond choosing which figures to quote.

    python3 -I bench/lib/report_readme.py REPORT_DIR

The statistic everywhere is the median over the compressible shapes, with the 10th to 90th percentile beside it; the
incompressible shapes are given apart. A position is level when its median is within its median within-batch pair
noise of 1 (report.json, standing).
"""

import json
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import aggregate as ag  # noqa: E402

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


def workspaces():
    """zipir's fixed workspaces in bytes, {(format, "Compressor" or "Decompressor"): bytes}, from the API reference's table
    (wiki/API.md, Workspaces), whose rows read "`gzip.Decompressor`" or "`gzip` and `zlib` `Compressor`"."""
    out = {}
    for line in (Path(__file__).resolve().parents[2] / "wiki/API.md").read_text().splitlines():
        row = re.fullmatch(r"\| (.*`(?:\w+\.)?(Compressor|Decompressor)`) *\| *([\d,]+) \|", line)
        if row:
            for fmt in re.findall(r"`([a-z0-9]+)[.`]", row[1]):
                out[fmt, row[2]] = int(row[3].replace(",", ""))
    return out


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


def listed(words):
    """A list in words with a comma before its last "and" where it has three or more."""
    return words[0] if len(words) == 1 else " and ".join(words) if len(words) == 2 else ", ".join(words[:-1]) + ", and " + words[-1]


def met(group):
    """The comparators of (codec, preset) pairs and the codecs they stand in: "zlib-ng 1 in zlib and raw DEFLATE". One
    comparator for all, or one for each, are two lists in the same order; any other share-out names each with its own."""
    by = {}
    for c, b in group:
        by.setdefault(b["comparator"]["label"], []).append(c)
    if len(by) in (1, len(group)):
        return f"{names([{'name': l} for l in by])} in {names([c for c, _ in group])}"
    return names([{"name": f"{l} in {names(cs)}"} for l, cs in by.items()])


def short_label(label):
    return label.rsplit(" ", 1)[0] if label[-1].isdigit() and "(" not in label else label


def findings(r):
    """The report's findings in reading order, the sentences this README lists and report.json stores."""
    S = sentences(r)
    return [s for s in (*S["presets"], S["fast"], S["decode"], S["memory"], S["scaling_fast"], S["scaling_even"],
                        S["scaling_dense"], S["items"], S["incompressible"]) if s]


def preset_groups(codecs):
    """The codecs in report order, neighbours together where even and dense meet the same comparator levels: one
    sentence each."""
    groups = []
    for c in codecs:
        against = [c["presets"][p]["comparator"]["label"] for p in ("even", "dense")]
        if groups and groups[-1][0] == against:
            groups[-1][1].append(c)
        else:
            groups.append((against, [c]))
    return [cs for _, cs in groups]


def budgeted(codecs):
    """The codecs held to the memory budget, and the others."""
    return [c for c in codecs if c["memory"]["budget"]], [c for c in codecs if not c["memory"]["budget"]]


def budget_words(codecs):
    """The codecs held to the memory budget, in words: "every format but zstd"."""
    others = [c["name"] for c in budgeted(codecs)[1]]
    return "every format" + (f" but {listed(others)}" if others else "")


def eq_words(pairs):
    """Even's or dense's size at zipir's speed over one or more (codec, preset) pairs: "8.6% to 11.1% more (ahead)", or
    where the codecs' standings differ, each standing with its codecs: "(ahead in zlib, level in gzip and raw DEFLATE)"."""
    by = {}
    for c, b in pairs:
        by.setdefault(b["equal_speed"]["standing"], []).append(c)
    words = next(iter(by)) if len(by) == 1 else ", ".join(f"{st} in {names(cs)}" for st, cs in by.items())
    return f"{span([b['equal_speed']['median'] for _, b in pairs], more)} ({words})"


def own_words(b, p):
    """A preset most of whose shapes have no size at equal speed, as a clause: why, and what the comparator writes at its
    own level."""
    own, label = b["own_level"], b["comparator"]["label"]
    return (f"at {p} no level of {short_label(label)} is as {'slow' if own['zipir_is'] == 'slower' else 'fast'} as zipir on most shapes, "
            f"and {label} itself writes {more(own['median'])} ({own['standing']})")


def preset_sentence(cs, lead):
    """Even and dense of a group of codecs that share a comparator, in one sentence: the comparator's time at its own
    levels, then the size it would write at zipir's speed, with its standing."""
    by = {p: [(c, c["presets"][p]) for c in cs] for p in ("even", "dense")}
    label = {p: g[0][1]["comparator"]["label"] for p, g in by.items()}
    times = span([b["time"]["median"] for g in by.values() for _, b in g], x)
    equal = {p: [(c, b) for c, b in g if b["equal_speed"]] for p, g in by.items()}
    said = [f"{eq_words(g)} at {p}" for p, g in equal.items() if g]
    said = [f"at zipir's speed {short_label(label['even'])} would write {' and '.join(said)}"] if said else []
    said += [own_words(b, p) for p, g in by.items() for _, b in g[:1] if not equal[p]]
    return f"{lead}{label['even']} and {label['dense']} take {times} zipir's time against even and dense; " + "; ".join(said) + "."


def compilers(run_text, label):
    """The sentence on what built the C and C++ peers, from the run's `compiler` lines, or nothing where it has none."""
    by = {}
    for tool, compiler in re.findall(r"compiler (\S+): ((?:gcc|clang) [\d.]+)", run_text):
        by.setdefault(compiler, []).append(label.get(tool, tool))
    if not by:
        return ""
    return " Each C and C++ peer was built with the compiler that makes it faster: " + "; ".join(
        f"{c} for {listed(sorted(dict.fromkeys(t)))}" for c, t in sorted(by.items())) + "."


def decode_memory(c):
    """The fastest streaming decoder of a codec and its peak memory over zipir's, or None where none was timed."""
    d = c.get("decode")
    f = next((q for q in d["peers"] if q["tool"] == d["standing"]["tool"]), None) if d and d["standing"] else None
    return (f, f["rss"]["median"] / d["zipir"]["rss"]["median"]) if f else None


def sentences(r):
    """The report's findings, one sentence per subject, every number and standing from report.json."""
    codecs = r["codecs"]
    S = {"presets": [preset_sentence(cs, f"In {names(cs)}, ") for cs in preset_groups(codecs)]}
    fa = [(c, c["presets"]["fast"]) for c in codecs]
    groups = {s: [(c, b) for c, b in fa if b["time"]["standing"] == s] for s in ("ahead", "level", "behind")}
    parts = []
    for s, g in groups.items():
        if g:
            verb = ("takes", "writes") if len(g) == 1 else ("take", "write")
            parts.append(f"{TIME_WORD[s]} {met(g)}, which {verb[0]} {span([b['time']['median'] for _, b in g], x)} its time "
                         f"and {verb[1]} {span([b['size']['median'] for _, b in g], more)}")
    S["fast"] = "Fast is " + ", and ".join(parts) + "." if parts else ""
    dec = [(c, c["decode"]["standing"]) for c in codecs if c.get("decode") and c["decode"].get("standing")]
    parts = []
    for s in ("ahead", "level", "behind"):
        g = [(c, d) for c, d in dec if d["standing"] == s]
        if g:
            who = ", ".join(f"{r['tools'][d['tool']]} {x(d['time'])}" for _, d in g)
            parts.append(f"{TIME_WORD[s]} it in {names([c for c, _ in g])} ({who})")
    S["decode"] = ("Against each codec's fastest streaming decoder, zipir decodes " + ", and ".join(parts) + ", each its time over zipir's.") if parts else ""
    held, others = budgeted(codecs)
    parts = []
    if held:
        zr = [c["presets"][p]["zipir"]["rss"]["median"] for c in held for p in PRESETS]
        mult = [c["presets"][p]["memory"]["median"] for c in held for p in PRESETS] + [decode_memory(c)[1] for c in held if decode_memory(c)]
        parts.append(f"in {budget_words(codecs)} zipir's whole process peaks at {span(zr, mib)} and the comparators' at {span(mult, lambda v: x(v, 1))} that, "
                     "much of it their program and libraries")
    for c in others:
        zd = c["presets"]["dense"]
        parts.append(f"in {c['name']}, zipir dense peaks at {mib(zd['zipir']['rss']['median'])} and {zd['comparator']['label']} at {mib(zd['comparator_point']['rss']['median'])}")
    S["memory"] = "; ".join(parts)[:1].upper() + "; ".join(parts)[1:] + "." if parts else ""
    top = max((q["bytes"] for c in codecs for s in c["scaling"] or [] for q in s["points"]), default=0)
    for p in PRESETS:  # one sentence per preset, each codec's ladder against that preset's own comparator
        sc = []
        for c in codecs:
            lane = scaling_lanes(c).get(p)
            if lane:
                sc.append(f"{lane[0]['anchor_label']} {span([q['anchor_time'] for s in lane for q in s['points']], x)} in {c['name']}")
        S[f"scaling_{p}"] = (f"At the input sizes timed, 1 to {top // MIB} MiB, against {p}: " + names([{"name": v} for v in sc]).replace(" in ", f" zipir {p}'s time in ", 1) + ".") if sc else ""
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


def scaling_lanes(c):
    """The codec's compress ladders by preset: {preset: [series]}, presets in order. A series without a lane is even's,
    the one lane a ladder had when only zipir even was timed beside a comparator."""
    lanes = {}
    for s in c.get("scaling") or []:
        if s["op"] == "compress" and len(s["points"]) > 1:
            lanes.setdefault(s.get("lane") or "even", []).append(s)
    return {p: lanes[p] for p in PRESETS if p in lanes}


def near_pair(codecs):
    """An example from this run of two positions whose claims are within 0.2% of each other but read differently, as a
    clause, or "" where there is none."""
    pos = [(c["name"], p, b["equal_speed"] if p != "fast" else b["time"], b.get("noise") or {}) for c in codecs for p, b in c["presets"].items()
           if (b.get("equal_speed") if p != "fast" else b.get("time"))]
    best = None
    for i, a in enumerate(pos):
        for b in pos[i + 1:]:
            d = abs(a[2]["median"] - b[2]["median"])
            if a[2]["standing"] != b[2]["standing"] and d < 0.002 and (best is None or d < best[0]):
                best = (d, a, b)
    if not best:
        return ""
    _, a, b = best
    one = lambda v: f"{v[0]} {v[1]} at {x(v[2]['median'], 3)} reads {v[2]['standing']} (noise ±{100 * v[3].get('median', 0):.1f}%)"
    return f": here {one(a)} and {one(b)}"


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
    run_text = (here / "run.tsv").read_text()
    zebrac = re.search(r"zebrac: zebrac ([\d.]+)", run_text)[1]
    ladder = {s["shape"] for c in codecs for s in (c["scaling"] or [])}
    small = [c for c in codecs if c.get("items_summary")]
    sets = {row["set"] for c in small for row in c["items_summary"]["sets"]}
    out = ["<!-- markdownlint-disable MD013 MD033 MD041 -->\n", "# zipir on linux-x86-avx2\n",
           f"zipir's {numword(len(codecs))} codecs against pinned peers on one core, every tool timed in the same run: each preset against one fixed comparator per codec, then decompression, memory, input size, and small items.\n",
           "- `zipir`: *built with `zig build -Doptimize=ReleaseFast` from the `src/` and `build.zig` of the commit that publishes this report, and every peer from that commit's adapters in `tools/`*",
           f"- `machine`: *{m['cpu']}, Linux x86-64; one pinned core; other work ran beside it (load average {m['load_average']['min']} to {m['load_average']['max']} on 32 threads)*",
           f"- `runner`: *Zebrac {zebrac}; [`../lib/report_data.py`](../lib/report_data.py) in this commit writes `measurements.tsv` and `run.tsv` from the run and builds `report.json` from them (`report_data.py --tsv`), and [`../lib/report_readme.py`](../lib/report_readme.py) writes this page from `report.json`*",
           "- `data`:",
           f"  - **Shapes**: *{len(m['shapes'])} public inputs ([`../corpus/shapes.tsv`](../corpus/shapes.tsv)); {n_c} compressible ones carry every median, and {' and '.join(f'`{s}`' for s in m['incompressible'])}, which no encoder can shrink, {'are' if len(m['incompressible']) > 1 else 'is'} shown apart*",
           f"  - **Sizes**: *prefixes of {numword(len(ladder))} inputs from 1 MiB up, for scaling*",
           f"  - **Small items**: *{numword(len(sets))} sets of independent items ([`../corpus/sets.tsv`](../corpus/sets.tsv))*",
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
    own = [(c, p) for c in codecs for p in ("even", "dense") if not c["presets"][p]["equal_speed"]]
    out.append("fast and decode: the comparator's time over zipir's; even and dense: its size at zipir's speed"
               + (f", but its size at its own level for {names([{'name': c['name'] + ' ' + p} for c, p in own])}, where most shapes have no level at zipir's speed" if own else "") + ".\n")
    out.append("- Every multiple is the comparator's figure over zipir's: above 1x, zipir is ahead. Median, p10 and p90 are the claim's over the compressible shapes; Time is the comparator's time at its own level.")
    out.append("- Standing is the claim's: level when its median lies within that pair's own measured noise (the median spread of the two tools' rounds inside one batch), so two near-equal figures can read differently when their pairs' noise differs" + near_pair(codecs) + ". The dashboard and `report.json` give the noise for every position."
               + (" Apart is a comparator that is faster and writes more, or slower and writes less, with no level at zipir's speed to decide by." if any(c["presets"][p]["own_level"]["standing"] == "apart" for c, p in own) else ""))
    empty, ours = {}, []  # what each comparator's process, and zipir's, holds before any input
    for b in (c["presets"][p] for c in codecs for p in PRESETS):
        v = b["comparator_point"]
        if v["rss"] and v["rss_net"]:
            empty[r["tools"][b["comparator"]["tool"]]] = v["rss"]["median"] - v["rss_net"]["median"]
            ours.append(b["zipir"]["rss"]["median"] - b["zipir"]["rss_net"]["median"])
    more_than_most = {t: v for t, v in empty.items() if v > 3 * MIB}
    out.append(f"- Memory is the whole process's peak, its program and libraries included: {span(ours, mib)} for statically linked zipir on an empty input, "
               + names([{"name": v} for v in (f"{span([v for t, v in empty.items() if t not in more_than_most], mib)} for the comparators", *(f"{mib(v)} for {t}" for t, v in more_than_most.items()))]) + ".\n")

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
        said = [f"{more(b['equal_speed']['median'])} at {p} ({b['equal_speed']['standing']})" for p, b in (("even", e), ("dense", d)) if b["equal_speed"]]
        leg = f"At zipir's speed, {cmp} would write {' and '.join(said)}." if said else ""
        for p, b in (("even", e), ("dense", d)):
            if not b["equal_speed"]:
                own = own_words(b, p)
                leg += f" {own[0].upper()}{own[1:]}."
        lo_e = e["equal_speed_lanes_only"]["median"] if e["equal_speed_lanes_only"] else None
        if e["equal_speed"] and lo_e and abs(lo_e / e["equal_speed"]["median"] - 1) > spread["median"]:
            leg += f" Read from its three lane levels alone, even gives {pct(lo_e)}, because a line between widely spaced levels cuts across a bending curve."
        if c.get("note"):
            leg += f" {c['note']}"
        leg = leg.strip()
        out.append(picture(f"presets-{c['id']}", n, f"{c['name']}: the presets against {names([{'name': l} for l in dict.fromkeys(r['tools'][c['presets'][p]['comparator']['tool']] for p in PRESETS)])}",
                           f"{c['name']} compression ratio against speed for zipir's presets and every peer's levels"
                           + (f"; at zipir's speed {cmp} would write {more(e['equal_speed']['median'])} at even" if e["equal_speed"] else "") + ".", leg))
        n += 1
    out.append("Where each preset's claim is lowest and highest over the compressible shapes:\n")
    ext = []
    for c in codecs:
        for p in PRESETS:
            b = c["presets"][p]
            key = "time" if p == "fast" else "equal_speed" if b["equal_speed"] else "size"
            sh = [s for s in b["shapes"] if not s["incompressible"]]
            lo, hi = ends(sh, key)
            if lo:
                ext.append([c["name"], p, {"time": "time", "equal_speed": "size", "size": "size at its level"}[key], x(lo[key]), f"`{lo['shape']}`", x(hi[key]), f"`{hi['shape']}`"])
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
    out += [f"{c['decode_note']}\n" for c in codecs if c.get("decode_note")]

    # Memory
    out.append("## Peak memory\n")
    out.append("Peak resident memory of the whole process, its program and libraries included; nothing is subtracted. It is counted page by page in runs of their own ([`../lib/peaks.py`](../lib/peaks.py)), since the peak that Linux keeps for a process is rounded and can be several hundred KB too low. zipir allocates its fixed workspace before it reads any input and nothing after that; memory counts from the moment it is used, so a small input or a quick preset stays below the workspace's size.\n")
    out.append(picture("memory", n, "every tool's peak memory",
                       "Dot rows of each tool's peak memory in MiB, one dot per level, grouped by codec; zipir peaks at "
                       f"{span([c['presets'][p]['zipir']['rss']['median'] for c in budgeted(codecs)[0] for p in PRESETS], mib)} in {budget_words(codecs)}.",
                       "Each filled dot is the peak at one compression level and the square the peak decoding, the median over the compressible shapes. "
                       "The numbers on the right are the largest compressing peak and the decoding peak, in MiB."))
    n += 1
    mm, held = [], workspaces()
    for c in codecs:
        b = c["presets"]["dense"]
        mm.append([c["name"], f"{held[c['id'], 'Compressor']:,}", f"{held[c['id'], 'Decompressor']:,}", mib(b["zipir"]["rss"]["median"]),
                   b["comparator"]["label"], mib(b["comparator_point"]["rss"]["median"]), mib(b["comparator_point"]["rss_net"]["median"])])
    out.append("zipir's fixed workspace in bytes, and the dense preset's peaks against its comparator's:\n")
    out.append(table(["Codec", "Compress", "Decode", "zipir dense", "Comparator", "Its peak", "Its growth"], mm,
                     right=("Compress", "Decode", "zipir dense", "Its peak", "Its growth")))
    out.append("- Its growth is the comparator's peak less its empty-input peak: the memory it adds as the input arrives.\n")

    # Scaling
    out.append("## Scaling with input size\n")
    timed = [p for p in PRESETS if any(p in scaling_lanes(c) for c in codecs)]
    out.append(f"Prefixes of {numword(len(ladder))} inputs from 1 MiB up. At each size, each preset ({names([{'name': p} for p in timed])}) is timed in its own batch "
               "beside its comparator, so the claim is that comparator's time over zipir's at each size"
               + (f"; {names([{'name': p} for p in PRESETS if p not in timed])} {'was' if len(timed) == 2 else 'were'} timed without a comparator here" if len(timed) < 3 else "")
               + ". A size has no point where one of the two spent half its time or more starting up, or where the middle half of its rounds lie half the median apart.\n")
    for c in codecs:
        lanes = scaling_lanes(c)
        if not lanes:
            continue
        each = "; ".join(f"{p} against {v[0]['anchor_label']}, {span([q['anchor_time'] for s in v for q in s['points']], x)}" for p, v in lanes.items())
        out.append(picture(f"scaling-{c['id']}", n, f"{c['name']}: each preset against its comparator as the input grows",
                           f"A grid of a row per shape and a column per preset, each the comparator's time over zipir's at each input size: {each}.",
                           f"Each column is one preset against the comparator named over it, the comparator's time over zipir's at each size: {each}. "
                           "A flat line keeps its standing whatever the input's size; under each size, zipir's own MB/s in that preset."))
        n += 1

    # Items
    out.append("## Small items\n")
    whose = "C" if all(c["items_summary"]["compress_comparator"].startswith(("zlib-ng", "libzstd")) for c in small) else "peers'"
    out.append("Each item is compressed or decompressed on its own, with a 4-byte length before it that no ratio counts; zipir initializes its compressor or decompressor again for every item, "
               f"while the {whose} adapters reset one context between items.\n")
    faster = sorted({r["tools"][q["tool"]] for c in small for row in c["items_summary"]["sets"] for q in row["faster_peers"]
                     if q["tool"] != c["items_summary"]["compress_comparator"]})
    marks = (f", and a triangle marks {faster[0]} where it compresses faster than zipir." if len(faster) == 1 else
             f", and the grey shapes mark {names([{'name': f} for f in faster])} where they compress faster than zipir." if faster else ".")
    allc = [row["compress"]["median"] for c in codecs for row in (c.get("items_summary") or {}).get("sets", []) if row["compress"]]
    out.append(picture("items", n, "small items against each codec's comparator",
                       f"Dot rows per item set, compressing and decompressing, the comparator's time per item over zipir's; compressing it takes {span(allc, x)} zipir's time.",
                       "Each dot is the comparator's time per item over zipir's, the median over the set's item sizes and input levels, with the 10th to 90th percentile; "
                       "right of the dashed 1x line zipir is faster" + marks))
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
    them, they = ("it", "It enters") if len(m["incompressible"]) == 1 else ("them", "They enter")
    out.append(f"{' and '.join(f'`{s}`' for s in m['incompressible'])} cannot be shrunk: an encoder can only store {them}, or encode {them} and write more than it read. "
               f"{they} no median; here is each preset's comparator on {them}, its time and size over zipir's.\n")
    rows_n = [[c["name"], p, f"`{s['shape']}`", x(s["time"]), x(s["size"])] for c in codecs for p in PRESETS for s in c["presets"][p]["incompressible"]]
    out.append(table(["Codec", "Preset", "Shape", "Time", "Size"], rows_n, right=("Time", "Size")))

    # Method and limits
    r3 = m["rounds"]
    out.append("## Method\n")
    out.append("- **Comparators.** Fixed per codec from this run: fast meets the streaming peer whose first timed level is fastest, even and dense the streaming peer whose sweet spot writes the least, at its middle and sweet-spot levels. A peer that holds the whole input (zflate) is shown but is never a comparator. libdeflate, which does so too, is timed in BGZF alone, inside bgzip, where a block is a whole input. Levels below a peer's first lane (zrip's negative levels, zlib-ng 0, which stores) are not timed.")
    out.append("- **Ratios.** Every time ratio is between two tools in the same batch, whose rounds interleave, so both share the load of that moment. Equal speed reads the comparator's levels beside zipir's preset in one batch, the shape's curve batch.")
    out.append(f"- **Timing.** Every command is first run once and its output decoded by the format's reference decoder and compared with the input. Then every subject of a batch runs in interleaved rounds ({r3['min']} to {r3['max']}, scaled to about 3 s a batch), beside a start-up twin, the same command on an empty input, whose median is subtracted. {100 * r3['share_at_min']:.0f}% of the rows at each peer's three lanes had {r3['min']} rounds, and {100 * r3['curve_share_at_min']:.0f}% of those in the curve batches.")
    out.append("- **Peers.** The prime tier of [`tools/peers.tsv`](../../tools/peers.tsv), each engine once, at its three lanes and one level between each pair of lanes; every peer was built from the same commit and passed `tools/qualify.sh` at every level before it was timed." + compilers(run_text, r["tools"]) + "\n")
    out.append("## Limits\n")
    out.append("- One host and one core: other CPUs, and several threads, are not measured here.")
    out.append(f"- Other work ran beside the run. Ratios inside a batch hold; absolute speeds differ by {100 * spread['median']:.1f}% at the median between two batches of the same command and up to {100 * spread['p90']:.0f}% at the 90th percentile, so no claim here rests on an absolute speed.")
    out.append("- Levels above each peer's sweet spot are not run, and zstd levels 12 and up are not compared.")
    if {"gzip", "zlib", "deflate"} & {c["id"] for c in codecs}:
        out.append("- libdeflate's own gzip, zlib and raw DEFLATE are not run. Its highest levels write less than zipir's dense, in several times the time and with the whole input in memory.")
    missing = [v for k, v in ag.TITLE.items() if k not in {c["id"] for c in codecs}]
    if missing:
        out.append(f"- {listed(missing)} {'is' if len(missing) == 1 else 'are'} not measured here.")
    if small:
        without = [c for c in codecs if c not in small]
        out.append(f"- Small items are timed for {listed([c['name'] for c in small])} only"
                   + (f"; {names(without)} {'have' if len(without) > 1 else 'has'} no small-item mode" if without else "") + ".")
    out[-1] += "\n"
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
            claim = b["time"] if p == "fast" else b["equal_speed"] or b["own_level"]
            rows.append([c["name"], p, f"{z['mbs']['median']:.0f}", b["comparator"]["label"],
                         x(claim["median"]), x(claim["p10"]), x(claim["p90"]), claim["standing"], x(b["time"]["median"]), x(b["memory"]["median"], 1)])
        if decode_memory(c):
            dv, (f, memory) = c["decode"], decode_memory(c)
            rows.append([c["name"], "decode", f"{dv['zipir']['mbs']['median']:.0f}", r["tools"][f["tool"]],
                         x(f["time"]["median"]), x(f["time"]["p10"]), x(f["time"]["p90"]), dv["standing"]["standing"],
                         x(f["time"]["median"]), x(memory, 1)])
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
