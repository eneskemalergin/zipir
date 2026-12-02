#!/usr/bin/env python3
"""Write a report directory's README.md from its report.json, so every number in the text, tables and captions is
the number the figures draw. Nothing is measured or derived here beyond choosing which figures to quote.

    python3 -I bench/lib/report_readme.py REPORT_DIR

The statistic everywhere is the median over the compressible shapes, with the 10th to 90th percentile beside it; the
incompressible shapes are given apart. A position is level when its median is within its median within-batch pair
noise of 1 (report.json, standing).
"""

import json
from collections import defaultdict
import sys
from pathlib import Path

MIB = 1 << 20


def x(v, digits=2):
    return f"{v:.{digits}f}x"


def pct(ratio):
    """A size ratio as the percentage the other tool writes more (plus) or less (minus) than zipir."""
    return f"{100 * (ratio - 1):+.1f}%"


def more(ratio):
    """A size ratio in words: how much more or less the other tool writes than zipir."""
    return f"{abs(100 * (ratio - 1)):.1f}% {'more' if ratio >= 1 else 'less'}"


def rng(s, fmt=x):
    return f"{fmt(s['p10'])} to {fmt(s['p90'])}"


def mib(b):
    return f"{b / MIB:.2f} MiB"


def figure(name, n, alt, caption):
    return (f'<p align="center">\n  <picture>\n'
            f'    <source media="(prefers-color-scheme: dark)" srcset="figures/{name}-dark.png">\n'
            f'    <source media="(prefers-color-scheme: light)" srcset="figures/{name}-light.png">\n'
            f'    <img src="figures/{name}-light.png" alt="{alt}" width="100%">\n  </picture>\n</p>\n'
            f'<p align="center"><sub><b>Figure {n}.</b> {caption}</sub></p>\n')


def word(standing, kind):
    if standing == "level":
        return "level with"
    if kind == "time":
        return "faster than" if standing == "ahead" else "slower than"
    return "smaller than" if standing == "ahead" else "larger than"


def fastest_streaming(dec):
    peers = [p for p in dec["peers"] if p["mode"] == "streaming" and p["time"]]
    return min(peers, key=lambda p: p["time"]["median"]) if peers else None


def item_range(items, op, tool_filter=None, lane=None):
    ts = [(p["time"], p["tool"]) for it in items or [] if it["op"] == op and (lane is None or it["lane"] == lane)
          for p in it["peers"] if "time" in p and (tool_filter is None or tool_filter(p["tool"]))]
    return (min(ts), max(ts)) if ts else None


# zipir's fixed workspace per operation, as the API reference (wiki/API.md, Workspaces) states it, in bytes; the CLI
# compresses BGZF with bgzf.Compressor and decodes each format with its Decompressor
WORKSPACE = {"compress": {"gzip": 428_632, "zlib": 428_632, "deflate": 428_632, "bgzf": 657_552, "zstd": 5_013_952},
             "decompress": {"gzip": 175_296, "zlib": 175_160, "deflate": 175_152, "bgzf": 175_520, "zstd": 8_808_832}}


def ends(rows, key):
    """The rows at either end of a spread: (lowest, highest) by key."""
    rows = [r for r in rows if r.get(key) is not None]
    return (min(rows, key=lambda r: r[key]), max(rows, key=lambda r: r[key])) if rows else (None, None)


def preset_detail(c):
    """Where each preset's lead is largest and smallest over the compressible shapes."""
    parts = []
    for p in ("fast", "even", "dense"):
        b = c["presets"][p]
        sh = [s for s in b["shapes"] if not s["incompressible"]]
        lo, hi = ends(sh, "time")
        s = f"{p} against {b['comparator']['label']}: time from {x(lo['time'])} (`{lo['shape']}`) to {x(hi['time'])} (`{hi['shape']}`)"
        if p != "fast":
            elo, ehi = ends(sh, "equal_speed")
            if elo:
                s += f", size at zipir's speed from {more(elo['equal_speed'])} (`{elo['shape']}`) to {more(ehi['equal_speed'])} (`{ehi['shape']}`)"
        parts.append(s)
    return f"{c['name']}, over the compressible shapes: " + "; ".join(parts) + "."


def less_time(ratio):
    """The comparator's time over zipir's, as how much less time zipir takes."""
    return f"{100 * (1 - 1 / ratio):.0f}%"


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


def preset_sentence(cs, lead):
    """Even and dense of a group of codecs that share a comparator: size at its own levels, time, then size at
    zipir's speed, with the noise named where the margin is inside it."""
    ev = [c["presets"]["even"] for c in cs]
    de = [c["presets"]["dense"] for c in cs]
    times = [b["time"]["median"] for b in ev + de]
    sizes = [b["size"]["median"] for b in ev + de]
    el, dl = ev[0]["comparator"]["label"], de[0]["comparator"]["label"]
    if max(abs(s - 1) for s in sizes) <= 0.002:
        own = f"even and dense write the same bytes as {el} and {dl} (within {100 * max(abs(s - 1) for s in sizes):.1f}%)"
    else:
        a, b = span([b['size']['median'] for b in ev], more), span([b['size']['median'] for b in de], more)
        both = f"{a.rsplit(' ', 1)[0]} and {b}" if a.rsplit(" ", 1)[1] == b.rsplit(" ", 1)[1] else f"{a} and {b}"
        own = f"{el} and {dl} write {both} than even and dense at their own levels"
    s = f"{lead}{own}, and zipir takes {span(times, less_time)} less time"
    if len(cs) == 1:
        s = (f"{lead}{own}, but take {x(ev[0]['time']['median'])} and {x(de[0]['time']['median'])} zipir's time")
    eqe = [b["equal_speed"]["median"] for b in ev if b.get("equal_speed")]
    eqd = [b["equal_speed"]["median"] for b in de if b.get("equal_speed")]
    level_e = all(b["equal_speed"]["standing"] == "level" for b in ev if b.get("equal_speed"))
    level_d = all(b["equal_speed"]["standing"] == "level" for b in de if b.get("equal_speed"))
    tool = short_label(el)
    if level_e and level_d:
        s += f". At zipir's speed the two are level: {tool} would write {span(eqe, more)} at even and {span(eqd, more)} at dense, inside the measurement's noise."
    else:
        s += (f". At zipir's speed, {tool} would write {span(eqe, more)} at even and {span(eqd, more)} at dense"
              + (", the dense margin inside the measurement's noise." if level_d and not level_e else "."))
    return s


def findings(r):
    """The report's findings in reading order, the sentences this README lists and report.json stores."""
    S = sentences(r)
    return [s for s in (S["presets_deflate"], S["presets_bgzf"], S["presets_zstd"], S["fast"], S["decode"],
                        S["memory"], S["scaling"], S["items"], S["incompressible"]) if s]


def sentences(r):
    """The page's findings, one sentence or two per subject, every number from report.json."""
    codecs = r["codecs"]
    by = {c["id"]: c for c in codecs}
    deflate = [by[i] for i in ("gzip", "zlib", "deflate") if i in by]
    S = {}
    S["presets_deflate"] = preset_sentence(deflate, f"In {names(deflate)}, ") if deflate else ""
    S["presets_bgzf"] = preset_sentence([by["bgzf"]], "In BGZF, ") if "bgzf" in by else ""
    S["presets_zstd"] = preset_sentence([by["zstd"]], "In zstd, ") if "zstd" in by else ""
    fa = [(c, c["presets"]["fast"]) for c in codecs]
    ahead = [(c, b) for c, b in fa if b["time"]["standing"] == "ahead"]
    behind = [(c, b) for c, b in fa if b["time"]["standing"] == "behind"]
    level = [(c, b) for c, b in fa if b["time"]["standing"] == "level"]
    parts = []
    if ahead:
        groups = {}
        for c, b in ahead:
            groups.setdefault((b["comparator"]["label"], more(b["size"]["median"])), []).append((c, b))
        parts.append(f"Fast is ahead in {names([c for c, _ in ahead])}, where " + "; ".join(
            f"{label} takes {' and '.join(x(b['time']['median']) for _, b in g)} zipir's time and writes {m}" for (label, m), g in groups.items()) + ".")
    if behind:
        parts.append(f"It is behind in {names([c for c, _ in behind])}: " + "; ".join(
            f"{b['comparator']['label']} takes {x(b['time']['median'])} zipir's time" + (f" but writes {more(b['size']['median'])}" if b["size"]["median"] > 1 else f" and writes {more(b['size']['median'])}")
            for _, b in behind) + ".")
    if level:
        parts.append(f"It is level in {names([c for c, _ in level])}.")
    S["fast"] = " ".join(parts)
    dec = []
    for c in codecs:
        f = fastest_streaming(c["decode"]) if c["decode"] else None
        if f:
            dec.append((f["time"]["median"], f["time"]["standing"], c["name"], r["tools"][f["tool"]]))
    dec.sort(reverse=True)
    ahead_d = [d for d in dec if d[1] == "ahead"]
    level_d = [d for d in dec if d[1] == "level"]
    behind_d = [d for d in dec if d[1] == "behind"]
    parts = []
    if ahead_d:
        parts.append("zipir decodes faster than the fastest streaming peer in " + names([{"name": n} for _, _, n, _ in ahead_d]) + ", which takes "
                     + ", ".join(f"{x(t)} zipir's time in {n} ({tool})" if i == 0 else f"{x(t)} in {n} ({tool})" for i, (t, _, n, tool) in enumerate(ahead_d)) + ".")
    if level_d:
        parts.append("It is level with it in " + names([{"name": n} for _, _, n, _ in level_d]) + " ("
                     + ", ".join(f"{tool} {x(t)}" for t, _, _, tool in level_d) + ", inside the measurement's noise).")
    if behind_d:
        parts.append("It is behind in " + names([{"name": n} for _, _, n, _ in behind_d]) + " ("
                     + ", ".join(f"{tool} {x(t)}" for t, _, _, tool in behind_d) + ").")
    S["decode"] = " ".join(parts)
    dfl = [c for c in codecs if c["id"] != "zstd"]
    zr = [c["presets"][p]["zipir"]["rss"]["median"] for c in dfl for p in ("fast", "even", "dense")]
    mult = [c["presets"][p]["memory"]["median"] for c in dfl for p in ("fast", "even", "dense")]
    base = [c["presets"][p]["comparator_point"]["rss"]["median"] - c["presets"][p]["comparator_point"]["rss_net"]["median"] for c in dfl for p in ("fast", "even", "dense")]
    work = [c["presets"][p]["comparator_point"]["rss_net"]["median"] for c in dfl for p in ("fast", "even", "dense")]
    S["memory"] = (f"In the DEFLATE formats zipir's whole process peaks at {span(zr, mib)} and the comparators' at {span(mult, lambda v: x(v, 1))} that, "
                   f"most of the difference being their program and libraries ({span(base, mib)} before any input, against zipir's {mib(min(zr))}, which is linked statically). "
                   f"zipir's workspace is {WORKSPACE['compress']['gzip']:,} bytes compressing and about {WORKSPACE['decompress']['gzip'] // 1000:,} KB decoding, allocated before any input as the peers allocate their own state; "
                   f"beyond that start-up the peers grow by {span(work, mib)} with the input, and zipir by nothing.")
    if "zstd" in by:
        zd = by["zstd"]["presets"]["dense"]
        S["memory"] += (f" In zstd, zipir dense peaks at {mib(zd['zipir']['rss']['median'])} and {zd['comparator']['label']} at {mib(zd['comparator_point']['rss']['median'])}, "
                        f"{mib(zd['comparator_point']['rss_net']['median'])} of it beyond start-up.")
    sc = []
    for c in codecs:
        pts = [p["anchor_time"] for s in (c["scaling"] or []) if s["op"] == "compress" for p in s["points"]]
        if pts:
            tool = next(s["anchor_label"] for s in c["scaling"] if s["op"] == "compress")
            sc.append(f"{tool} takes {span(pts, x)} zipir even's time in {c['name']}")
    S["scaling"] = ("Against the anchor timed beside it at every input size from 1 MiB up, " + "; ".join(sc) +
                    "; the fast and dense rungs were timed without an anchor, so this page makes no claim about how they scale.") if sc else ""
    it = []
    for c in codecs:
        s = c.get("items_summary")
        if not s:
            continue
        cm = [row["compress"]["median"] for row in s["sets"] if row["compress"]]
        dm = [row["decompress"]["median"] for row in s["sets"] if row["decompress"]]
        sent = (f"in {c['name']}, {r['tools'][s['compress_comparator']]} takes {span(cm, x)} zipir's time per item compressing at even, "
                f"and {r['tools'][s['decompress_comparator']]} {span(dm, x)} decompressing")
        if max(dm) < 1:
            sent += f", so zipir is slower at decoding small items in every set"
        fp = defaultdict(list)
        for row in s["sets"]:
            for q in row["faster_peers"]:
                fp[q["tool"]].append(q["time"]["median"])
        for tool, v in fp.items():
            sent += f"; {r['tools'][tool]} compresses them faster than zipir in some sets, at {span(v, x)}"
        it.append(sent)
    S["items"] = ("Small items, one at a time, the median per set over its item sizes and input levels: " + "; ".join(it) + ".") if it else ""
    inc = [(s["time"], s["size"], c["name"], c["presets"]["fast"]["comparator"]["label"], s["shape"])
           for c in codecs for s in c["presets"]["fast"]["incompressible"]]
    if inc:
        worst = max(inc, key=lambda v: v[1])
        S["incompressible"] = (f"On incompressible input ({' and '.join(f'`{s}`' for s in r['meta']['incompressible'])}) zipir stores the data; "
                               f"some fast comparators encode it instead and write up to {more(worst[1])} ({worst[3]} on `{worst[4]}` in {worst[2]}), taking {span([v[0] for v in inc], x)} zipir's time. "
                               "These shapes enter no median; they have their own table.")
    else:
        S["incompressible"] = ""
    return S


def readme(r, here):
    m, codecs = r["meta"], r["codecs"]
    by = {c["id"]: c for c in codecs}
    spread = m["batch_spread"]
    out = ["<!-- markdownlint-disable MD013 MD033 MD041 -->\n", "# zipir on linux-x86-avx2",
           "> <sub>zipir's five codecs against pinned peers on one core, every tool timed in the same run: each preset against one fixed comparator per codec, then decompression, memory, input size, and small items.</sub>\n",
           "- `zipir`: *built with `zig build -Doptimize=ReleaseFast` from the `src/` and `build.zig` of the commit that publishes this report, and every peer from that commit's adapters in `tools/`*",
           f"- `machine`: *{m['cpu']}, Linux x86-64; one pinned core; other work ran beside it (load average {m['load_average']['min']} to {m['load_average']['max']} on 32 threads)*",
           "- `runner`: *Zebrac 0.6.2; [`../lib/report_data.py`](../lib/report_data.py) in this commit writes `report.json` and `measurements.tsv` from the run, and [`../lib/report_readme.py`](../lib/report_readme.py) this page from `report.json`*",
           "- `data`:",
           f"  - **Shapes**: *{len(m['shapes'])} public inputs ([`../corpus/shapes.tsv`](../corpus/shapes.tsv)); {len(m['compressible'])} compressible ones carry every median, and {' and '.join(f'`{s}`' for s in m['incompressible'])}, which no encoder can shrink, are shown apart*",
           "  - **Sizes**: *prefixes of three inputs from 1 MiB up, for scaling*",
           "  - **Small items**: *five sets of independent items ([`../corpus/sets.tsv`](../corpus/sets.tsv))*",
           f"- `results`: *[`measurements.tsv`](measurements.tsv) holds every measured row; [`report.json`](report.json) what this page and its figures are drawn from*\n"]

    # Findings: report.json carries them (report_data.py stores findings(r)), so the page and this README say the same
    out.append("## Findings\n")
    out.append("\n".join(f"- {s}" for s in (r.get("findings") or findings(r))) + "\n")
    out.append(f"Each figure is the median over the {len(m['compressible'])} compressible shapes of a ratio between two tools timed in the same batch, with the 10th to 90th percentile over shapes beside it in the tables. A position is level when its median is within its pair's within-batch noise of 1.\n")

    # At a glance
    out.append("## At a glance\n")
    n = 1
    out.append(figure("summary", n, "For each codec and preset, the comparator's time and size as multiples of zipir's, median and 10th to 90th percentile over the compressible shapes",
                      "The comparator's time and size as multiples of zipir's, the median shape's with the 10th to 90th percentile over shapes; right of 1x the comparator is behind."))
    n += 1
    out.append("| Codec | Preset | Comparator | Time | Time p10 | Time p90 | Size | Size at zipir's speed | Memory | Standing |")
    out.append("| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |")
    for c in codecs:
        for p in ("fast", "even", "dense"):
            b = c["presets"][p]
            eq = b.get("equal_speed")
            out.append(f"| {c['name']} | {p} | {b['comparator']['label']} | {x(b['time']['median'])} | {x(b['time']['p10'])} | {x(b['time']['p90'])} | "
                       f"{b['size']['median']:.3f} | {f'{eq['median']:.3f}' if eq else '-'} | {x(b['memory']['median'], 1)} | {(eq if p != "fast" and eq else b['time'])['standing']} |")
    out.append("")
    out.append("- Every column is a multiple of zipir's figure: time and memory above 1x and size above 1 put zipir ahead. Time and size are the median shape's; p10 and p90 bound the middle 80% of shapes.")
    out.append("- Size at zipir's speed is the comparator's output read from all its measured levels at zipir's speed, over the shapes where two of its levels bracket zipir's speed; where zipir is faster or slower than every level, the shape is named under the preset's figure instead. Memory is whole-process peak RSS, the program and its libraries included: about 0.6 MiB for statically linked zipir on an empty input, 1.6 to 2.7 MiB for the dynamically linked peers. zipir allocates its fixed workspace before it reads any input, so subtracting the empty-input run would remove its working memory and not the peers'; this page does not subtract it.")
    out.append("- Standing is fast's time and even's and dense's size at zipir's speed, each level when its median is within the pair's within-batch noise of 1x.\n")

    zrows = ["| Codec | Preset | zipir MB/s | p10 | p90 | zipir ratio |", "| --- | --- | ---: | ---: | ---: | ---: |"]
    for c in codecs:
        for p in ("fast", "even", "dense"):
            z = c["presets"][p]["zipir"]
            zrows.append(f"| {c['name']} | {p} | {z['mbs']['median']:.0f} | {z['mbs']['p10']:.0f} | {z['mbs']['p90']:.0f} | {z['ratio']['median']:.2f} |")
    out.append(f"zipir's own speed and ratio, as context: absolute speeds move with the load beside the run. The same command timed in two batches of this run differs by {100 * spread['median']:.1f}% at the median, {100 * spread['p90']:.0f}% at the 90th percentile, because other work slowed whole batches; the ratios above compare tools inside one batch, which share that load.\n")
    out.append("\n".join(zrows) + "\n")

    # Presets against the comparators
    out.append("## Presets against the comparators\n")
    out.append("\n".join(f"- {preset_detail(c)}" for c in codecs) + "\n")
    out.append("Every tool's levels as speed relative to zipir's even preset against compression ratio, the median over the compressible shapes. A comparator level's speed is read against zipir in its own batch and carried to zipir even through zipir's presets timed together in the shape's curve batch.\n")
    for c in codecs:
        e, d = c["presets"]["even"], c["presets"]["dense"]
        cap = (f"{c['name']}: at zipir's speed, {e['comparator']['label'].rsplit(' ', 1)[0]} would write {more(e['equal_speed']['median'])} at even ({rng(e['equal_speed'], pct)} over the shapes where its levels bracket zipir's speed) "
               f"and {more(d['equal_speed']['median'])} at dense.")
        for name, blk in (("even", e), ("dense", d)):
            far = blk.get("equal_speed_beyond") or []
            for side in ("faster than every level", "slower than every level"):
                sh = [s for s in far if s["where"] == side]
                if sh:
                    near = "fastest" if side.startswith("faster") else "slowest"
                    cap += (f" On {', '.join(f'`{s['shape']}`' for s in sh)}, zipir {name} is {side.replace('every level', 'every level of the comparator')}, so no size at equal speed exists there and those shapes enter no median; "
                            f"its {near} level takes " + ", ".join(f"{x(s['edge_time'])} zipir's time and writes {more(s['edge_size'])}" for s in sh) + " respectively.")
        lo_e = e["equal_speed_lanes_only"]["median"] if e["equal_speed_lanes_only"] else None
        if lo_e and abs(lo_e / e["equal_speed"]["median"] - 1) > spread["median"]:
            cap += (f" Read from its three lane levels alone, even gives {pct(lo_e)}: a line between widely spaced levels cuts across a curve that bends, so the reading on every measured level is the one given.")
        out.append(figure(f"presets-{c['id']}", n, f"{c['name']} compression ratio against speed relative to zipir even, every tool and level", cap))
        n += 1

    # Incompressible
    out.append("## Incompressible input\n")

    out.append("`random` and `compressed` cannot be shrunk; an encoder can only store them, or encode them and write more than it read. The fast preset's ratio there is the comparator's time over zipir's in the same batch.\n")
    rows = ["| Codec | Preset | Shape | Time | Size |", "| --- | --- | --- | ---: | ---: |"]
    for c in codecs:
        for p in ("fast", "even", "dense"):
            for s in c["presets"][p]["incompressible"]:
                rows.append(f"| {c['name']} | {p} | `{s['shape']}` | {x(s['time'])} | {s['size']:.3f} |")
    out.append("\n".join(rows) + "\n")

    # Decompression
    out.append("## Decompression\n")
    dd = []
    for c in codecs:
        f = fastest_streaming(c["decode"]) if c["decode"] else None
        if f:
            lo, hi = ends(f["shapes"], "time")
            dd.append(f"- {c['name']}: {r['tools'][f['tool']]} takes from {x(lo['time'])} zipir's time (`{lo['shape']}`, {lo['input']}) to {x(hi['time'])} (`{hi['shape']}`, {hi['input']}).")
    out.append("\n".join(dd) + "\n")
    out.append("Every decoder reads the same compressed file in one batch; each peer's time is set against zipir's there, the median over the compressible shapes and every input file. A hollow bar is a peer that holds the whole input instead of streaming it.\n")
    for c in codecs:
        dec = c["decode"]
        f = fastest_streaming(dec)
        cap = (f"{c['name']}: inputs written by {', '.join(dec['inputs'])}. The fastest streaming peer, {r['tools'][f['tool']]}, takes {x(f['time']['median'])} zipir's time ({rng(f['time'])} over shapes and inputs)."
               if f else f"{c['name']}.")
        out.append(figure(f"decode-{c['id']}", n, f"{c['name']} decompression time of every decoder against zipir's", cap))
        n += 1

    # Memory
    out.append("## Peak memory\n")
    mm = []
    for c in codecs:
        b = c["presets"]["dense"]
        mm.append(f"- {c['name']}: zipir's workspace is {WORKSPACE['compress'][c['id']]:,} bytes compressing and {WORKSPACE['decompress'][c['id']]:,} decoding; "
                  f"at dense its whole process peaks at {mib(b['zipir']['rss']['median'])}, and {b['comparator']['label']}'s at {mib(b['comparator_point']['rss']['median'])}, "
                  f"{mib(b['comparator_point']['rss_net']['median'])} of it beyond start-up.")
    out.append("\n".join(mm) + "\n")
    out.append("Peak resident memory of the whole process, the median over the compressible shapes. It includes the program and its libraries, which are smaller for statically linked zipir; zipir's fixed workspace is allocated before any input is read, so an empty-input run already holds it and is not subtracted.\n")
    for c in codecs:
        parts = []
        for p in ("fast", "even", "dense"):
            b = c["presets"][p]
            parts.append(f"{p} {mib(b['zipir']['rss']['median'])} against {b['comparator']['label']}'s {mib(b['comparator_point']['rss']['median'])}")
        out.append(figure(f"memory-{c['id']}", n, f"{c['name']} peak memory of every tool, whole-process and net of start-up", f"{c['name']}: zipir " + "; ".join(parts) + "."))
        n += 1

    # Scaling
    out.append("## Scaling with input size\n")
    ss = []
    for c in codecs:
        for s in [s for s in (c["scaling"] or []) if s["op"] == "compress"]:
            a, b = s["points"][0], s["points"][-1]
            ss.append(f"- {c['name']} on `{s['shape']}`: {s['anchor_label']} takes {x(a['anchor_time'])} zipir even's time at {a['bytes'] // MIB} MiB and {x(b['anchor_time'])} at {b['bytes'] // MIB} MiB.")
    out.append("\n".join(ss) + "\n")
    out.append("Prefixes of three inputs from 1 MiB up. Each rung is one batch holding zipir and, at the middle lane, the codec's anchor, so the comparison the run supports is the anchor's time over zipir's at each rung; zipir's own MB/s is drawn faintly as context. The fast and dense rungs timed zipir alone.\n")
    for c in codecs:
        sc = [s for s in (c["scaling"] or []) if s["op"] == "compress"]
        if not sc:
            continue
        parts = []
        for s in sc:
            a, b = s["points"][0], s["points"][-1]
            parts.append(f"on `{s['shape']}`, {s['anchor_label']} takes {x(a['anchor_time'])} zipir even's time at {a['bytes'] // MIB} MiB and {x(b['anchor_time'])} at {b['bytes'] // MIB} MiB")
        out.append(figure(f"scaling-{c['id']}", n, f"{c['name']} time of the anchor over zipir's at each input size, and zipir's speed as context", f"{c['name']}: " + "; ".join(parts) + "."))
        n += 1

    # Items
    out.append("## Small items\n")
    rows = ["| Codec | Set | Compress | p10 | p90 | Decompress | p10 | p90 |", "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |"]
    for c in codecs:
        s = c.get("items_summary")
        for row in (s["sets"] if s else []):
            cc, dd2 = row["compress"], row["decompress"]
            rows.append(f"| {c['name']} | `{row['set']}` | " + (f"{x(cc['median'])} | {x(cc['p10'])} | {x(cc['p90'])}" if cc else "- | - | -")
                        + " | " + (f"{x(dd2['median'])} | {x(dd2['p10'])} | {x(dd2['p90'])}" if dd2 else "- | - | -") + " |")
    out.append("The comparator's time per item over zipir's, per set: compressing at even, the codec's even comparator (zlib-ng 5 in zlib and raw DEFLATE, libzstd 6 in zstd); decompressing, the fastest streaming decoder; the median over the set's item sizes and input levels, with p10 and p90. A dash is a set whose pairs were all flagged.\n")
    out.append("\n".join(rows) + "\n")
    out.append("Each item is compressed or decompressed on its own, with a 4-byte length before it that no ratio counts. zipir initializes its compressor or decompressor again for every item; the C adapters reset one context between items. A row whose start-up is half its wall time or more, whose rounds spread by half their median or more, or whose net time is not positive, is flagged in `report.json` and set against nothing. Ranges run over every set, item size and input level.\n")
    for c in codecs:
        if not c["items"]:
            continue
        ce = item_range(c["items"], "compress", lane="even")
        de = item_range(c["items"], "decompress")
        cap = f"{c['name']}: "
        cap += (f"compressing at even, the peers take {x(ce[0][0])} ({r['tools'][ce[0][1]]}) to {x(ce[1][0])} ({r['tools'][ce[1][1]]}) zipir's time per item"
                if ce else "no usable compression pair")
        cap += f"; decompressing, {x(de[0][0])} ({r['tools'][de[0][1]]}) to {x(de[1][0])} ({r['tools'][de[1][1]]})." if de else "."
        out.append(figure(f"items-{c['id']}", n, f"{c['name']} time per item of every tool as a multiple of zipir's, over item sizes", cap))
        n += 1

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


def main():
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    here = Path(sys.argv[1])
    r = json.loads((here / "report.json").read_text())
    (here / "README.md").write_text(readme(r, here))
    print(f"{here / 'README.md'}")


if __name__ == "__main__":
    main()
