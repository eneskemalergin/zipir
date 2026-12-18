#!/usr/bin/env python3
"""Draw the benchmark report's figures from a run's report.json, in light and dark.

usage: python3 figures.py REPORT.json OUTDIR [--palette assets/palette.json] [--png]

Writes OUTDIR/summary-, decode-, memory- and items-{light,dark}.svg with every codec in one figure, per codec
presets- and scaling-CODEC-{light,dark}.svg, and OUTDIR/summary.md, the at-a-glance table under the summary.
A figure carries no title or explanation: the page that shows it holds those as text. Every colour, line
width and marker size comes from the palette's figure block, and every text is TEXT units in a figure W
units wide; the figures draw the numbers they are given and compute no ranking. Standard library only.

With --png, every figure is also written as the PNG a README shows, beside its SVG under the same stem:
200 dpi on the theme's page colour, 256 colours without dithering, so the flat chart keeps its edges at a
fraction of the size. It is drawn by ImageMagick's librsvg renderer (`magick` on PATH) in the repository's
own JetBrains Mono (assets/fonts/), whatever fonts the machine has.

report.json, one per run, as bench/lib/report_data.py writes it. Every comparison is the comparator's
value over zipir's in the same batch, given as {median, p10, p90} over the run's compressible shapes; the
incompressible shapes are listed apart and enter no median.
  meta    run, cpu, shapes, compressible, incompressible, ...
  tools   {tool id: display name}
  codecs  [{id, name, comparators {fast, curve: {tool, level, label}},
            presets {fast|even|dense: {comparator {tool, level, label}, zipir, time, size, memory,
                                       equal_speed (even, dense; null where most shapes have none, own_level
                                       then), equal_speed_beyond, incompressible}},
            decode {inputs, zipir {mbs, rss}, peers [{tool, mode, time, rss}]},
            memory {budget, rows [{tool, levels {LEVEL or "decode": {rss, rss_net}}}]},
            frontier {shapes, median [{tool, level, speed_vs_zipir_even, ratio}]},
            scaling [{shape, op, lane, anchor_label, points [{bytes, anchor_time, zipir_mbs}]}],
            items_summary {compress_comparator, decompress_comparator, sets [{set, compress, decompress,
                           faster_peers}]}}]
Above 1x, zipir is ahead: the comparator takes longer, writes more or holds more.
"""
import argparse
import json
import math
import os
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PRESETS = ("fast", "even", "dense")
PEER_SHAPES = ("triangle", "diamond", "cross", "hexagon", "triangle-down", "pentagon")  # a grey peer's own marker
# zipir's memory budget for the DEFLATE formats: peak RSS below 2 MB, as the API reference states.
BUDGET = {"gzip": 2_000_000, "zlib": 2_000_000, "deflate": 2_000_000, "bgzf": 2_000_000}
W = 760  # a README shows a figure at the column's width: about 880 px on a wide screen, 380 px on a phone
TEXT = 15  # every text's size: about 17 px in an 880 px column and 7.5 px in a 380 px one
LINE = 22  # the height of a line of text at TEXT
PAD = 14  # the margin inside the figure's edge
CW = W - 2 * PAD  # the width the content is laid out in
FONT = "'JetBrains Mono', ui-monospace, SFMono-Regular, Menlo, Consolas, 'DejaVu Sans Mono', monospace"
ADVANCE = 0.6  # every face in FONT advances 0.6 em per character


def esc(s):
    return str(s).replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace('"', "&quot;")


def fmt(v):
    return f"{v:.1f}".rstrip("0").rstrip(".") if abs(v - round(v)) > 0.04 else str(int(round(v)))


def times(x):
    """A multiple: two decimals below 10 (1.02x), so a size gap of a few percent shows; 12.4x; 130x."""
    return f"{x:.2f}x" if x < 9.995 else f"{x:.1f}x" if x < 99.5 else f"{x:.0f}x"


def mib(b):
    return f"{b / 2**20:.2f} MiB" if b < 10 * 2**20 else f"{b / 2**20:.0f} MiB"


def size_label(b):
    for unit, n in (("GiB", 2**30), ("MiB", 2**20), ("KiB", 2**10)):
        if b >= n:
            return f"{fmt(b / n)} {unit}"
    return f"{int(b)} B"


class Theme:
    """The palette's figure block, resolved for one mode."""

    def __init__(self, palette, mode):
        p, f = palette[mode], palette["figure"]
        self.mode, self.p, self.f = mode, p, f
        cat = p["categorical"]
        self.series = {role: {**s, "colour": cat[s["slot"]]} for role, s in f["series"].items()}
        t = f["text"]
        self.size = TEXT  # the palette's size is for figures shown at their own scale; a report figure is scaled to the column
        self.tick, self.label, self.emph = p[t["ticks"]], p[t["labels"]], p[t["emphasis"]]
        self.emph_weight = t["emphasis_weight"]
        self.surface, self.ink = p["surface"], p["ink"]
        self.grid = p[f["grid"]["colour"]]
        self.axis = p[f["axis"]["colour"]]
        self.leader = p[f["leader"]["colour"]]
        self.ring = p[f["marker_ring"]["colour"]]
        self.ring_w = f["marker_ring"]["width"]


class Svg:
    def __init__(self, theme, height, desc):
        self.t, self.h, self.desc, self.items = theme, height, desc, []

    def add(self, s):
        self.items.append(s)

    def text(self, x, y, s, colour=None, anchor="start", weight=400, size=None, italic=False):
        # a halo of the surface colour keeps a label legible where it crosses a line
        self.add(f'<text x="{x:.1f}" y="{y:.1f}" fill="{colour or self.t.label}" font-size="{size or self.t.size}" '
                 f'stroke="{self.t.surface}" stroke-width="3" stroke-linejoin="round" paint-order="stroke"'
                 + (f' font-weight="{weight}"' if weight != 400 else "") + (f' text-anchor="{anchor}"' if anchor != "start" else "")
                 + (' font-style="italic"' if italic else "") + f">{esc(s)}</text>")

    def line(self, x1, y1, x2, y2, colour, width=1, dash=None, opacity=1):
        self.add(f'<line x1="{x1:.1f}" y1="{y1:.1f}" x2="{x2:.1f}" y2="{y2:.1f}" stroke="{colour}" stroke-width="{width}"'
                 + (f' stroke-dasharray="{dash}"' if dash else "") + (f' stroke-opacity="{opacity}"' if opacity < 1 else "") + "/>")

    def path(self, pts, colour, width, opacity=1, dash=None):
        d = "M" + "L".join(f"{x:.1f} {y:.1f}" for x, y in pts)
        self.add(f'<path d="{d}" fill="none" stroke="{colour}" stroke-width="{width}" stroke-linejoin="round" stroke-linecap="round"'
                 + (f' stroke-opacity="{opacity}"' if opacity < 1 else "") + (f' stroke-dasharray="{dash}"' if dash else "") + "/>")

    def mark(self, x, y, role, shape, r=4.2):
        """A peer's own marker shape, so it can be named in the legend instead of beside its line."""
        s = self.t.series[role]
        pts = {"triangle": [(0, -1.15), (1, 0.6), (-1, 0.6)], "triangle-down": [(0, 1.15), (1, -0.6), (-1, -0.6)],
               "diamond": [(0, -1.2), (1.1, 0), (0, 1.2), (-1.1, 0)],
               "hexagon": [(math.cos(a), math.sin(a)) for a in (math.pi / 3 * k + math.pi / 6 for k in range(6))],
               "pentagon": [(math.cos(a), math.sin(a)) for a in (2 * math.pi / 5 * k - math.pi / 2 for k in range(5))]}
        if shape == "cross":
            for dx, dy in ((1, 1), (1, -1)):
                self.line(x - dx * r, y - dy * r, x + dx * r, y + dy * r, s["colour"], 2)
            return
        d = "M" + "L".join(f"{x + px * r:.1f} {y + py * r:.1f}" for px, py in pts[shape]) + "Z"
        self.add(f'<path d="{d}" fill="{s["colour"]}" stroke="{self.t.ring}" stroke-width="1.5" paint-order="stroke"/>')

    def dot(self, x, y, role, hollow=False, r=None, square=False):
        s = self.t.series[role]
        r = r or s["marker"]
        fill = self.t.surface if hollow else s["colour"]
        stroke = s["colour"] if hollow else self.t.ring
        sw = 1.6 if hollow else self.t.ring_w
        op = f' fill-opacity="{s["opacity"]}"' if s["opacity"] < 1 and not hollow else ""
        if square:
            self.add(f'<rect x="{x - r:.1f}" y="{y - r:.1f}" width="{2 * r:.1f}" height="{2 * r:.1f}" fill="{fill}"{op} stroke="{stroke}" '
                     f'stroke-width="{sw}" paint-order="stroke"/>')
        else:
            self.add(f'<circle cx="{x:.1f}" cy="{y:.1f}" r="{r:.1f}" fill="{fill}"{op} stroke="{stroke}" stroke-width="{sw}" '
                     'paint-order="stroke"/>')

    def rect(self, x, y, w, h, fill, opacity=1, stroke=None):
        self.add(f'<rect x="{x:.1f}" y="{y:.1f}" width="{max(w, 0):.1f}" height="{h:.1f}" rx="2" fill="{fill}"'
                 + (f' fill-opacity="{opacity}"' if opacity < 1 else "") + (f' stroke="{stroke}" stroke-width="1.2"' if stroke else "") + "/>")

    def done(self):
        self.h += 2 * PAD
        return (f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{self.h:.0f}" viewBox="0 0 {W} {self.h:.0f}" '
                f'role="img" font-family="{FONT}">\n<desc>{esc(self.desc)}</desc>\n'
                f'<rect width="{W}" height="{self.h:.0f}" fill="{self.t.surface}"/>\n<g transform="translate({PAD} {PAD})">\n'
                + "\n".join(self.items) + "\n</g>\n</svg>\n")


def width(s, size):
    return len(s) * size * ADVANCE


def log_scale(lo, hi, a, b):
    llo, lhi = math.log(lo), math.log(hi)
    return lambda v: a + (math.log(v) - llo) / (lhi - llo) * (b - a)


def lin_scale(lo, hi, a, b):
    return lambda v: a + (v - lo) / (hi - lo) * (b - a)


def log_ticks(lo, hi):
    out, k = [], math.floor(math.log10(lo))
    while 10 ** k <= hi * 1.0001:
        for m in (1, 2, 5):
            v = m * 10 ** k
            if lo * 0.9999 <= v <= hi * 1.0001:
                out.append(v)
        k += 1
    return out


def thin(ticks, scale, gap=30):
    """Ticks at least `gap` px apart, 1 and the powers of ten kept first."""
    keep = sorted(ticks, key=lambda v: (abs(math.log10(v) - round(math.log10(v))) > 1e-9, v))
    out = []
    for v in keep:
        if all(abs(scale(v) - scale(u)) >= gap for u in out):
            out.append(v)
    return sorted(out)


def lin_ticks(lo, hi, n=5):
    step = 10 ** math.floor(math.log10((hi - lo) / n))
    for m in (1, 2, 2.5, 5, 10):
        if (hi - lo) / (m * step) <= n:
            step *= m
            break
    v = math.ceil(lo / step) * step
    out = []
    while v <= hi + 1e-9:
        out.append(round(v, 6))
        v += step
    return out


def pad_log(lo, hi, frac=0.08):
    span = math.log(hi) - math.log(lo) or 1
    return math.exp(math.log(lo) - frac * span), math.exp(math.log(hi) + frac * span)


def spread(labels, lo, hi, gap):
    """Move label positions (y, ...) apart by `gap`, keeping their order, inside [lo, hi]."""
    labels = sorted(labels, key=lambda l: l[0])
    for i in range(1, len(labels)):
        if labels[i][0] < labels[i - 1][0] + gap:
            labels[i] = (labels[i - 1][0] + gap, *labels[i][1:])
    over = labels[-1][0] - hi if labels else 0
    if over > 0:
        labels = [(y - over, *rest) for y, *rest in labels]
        for i in range(len(labels) - 2, -1, -1):
            if labels[i][0] > labels[i + 1][0] - gap:
                labels[i] = (labels[i + 1][0] - gap, *labels[i][1:])
    return [l for l in labels if l[0] >= lo - gap]


def legend(svg, y, items):
    """Rows of swatches: (kind, role or None, text). Wraps at the figure's width."""
    x = 0
    for kind, role, text in items:
        w = 24 + width(text, svg.t.size) + 26
        if x + w > CW and x:
            x, y = 0, y + LINE + 2
        if kind == "line":
            s = svg.t.series[role]
            svg.line(x, y - 5, x + 18, y - 5, s["colour"], s["line"], opacity=s["opacity"])
        elif kind == "dash":
            svg.line(x, y - 5, x + 18, y - 5, svg.t.series[role]["colour"] if role else svg.t.leader, 2 if role else 1, dash="4 3")
        elif kind.startswith("shape:"):
            svg.mark(x + 9, y - 5, role, kind[6:])
        elif kind in ("dot", "ring", "square", "hollow-square"):
            svg.dot(x + 9, y - 5, role, hollow=kind in ("ring", "hollow-square"), r=4.5, square="square" in kind)
        svg.text(x + 24, y, text, svg.t.label)
        x += w
    return y + 12


def name(report, tool, level=None):
    n = report["tools"].get(tool, tool)
    return f"{n} {level}" if level not in (None, "-", "") else n


# ---- shared: a median with its 10th to 90th percentile, rows grouped by codec --------------------


def q(stat):
    """(median, p10, p90) of a statistic, or None."""
    if not stat or stat.get("median") is None:
        return None
    return stat["median"], stat.get("p10", stat["median"]), stat.get("p90", stat["median"])


def pct(x):
    """A multiple of zipir's as a signed percentage of the comparator against zipir: 1.11 -> +11%."""
    v = 100 * (x - 1)
    return f"{v:+.1f}%" if abs(v) < 9.95 else f"{v:+.0f}%"


def whisker(svg, ax, y, stat, role, hollow=False, marks=()):
    """A median marker on its 10th to 90th percentile line, its value beside it on the side with room, away from the
    row's other `marks` (their x). A value past the axis's cap ends at the axis in an arrow, with the median written
    left of it."""
    m = q(stat)
    if not m:
        return
    med, lo, hi = m
    sx, cap, x0, x1 = ax["sx"], ax["cap"], ax["x0"], ax["x1"]
    s = svg.t.series[role]
    clip = lambda v: min(v, cap) if cap else v
    svg.line(sx(clip(lo)), y, sx(clip(hi)), y, s["colour"], 2, opacity=0.45)
    if cap and hi > cap:
        e = sx(cap)
        svg.add(f'<path d="M{e + 9:.1f} {y:.1f}L{e:.1f} {y - 5:.1f}L{e:.1f} {y + 5:.1f}Z" fill="{s["colour"]}"/>')
    if cap and med > cap:
        svg.text(sx(cap) - 8, y + 5, f"{times(med)}, past the axis", svg.t.label, anchor="end")
        return
    svg.dot(sx(med), y, role, hollow=hollow)
    text = times(med)
    tw = width(text, svg.t.size)
    left, right = sx(min(lo, med)) - 9, sx(clip(max(hi, med))) + (18 if cap and hi > cap else 9)
    fits = right + tw <= x1 + ax["room"]
    meets = lambda a: any(a - 6 < m < a + tw + 6 for m in marks)
    if fits and (meets(left - tw) or not (med < 1 and left - tw > x0)) and not (meets(right) and not meets(left - tw)):
        svg.text(right, y + 5, text, svg.t.label)
    else:
        svg.text(left, y + 5, text, svg.t.label, anchor="end")


def blocks(groups, top, head=32, rh=26, gap=8):
    """Rows grouped under a header, top to bottom. groups [(header, rows)] -> [(header, baseline)],
    [(row, centre)], bottom, and each group's rows as a span (top, bottom), for lines that must not cross a header."""
    heads, rows, spans, y = [], [], [], top
    for hd, rs in groups:
        heads.append((hd, y + head - 10))
        y += head
        spans.append((y, y + rh * len(rs)))
        for r in rs:
            rows.append((r, y + rh / 2))
            y += rh
        y += gap
    return heads, rows, y, spans


def ratio_axis(svg, x0, x1, ytop, yend, vals, label, cap=None, room=60, spans=None):
    """A log axis of multiples of zipir's from x0 to x1 over the rows ytop..yend: grid, ticks, its label under it,
    zipir's 1x dashed over each span of rows (ytop..yend without spans). vals: every median, p10 and p90 to show;
    cap: values above it end at the axis."""
    t = svg.t
    vals = [1.0] + [v for v in vals if not cap or v <= cap] + ([cap] if cap else [])
    lo, hi = pad_log(min(vals), max(vals), 0.06)
    lo, hi = min(lo, 0.9), max(hi, 1.1)
    sx = log_scale(lo, hi, x0, x1)
    ticks = log_ticks(lo, hi)
    if len(ticks) < 3:  # a narrow range: ticks every 0.05 or 0.1 instead of 1, 2 and 5
        ticks = [v for v in lin_ticks(lo, hi, 6) if v > 0]
    for v in thin(ticks, sx, 42):
        svg.line(sx(v), ytop, sx(v), yend, t.grid)
        svg.text(sx(v), yend + 20, f"{v:g}x", t.tick, anchor="middle")
    svg.line(x0, yend, x1, yend, t.axis)
    svg.text(x0, yend + 44, label, t.tick)
    for a, b in spans or [(ytop, yend)]:
        svg.line(sx(1), a, sx(1), b, t.series["zipir"]["colour"], 2, dash="5 4")
    return {"sx": sx, "cap": cap, "x0": x0, "x1": x1, "room": room}


def cap_for(stats):
    """An axis cap when one row's values sit far beyond every other's: 15% past the next highest value."""
    tops = sorted((max(m[0], m[2]) for m in map(q, stats) if m), reverse=True)
    return tops[1] * 1.15 if len(tops) > 1 and tops[0] > 3 * tops[1] else None


def baselines(report):
    """The empty-input peak (peak less the work's own) of zipir and of the comparators, in bytes: (lo, hi)."""
    z, cmp = [], []
    for c in report["codecs"]:
        for v in c["presets"].values():
            for who, out in (("zipir", z), ("comparator_point", cmp)):
                r, n = (v.get(who) or {}).get("rss"), (v.get(who) or {}).get("rss_net")
                if q(r) and q(n):
                    out.append(r["median"] - n["median"])
    return (min(z), max(z)) if z else None, (min(cmp), max(cmp)) if cmp else None


def comp_name(c, preset):
    return c["presets"][preset]["comparator"]["label"]


# ---- the summary: every codec and preset against its comparator --------------------------------


def decode_peer(c):
    """The streaming peer that decodes fastest against zipir: the smallest median time multiple."""
    peers = [p for p in c.get("decode", {}).get("peers", []) if p["mode"] == "streaming" and q(p["time"])]
    return min(peers, key=lambda p: p["time"]["median"]) if peers else None


def summary_rows(report):
    rows = []
    for c in report["codecs"]:
        for p in PRESETS:
            v = c["presets"].get(p)
            if not v:
                continue
            rows.append({"codec": c["name"], "label": p, "peer": v["comparator"]["label"], "role": "comparator",
                         "time": v.get("time"), "size": v.get("equal_speed") if p != "fast" else v.get("size"),
                         "size_own": v.get("size") if p != "fast" else None, "memory": v.get("memory"), "v": v})
        d = decode_peer(c)
        if d:
            rows.append({"codec": c["name"], "label": "decode", "peer": name(report, d["tool"]), "role": "peers",
                         "time": d["time"], "size": None, "size_own": None,
                         "memory": {"median": d["rss"]["median"] / c["decode"]["zipir"]["rss"]["median"],
                                    "p10": d["rss"]["p10"] / c["decode"]["zipir"]["rss"]["median"],
                                    "p90": d["rss"]["p90"] / c["decode"]["zipir"]["rss"]["median"]}, "v": d})
    return rows


def figure_summary(report, theme):
    """One block per codec, a row per preset and one for decoding: the comparator's time, and its size (at zipir's
    speed for even and dense), as multiples of zipir's."""
    rows = summary_rows(report)
    t, meta = theme, report["meta"]
    n = len(meta.get("compressible") or [])
    svg = Svg(t, 0, "")
    groups = []
    for r in rows:
        if not groups or groups[-1][0] != r["codec"]:
            groups.append((r["codec"], []))
        groups[-1][1].append(r)
    pre = width("decode ", t.size)
    short = lambda r: r["peer"].split(" (")[0]  # a label's note in brackets is left to the table under the figure
    lw = pre + max(width(short(r), t.size) for r in rows) + 16
    heads, placed, yend, spans = blocks(groups, 30)
    gap, room = 18, 58
    panels = (("time", "Time", "its time / zipir's"), ("size", "Size", "its bytes / zipir's"))
    vals = {key: [1.0] + [v for r in rows for k in ((key, "size_own") if key == "size" else (key,)) if q(r.get(k)) for v in q(r[k])]
            for key, _, _ in panels}
    # each panel as wide as its range of multiples needs, neither under 40% of the room
    ranges = {k: math.log(max(v) / min(v)) for k, v in vals.items()}
    share = min(0.6, max(0.4, ranges["time"] / sum(ranges.values())))
    free = CW - lw - 2 * gap - 2 * room
    axes, x0 = [], lw
    for key, title, label in panels:
        aw = free * (share if key == "time" else 1 - share)
        ax = ratio_axis(svg, x0, x0 + aw, 22, yend, vals[key], label, room=room, spans=spans)
        svg.text(x0, 14, title, t.emph, weight=t.emph_weight)
        axes.append((key, ax))
        x0 += aw + room + gap
    for hd, y in heads:
        svg.text(0, y, hd, t.emph, weight=t.emph_weight)
    for r, yc in placed:
        svg.text(0, yc + 5, r["label"], t.tick)
        svg.text(pre, yc + 5, short(r), t.label)
        for key, ax in axes:
            if key == "size" and q(r.get("size_own")):
                if q(r["size"]):
                    svg.dot(ax["sx"](r["size_own"]["median"]), yc, r["role"], hollow=True, r=4)
                else:  # no size at zipir's speed on most shapes: its size at its own level is the row's figure
                    whisker(svg, ax, yc, r["size_own"], r["role"], hollow=True)
            if q(r.get(key)):
                whisker(svg, ax, yc, r[key], r["role"])
    y = legend(svg, yend + 76, [
        ("dash", "zipir", "zipir (1x)"), ("dot", "comparator", "the codec's comparator"),
        ("ring", "comparator", "its size at its own level"), ("dot", "peers", "the fastest streaming decoder")])
    svg.h = y + 4
    svg.desc = ("For each codec and preset, the comparator's time and output size as multiples of zipir's, "
                f"medians over {n} compressible shapes: "
                + "; ".join(f"{r['codec']} {r['label']}: {r['peer']} {times(r['time']['median'])} time" for r in rows if q(r['time'])) + ".")
    return svg.done(), rows


def wrap(text, w, size):
    words, out, line = text.split(), [], ""
    for word in words:
        if width(line + " " + word, size) > w and line:
            out.append(line)
            line = word
        else:
            line = (line + " " + word).strip()
    return out + [line] if line else out


def span(stat):
    m = q(stat)
    return f"{times(m[0])} ({times(m[1])} to {times(m[2])})" if m else "-"


def summary_table(report, rows):
    meta = report["meta"]
    out = ["| Codec | Preset | Comparator | Its time | Its size | Its size at zipir's speed | Its memory |",
           "| --- | --- | --- | ---: | ---: | ---: | ---: |"]
    for r in rows:
        own = span(r["size_own"]) if r.get("size_own") else (span(r["size"]) if r["label"] == "fast" else "-")
        eq = span(r["size"]) if r["label"] in ("even", "dense") else "-"
        out.append(f"| {r['codec']} | {r['label']} | {r['peer']} | {span(r['time'])} | {own} | {eq} | {span(r['memory'])} |")
    notes = [
        "",
        f"- The comparator's time, size and peak memory as multiples of zipir's, median over {len(meta.get('compressible') or [])} compressible shapes with the 10th to 90th percentile in brackets: above 1x, zipir is ahead.",
        f"- {', '.join(meta.get('incompressible') or [])} are reported apart; decode rows set zipir against the fastest streaming peer on the same files.",
    ]
    return "\n".join(out + notes) + "\n"


# ---- per codec: the presets on the speed and size plane ------------------------------------------


def seg_hits(p, q_, box):
    """Whether the segment p-q_ crosses the box (x0, y0, x1, y1): Liang-Barsky clipping."""
    (x1, y1), (x2, y2), (bx0, by0, bx1, by1) = p, q_, box
    dx, dy, lo, hi = x2 - x1, y2 - y1, 0.0, 1.0
    for pk, qk in ((-dx, x1 - bx0), (dx, bx1 - x1), (-dy, y1 - by0), (dy, by1 - y1)):
        if pk == 0:
            if qk < 0:
                return False
        else:
            r = qk / pk
            if pk < 0:
                lo = max(lo, r)
            else:
                hi = min(hi, r)
            if lo > hi:
                return False
    return True


def overlaps(a, b):
    return a[0] < b[2] and b[0] < a[2] and a[1] < b[3] and b[1] < a[3]


class Plane:
    """One speed and ratio plane: every tool's levels as a line of points, in `area` (x0, y0, x1, y1) px over the data
    domain (speed lo, hi, log; ratio lo, hi). It keeps what a label must not cover: points and line segments."""

    def __init__(self, svg, area, dom, by, style, clip=None):
        self.svg, self.area = svg, area
        x0, y0, x1, y1 = area
        self.sx, self.sy = log_scale(dom[0], dom[1], x0, x1), lin_scale(dom[2], dom[3], y1, y0)
        self.points, self.segs, self.labels = [], [], []
        g = f'<g clip-path="url(#{clip})">' if clip else ""
        if clip:
            svg.add(f'<clipPath id="{clip}"><rect x="{x0:.1f}" y="{y0:.1f}" width="{x1 - x0:.1f}" height="{y1 - y0:.1f}"/></clipPath>{g}')
        for tool, series, role, mark, dash in style:
            line = [(self.sx(f["speed_vs_zipir_even"]["median"]), self.sy(f["ratio"]["median"])) for f in series]
            s_ = svg.t.series[role]
            svg.path(line, s_["colour"], s_["line"], s_["opacity"], dash=dash)
            self.segs += list(zip(line, line[1:]))
            for f, (x, y) in zip(series, line):
                mark(x, y)
                if x0 - 1 <= x <= x1 + 1 and y0 - 1 <= y <= y1 + 1:
                    self.points.append((x, y, tool, f))
        if clip:
            svg.add("</g>")

    def at(self, f):
        return self.sx(f["speed_vs_zipir_even"]["median"]), self.sy(f["ratio"]["median"])

    def blocked(self, b):
        x0, y0, x1, y1 = self.area
        if b[0] < x0 - 40 or b[2] > CW or b[1] < y0 - 6 or b[3] > y1:
            return True
        # a label keeps 2 px from every point and 5 px from every other label, so each reads as its own point's
        pad = (b[0] - 5, b[1] - 5, b[2] + 5, b[3] + 5)
        return (any(overlaps(b, (x - 8, y - 8, x + 8, y + 8)) for x, y, _, _ in self.points)
                or any(seg_hits(p, q_, b) for p, q_ in self.segs) or any(overlaps(pad, l[0]) for l in self.labels))

    def place(self, x, y, text, ways, size):
        """The first free place for `text` among `ways` from (x, y), as (box, tx, ty, anchor, leader), or None. A way
        is an offset (dx, dy, anchor), or ("margin", dy): the right margin beside the plane, joined to its point by a
        leader that crosses no label and no other point."""
        lw = width(text, size)
        for way in ways:
            if way[0] == "margin":
                tx, ty, anchor = self.area[2] + 14, y + way[1], "start"
            else:
                tx, ty, anchor = x + way[0], y + way[1], way[2]
            left = tx - (lw / 2 if anchor == "middle" else lw if anchor == "end" else 0)
            b = (left - 1, ty - 12, left + lw + 1, ty + 4)
            if self.blocked(b):
                continue
            leader = None
            if way[0] == "margin":
                leader = ((x + 6, y), (left - 3, ty - 5))
                if any(seg_hits(*leader, l[0]) for l in self.labels) or any(
                        seg_hits(*leader, (px - 5, py - 5, px + 5, py + 5)) for px, py, _, _ in self.points if abs(px - x) + abs(py - y) > 1):
                    continue
            return b, tx, ty, anchor, leader
        return None


def around(lw, above):
    """Places for a label around a point, nearest first: its preferred side, the other, right, left, the diagonals,
    then the same half a step further out; never so far that it reads as another point's."""
    out = []
    for k in (1, 1.5):
        up, down, side = (0, -12 * k, "middle"), (0, 21 * k, "middle"), 9 * k
        out += [up, down] if above else [down, up]
        out += [(side, 5, "start"), (-side, 5, "end"), (side, -9 * k, "start"), (side, 18 * k, "start"),
                (-side, -9 * k, "end"), (-side, 18 * k, "end")]
    return out


def figure_presets(report, c, theme):
    t = theme
    fr = c["frontier"]
    pts = [f for f in fr["median"] if q(f["speed_vs_zipir_even"]) and q(f["ratio"])]
    comp = {c["comparators"]["fast"]["tool"], c["comparators"]["curve"]["tool"]}
    by = {}
    for f in pts:
        by.setdefault(f["tool"], []).append(f)
    svg = Svg(t, 0, "")
    ends_w = max(width(name(report, k), t.size) for k in comp)
    ml, mr, mt, h = 52, ends_w + 16, 30, 380
    xs = [f["speed_vs_zipir_even"]["median"] for f in pts]
    ys = [f["ratio"]["median"] for f in pts]
    lo, hi = pad_log(min(xs), max(xs), 0.05)
    ypad = (max(ys) - min(ys)) * 0.1 or 0.1
    dom = (lo, hi, min(ys) - ypad, max(ys) + ypad)
    cf, cc = c["comparators"]["fast"]["tool"], c["comparators"]["curve"]["tool"]
    peers = sorted(t_ for t_ in by if not t_.startswith("zipir-") and t_ not in comp)
    shape_of = {t_: PEER_SHAPES[i % len(PEER_SHAPES)] for i, t_ in enumerate(peers)}
    dashed = lambda tool: tool == cf and cf != cc  # the fast comparator, when it is not also the curve comparator
    style = []
    for tool in sorted(by, key=lambda k: (k.startswith("zipir-"), k in comp)):
        role = "zipir" if tool.startswith("zipir-") else "comparator" if tool in comp else "peers"
        s_ = t.series[role]
        mark = ((lambda x, y, sh=shape_of[tool]: svg.mark(x, y, "peers", sh)) if role == "peers" else
                (lambda x, y, r=role, d=dashed(tool), m=s_["marker"]: svg.dot(x, y, r, r=m * (0.7 if r != "zipir" else 0.9), square=d)))
        style.append((tool, sorted(by[tool], key=lambda f: f["speed_vs_zipir_even"]["median"]), role, mark, "6 4" if dashed(tool) else None))

    # the labels, each tied to its point: each comparator's name beside its line's fastest end (placed first, as its
    # leader needs the most room), zipir's presets, and the comparators' level numbers
    zl = {f["level"]: f for f in by.get(f"zipir-{c['id']}", [])}
    wanted = []
    for tool, series, role, _, _ in style:
        if role == "comparator":
            ways = ([(9, 5 + dy, "start") for dy in (0, -14, 14)] + [(-9, 5 + dy, "end") for dy in (0, -14, 14)]
                    + [("margin", 5 + dy) for dy in (0, -18, 18, -36, 36, -54, 54, -72, 72, -90, 90)])
            wanted.append((series[-1], name(report, tool), ways, {"colour": t.emph, "weight": t.emph_weight}))
    for p in PRESETS:
        v = c["presets"].get(p)
        f = zl.get(v["zipir"]["level"]) if v else None
        if f:
            wanted.append((f, p, around(width(p, t.size), True), {"colour": t.emph, "weight": t.emph_weight}))
    for tool, series, role, _, _ in style:
        if role == "comparator":
            wanted += [(f, f["level"], around(width(f["level"], t.size), dashed(tool)), {"colour": t.label}) for f in series]

    def label_all(plane, items):
        """Place every label it can; returns the ones with no free place."""
        left = []
        for f, text, ways, st in items:
            x, y = plane.at(f)
            got = plane.place(x, y, text, ways, t.size)
            if got:
                plane.labels.append((got[0], got, text, st, (x, y)))
            else:
                left.append((f, text, ways, st))
        return left

    def draw_labels(plane):
        for b, (_, tx, ty, anchor, leader), text, st, _ in plane.labels:
            if leader:
                svg.line(*leader[0], *leader[1], t.leader)
            svg.text(tx, ty, text, anchor=anchor, **st)

    def axes(area, d, label_x=True):
        x0, y0, x1, y1 = area
        sx, sy = log_scale(d[0], d[1], x0, x1), lin_scale(d[2], d[3], y1, y0)
        for v in thin(log_ticks(d[0], d[1]) if len(log_ticks(d[0], d[1])) >= 2 else [v for v in lin_ticks(d[0], d[1], 4) if v > 0], sx, 44):
            svg.line(sx(v), y0, sx(v), y1, t.grid)
            svg.text(sx(v), y1 + 20, f"{v:g}x", t.tick, anchor="middle")
        yt = lin_ticks(d[2], d[3], 6 if y1 - y0 > 250 else 4)
        step = round(yt[1] - yt[0], 6) if len(yt) > 1 else 0.1
        dec = next(k for k in range(7) if round(step, k) == step)
        for v in yt:
            svg.line(x0, sy(v), x1, sy(v), t.grid)
            svg.text(x0 - 8, sy(v) + 5, f"{v:.{dec}f}", t.tick, anchor="end")
        svg.line(x0, y1, x1, y1, t.axis)

    # a dry run finds the labels with no free place in the whole plane: their points are shown again, enlarged
    area = (ml, mt, CW - mr, mt + h)
    trial = Svg(t, 0, "")
    probe = Plane(trial, area, dom, by, [(a, b_, r, (lambda x, y: None), d) for a, b_, r, _, d in style])
    stuck = label_all(probe, wanted)
    def regions(stuck, one=False):
        # the stuck points fall into clusters (points within 120 px of each other), or with `one`, a single cluster; each
        # cluster is shown again, enlarged, in the loosest frame and shortest panel where every label in it finds a place
        groups = []
        for w_ in stuck:
            x, y = probe.at(w_[0])
            near = groups if one else [g for g in groups if any(math.hypot(x - gx, y - gy) < 120 for gx, gy, _ in g)]
            merged = [(x, y, w_)] + [m for g in near for m in g]
            groups = [g for g in groups if g not in near] + [merged]
        insets = []
        for g in sorted(groups, key=lambda g: min(m[2][0]["speed_vs_zipir_even"]["median"] for m in g)):
            # the frame is the cluster's box in the main plane's pixels, padded alike on every side and widened to the
            # panel's shape, so the enlargement keeps the plane's proportions
            gx0, gx1 = min(m[0] for m in g), max(m[0] for m in g)
            gy0, gy1 = min(m[1] for m in g), max(m[1] for m in g)
            found = None
            iw = (CW - mr) - ml
            for pad in (90, 70, 55, 40, 30):
                for ih in (300, 360, 420):
                    fx0, fx1, fy0, fy1 = gx0 - pad, gx1 + pad, gy0 - pad, gy1 + pad
                    want = (fx1 - fx0) * ih / iw
                    if fy1 - fy0 < want:
                        cy = (fy0 + fy1) / 2
                        fy0, fy1 = cy - want / 2, cy + want / 2
                    else:
                        cx, half = (fx0 + fx1) / 2, (fy1 - fy0) * iw / ih / 2
                        fx0, fx1 = cx - half, cx + half
                    fx0, fx1, fy0, fy1 = max(fx0, area[0]), min(fx1, area[2]), max(fy0, area[1]), min(fy1, area[3])
                    unx = lambda px: math.exp(math.log(dom[0]) + (px - area[0]) / (area[2] - area[0]) * (math.log(dom[1]) - math.log(dom[0])))
                    uny = lambda py: dom[2] + (area[3] - py) / (area[3] - area[1]) * (dom[3] - dom[2])
                    frame = (unx(fx0), unx(fx1), uny(fy1), uny(fy0))
                    inn = lambda f, d=frame: d[0] <= f["speed_vs_zipir_even"]["median"] <= d[1] and d[2] <= f["ratio"]["median"] <= d[3]
                    test = Plane(Svg(t, 0, ""), (ml, 0, CW - mr, ih), frame, by, [(a_, b_, r, (lambda x, y: None), d) for a_, b_, r, _, d in style])
                    if not label_all(test, [w_ for w_ in wanted if inn(w_[0])]):
                        found = (frame, ih, inn)
                        break
                if found:
                    break
            if not found:
                raise SystemExit(f"{c['id']} presets: no enlargement gives {', '.join(m[2][1] for m in g)} a free place")
            insets.append(found)
        return insets

    # regions whose frames overlap are enlarged as one, so no point is shown twice
    insets = regions(stuck)
    while True:
        pair = next(((i, j) for i in range(len(insets)) for j in range(i + 1, len(insets))
                     if insets[i][0][0] < insets[j][0][1] and insets[j][0][0] < insets[i][0][1]
                     and insets[i][0][2] < insets[j][0][3] and insets[j][0][2] < insets[i][0][3]), None)
        if not pair:
            break
        both = [w_ for w_ in stuck if any(inn(w_[0]) for _, _, inn in (insets[pair[0]], insets[pair[1]]))]
        insets = [x_ for k, x_ in enumerate(insets) if k not in pair] + regions(both, one=True)
    inside = lambda f: any(inn(f) for _, _, inn in insets)

    axes(area, dom)
    svg.text(ml, mt + h + 44, "speed against zipir even (1x), log scale", t.tick)
    svg.text(0, mt - 14, "compression ratio, input over output", t.tick)
    main = Plane(svg, area, dom, by, style)
    left = label_all(main, [w_ for w_ in wanted if not inside(w_[0])])
    if left:
        raise SystemExit(f"{c['id']} presets: no free place for {', '.join(w_[1] for w_ in left)} outside the enlarged regions")
    draw_labels(main)
    y = mt + h + 70
    planes = [main]
    for k, (frame, ih, inn) in enumerate(insets):
        svg.text(0, y + 8, f"Enlarged: {frame[0]:.2g}x to {frame[1]:.2g}x zipir even's speed, ratio {frame[2]:.3g} to {frame[3]:.3g}", t.emph, weight=t.emph_weight)
        iarea = (ml, y + 40, CW - mr, y + 40 + ih)
        axes(iarea, frame)
        part = Plane(svg, iarea, frame, by, style, clip=f"inset-{c['id']}-{t.mode}-{k}")
        left = label_all(part, [w_ for w_ in wanted if inn(w_[0])])
        if left:
            raise SystemExit(f"{c['id']} presets: no free place for {', '.join(w_[1] for w_ in left)} in an enlarged region")
        draw_labels(part)
        planes.append(part)
        y = iarea[3] + 50
    # every label clear of every other label, point and line: the figure is not written otherwise
    for pl in planes:
        for i, (b, _, text, _, _) in enumerate(pl.labels):
            hit = ([o[2] for o in pl.labels[i + 1:] if overlaps(b, o[0])]
                   + ["a point" for x, y_, _, _ in pl.points if overlaps(b, (x - 6, y_ - 6, x + 6, y_ + 6))]
                   + ["a line" for p, q_ in pl.segs if seg_hits(p, q_, b)])
            if hit:
                raise SystemExit(f"{c['id']} presets: the label {text} overlaps {', '.join(map(str, hit))}")
    comps = ([("line", "comparator", f"{name(report, cc)}, the comparator for every preset")] if cf == cc else
             [("line", "comparator", f"{name(report, cc)}, the comparator for even and dense"),
              ("dash", "comparator", f"{name(report, cf)}, the comparator for fast")])
    y = legend(svg, y + 10, [("line", "zipir", "zipir: fast, even, dense"), *comps, *[(f"shape:{shape_of[t_]}", "peers", name(report, t_)) for t_ in peers]])
    svg.h = y + 4
    svg.desc = (f"{c['name']} median compression ratio against speed relative to zipir even, for zipir's presets and every "
                "peer's levels; " + "; ".join(f"zipir {p}: {pct(c['presets'][p]['equal_speed']['median'])} at equal speed"
                                              for p in ("even", "dense") if q(c["presets"].get(p, {}).get("equal_speed"))) + ".")
    return svg.done()


# ---- every codec in one figure: decoding, small items, memory ------------------------------------


def figure_decode(report, theme):
    """A block per codec, a row per decoder: its time to decompress the same file as zipir, over zipir's."""
    t = theme
    groups = []
    for c in report["codecs"]:
        dv = c.get("decode")
        if not dv or not dv.get("peers"):
            continue
        fastest = decode_peer(c)
        peers = sorted(dv["peers"], key=lambda p: p["time"]["median"] if q(p["time"]) else 9e9)
        z = q(dv["zipir"]["mbs"])
        groups.append((c["name"] + (f", zipir at {z[0]:.0f} MB/s" if z else ""),
                       [{"label": name(report, p["tool"]) + (" *" if p["mode"] != "streaming" else ""),
                         "role": "comparator" if p is fastest else "peers", "stat": p["time"],
                         "hollow": p["mode"] != "streaming", "tool": p["tool"]} for p in peers]))
    if not groups:
        return None
    svg = Svg(t, 0, "")
    lw = max(width(r["label"], t.size) for _, rs in groups for r in rs) + 24
    heads, placed, yend, spans = blocks(groups, 8)
    stats = [r["stat"] for _, rs in groups for r in rs]
    cap = cap_for(stats)
    ax = ratio_axis(svg, lw, CW - 70, 8, yend, [v for s_ in stats if q(s_) for v in q(s_)], "its time / zipir's, log scale",
                    cap=cap, room=70, spans=spans)
    for hd, y in heads:
        svg.text(0, y, hd, t.emph, weight=t.emph_weight)
    for r, yc in placed:
        svg.text(lw - 14, yc + 5, r["label"], t.emph if r["role"] == "comparator" else t.label, anchor="end",
                 weight=t.emph_weight if r["role"] == "comparator" else 400)
        whisker(svg, ax, yc, r["stat"], r["role"], hollow=r["hollow"])
    items = [("dash", "zipir", "zipir (1x)"), ("dot", "comparator", "the fastest streaming decoder"), ("dot", "peers", "the other decoders")]
    if any(r["hollow"] for _, rs in groups for r in rs):
        items.append(("ring", "peers", "* holds the whole input"))
    y = legend(svg, yend + 76, items)
    svg.h = y + 4
    svg.desc = "Decompression time of every decoder as a multiple of zipir's, per codec: " + "; ".join(
        f"{hd}: " + ", ".join(f"{r['label']} {times(r['stat']['median'])}" for r in rs if q(r["stat"])) for hd, rs in groups) + "."
    return svg.done()


def figure_items(report, theme):
    """A block per codec, a row per item set: the comparator's time per item over zipir's, compressing and
    decompressing side by side."""
    t = theme
    groups, faster = [], []
    for c in report["codecs"]:
        s = c.get("items_summary")
        if not s or not s.get("sets"):
            continue
        cc, dc = name(report, s["compress_comparator"]), name(report, s["decompress_comparator"])
        rows = [{**st, "others": [f_ for f_ in st.get("faster_peers", []) if f_["tool"] != s["compress_comparator"]]} for st in s["sets"]]
        groups.append((f"{c['name']}, against {cc}" if cc == dc else f"{c['name']}, against {cc} and {dc}", rows))
        faster += [name(report, f_["tool"]) for st in rows for f_ in st["others"]]
    if not groups:
        return None
    svg = Svg(t, 0, "")
    lw = max(width(st["set"], t.size) for _, rs in groups for st in rs) + 20
    heads, placed, yend, spans = blocks(groups, 30)
    gap = 18
    pw = (CW - lw - gap) / 2
    shapes = {who: PEER_SHAPES[i % len(PEER_SHAPES)] for i, who in enumerate(dict.fromkeys(faster))}
    axes = []
    for i, (key, title) in enumerate((("compress", "Compress, at even"), ("decompress", "Decompress"))):
        x0 = lw + i * (pw + gap)
        vals = [v for _, rs in groups for st in rs if q(st.get(key)) for v in q(st[key])]
        if key == "compress":
            vals += [v for _, rs in groups for st in rs for f_ in st["others"] for v in q(f_["time"])]
        axes.append((key, ratio_axis(svg, x0, x0 + pw - 58, 22, yend, vals, "its time per item / zipir's", room=58, spans=spans)))
        svg.text(x0, 14, title, t.emph, weight=t.emph_weight)
    for hd, y in heads:
        svg.text(0, y, hd, t.emph, weight=t.emph_weight)
    for st, yc in placed:
        svg.text(lw - 14, yc + 5, st["set"], t.label, anchor="end")
        for key, ax in axes:
            others = [(ax["sx"](f_["time"]["median"]), shapes[name(report, f_["tool"])]) for f_ in st["others"]] if key == "compress" else []
            if q(st.get(key)):
                whisker(svg, ax, yc, st[key], "comparator", marks=[at for at, _ in others])
            else:
                svg.text(ax["sx"](1) + 10, yc + 5, "flagged", t.tick)
            for at, shape in others:
                svg.mark(at, yc, "peers", shape)
    where = ", where it is faster than zipir" if len(shapes) == 1 else ""
    y = legend(svg, yend + 76, [("dash", "zipir", "zipir (1x)"), ("dot", "comparator", "the codec's comparator")]
               + [(f"shape:{sh}", "peers", who + where) for who, sh in shapes.items()])
    if len(shapes) > 1:
        svg.text(0, y + 12, "A grey shape is another peer, where it is faster than zipir", t.tick)
        y += 24
    svg.h = y + 4
    svg.desc = "Small items: the comparator's time per item over zipir's, per codec and set: " + "; ".join(
        f"{hd}: " + ", ".join(f"{st['set']} {times(st['compress']['median']) if q(st.get('compress')) else 'flagged'} compressing, "
                              f"{times(st['decompress']['median']) if q(st.get('decompress')) else 'flagged'} decompressing" for st in rs)
        for hd, rs in groups) + "."
    return svg.done()


def figure_memory(report, theme):
    """A block per codec, a row per tool: its whole-process peak at each level it runs, and decoding."""
    t = theme
    groups = []
    for c in report["codecs"]:
        mv = c.get("memory")
        if not mv or not mv.get("rows"):
            continue
        comp = {c["comparators"]["fast"]["tool"], c["comparators"]["curve"]["tool"]}
        rows = []
        for r in mv["rows"]:
            role = "zipir" if r["tool"].startswith("zipir-") else "comparator" if r["tool"] in comp else "peers"
            enc = [v["rss"]["median"] for k, v in r["levels"].items() if k != "decode" and q(v.get("rss"))]
            dec = r["levels"].get("decode", {}).get("rss")
            rows.append({"label": name(report, r["tool"]), "role": role, "enc": enc, "dec": dec["median"] if q(dec) else None})
        rows.sort(key=lambda r: (r["role"] != "zipir", r["role"] != "comparator", max(r["enc"] + [r["dec"] or 0])))
        groups.append((c["name"], rows, mv.get("budget") or BUDGET.get(c["id"])))
    if not groups:
        return None
    svg = Svg(t, 0, "")
    lw = max(width(r["label"], t.size) for _, rs, _ in groups for r in rs) + 24
    val = lambda r: f"{max(r['enc']) / 2**20:.1f}" if r["enc"] else "-"
    dval = lambda r: f"{r['dec'] / 2**20:.1f}" if r["dec"] else "-"
    rw = width("99.9 / 99.9", t.size)
    heads, placed, yend, _ = blocks([(hd, rs) for hd, rs, _ in groups], 30)
    x0, x1 = lw, CW - rw - 24
    vals = [v for _, rs, _ in groups for r in rs for v in r["enc"] + ([r["dec"]] if r["dec"] else [])]
    budgets = [b for _, _, b in groups if b]
    lo, hi = pad_log(min(vals + budgets), max(vals + budgets), 0.05)
    sx = log_scale(lo, hi, x0, x1)
    for v in thin(log_ticks(lo / 2**20, hi / 2**20), lambda u: sx(u * 2**20), 44):
        svg.line(sx(v * 2**20), 22, sx(v * 2**20), yend, t.grid)
        svg.text(sx(v * 2**20), yend + 20, f"{v:g}", t.tick, anchor="middle")
    svg.line(x0, yend, x1, yend, t.axis)
    svg.text(x0, yend + 44, "peak resident memory, MiB, log scale", t.tick)
    svg.text(CW, 14, "MiB: most / decode", t.tick, anchor="end")
    # the budget for a DEFLATE-format stream, over the codecs it applies to
    for (hd, rs, b), (_, y) in zip(groups, heads):
        if b:
            bottom = max(yc for r, yc in placed if r in rs) + 13
            svg.line(sx(b), y - 14, sx(b), bottom, t.leader, 1, dash="4 3")
    if budgets:
        svg.text(sx(budgets[0]) + 6, 14, f"{budgets[0] / 1e6:g} MB budget", t.tick)
    for hd, y in heads:
        svg.text(0, y, hd, t.emph, weight=t.emph_weight)
    for r, yc in placed:
        strong = r["role"] != "peers"
        svg.text(lw - 14, yc + 5, r["label"], t.emph if strong else t.label, anchor="end", weight=t.emph_weight if strong else 400)
        a = r["enc"] + ([r["dec"]] if r["dec"] else [])
        if len(a) > 1:
            svg.line(sx(min(a)), yc, sx(max(a)), yc, t.leader)
        if r["dec"]:
            svg.dot(sx(r["dec"]), yc, r["role"], hollow=True, square=True, r=4)
        for v in r["enc"]:
            svg.dot(sx(v), yc, r["role"], r=4)
        svg.text(CW, yc + 5, f"{val(r)} / {dval(r)}", t.label, anchor="end")
    y = legend(svg, yend + 76, [("dot", "zipir", "zipir"), ("dot", "comparator", "a comparator"), ("dot", "peers", "another peer"),
                                ("dot", "peers", "compressing, a dot per level"), ("hollow-square", "peers", "decompressing")])
    svg.h = y + 4
    svg.desc = "Whole-process peak memory of every tool, per codec, in MiB, largest compressing level and decoding: " + "; ".join(
        f"{hd}: " + ", ".join(f"{r['label']} {val(r)} and {dval(r)}" for r in rs) for hd, rs, _ in groups) + "."
    return svg.done()


# ---- per codec: scaling with input size ---------------------------------------------------------


def scaling_lanes(c):
    """The codec's compress ladders by preset: {preset: [series]}, presets in order. A series without a lane is even's,
    the one lane a ladder had when only zipir even was timed beside a comparator."""
    lanes = {}
    for s in c.get("scaling") or []:
        if s["op"] == "compress" and len(s["points"]) > 1:
            lanes.setdefault(s.get("lane") or "even", []).append(s)
    return {p: sorted(lanes[p], key=lambda s: s["shape"]) for p in PRESETS if p in lanes}


def figure_scaling(report, c, theme):
    """A grid: a row per ladder shape, a column per preset, each cell that preset's comparator's time over zipir's at
    each input size, timed in the same batch; under each size, zipir's own MB/s there. One log scale for the codec,
    so the presets compare."""
    t = theme
    lanes = scaling_lanes(c)
    if not lanes:
        return None
    svg = Svg(t, 0, "")
    presets = list(lanes)
    shapes = sorted({s["shape"] for ss in lanes.values() for s in ss})
    sizes = sorted({p["bytes"] for ss in lanes.values() for s in ss for p in s["points"]})
    vals = [1.0] + [p["anchor_time"] for ss in lanes.values() for s in ss for p in s["points"] if p.get("anchor_time")]  # zipir's line is always there
    lo, hi = pad_log(min(vals), max(vals), 0.12)
    yticks = log_ticks(lo, hi)
    if len(yticks) < 3:  # a narrow range: evenly spaced ticks instead of 1, 2 and 5
        yticks = [v for v in lin_ticks(lo, hi, 4) if v > 0]
    ml, gx, ph = 50, 26, 92
    cw = (CW - ml - (len(presets) - 1) * gx) / len(presets)
    y = 0
    for i, p in enumerate(presets):  # each column headed by its preset and comparator
        x0 = ml + i * (cw + gx)
        svg.text(x0, y + 16, p, t.emph, weight=t.emph_weight)
        svg.text(x0, y + 38, lanes[p][0]["anchor_label"].split(" (")[0], t.label)
    y += 52
    for shp in shapes:
        svg.text(0, y + 18, shp, t.emph, weight=t.emph_weight)
        mt = y + 46
        for i, p in enumerate(presets):
            x0 = ml + i * (cw + gx)
            x1 = x0 + cw
            sx = log_scale(sizes[0], sizes[-1], x0 + 26, x1 - 26)
            sy = log_scale(lo, hi, mt + ph - 28, mt)  # 28 px over the axis keep a value under its point clear of it
            for v in thin(yticks, sy, 24):
                svg.line(x0, sy(v), x1, sy(v), t.grid)
                if i == 0:
                    svg.text(x0 - 8, sy(v) + 5, f"{v:g}x", t.tick, anchor="end")
            svg.line(x0, mt + ph, x1, mt + ph, t.axis)
            if lo <= 1 <= hi:
                svg.line(x0, sy(1), x1, sy(1), t.series["zipir"]["colour"], 2, dash="5 4")
            s = next((s for s in lanes[p] if s["shape"] == shp), None)
            if not s:
                svg.text(x0, mt + ph / 2, "not timed", t.tick)
                continue
            pts = [q_ for q_ in s["points"] if q_.get("anchor_time")]
            line = [(sx(q_["bytes"]), sy(q_["anchor_time"])) for q_ in pts]
            st = t.series["comparator"]
            svg.path(line, st["colour"], st["line"], st["opacity"])
            for q_, (px, py) in zip(pts, line):
                svg.dot(px, py, "comparator", r=4)
                # above its point, or below it where the point is under zipir's 1x line or near the top
                above = q_["anchor_time"] >= 1 and py - 11 >= mt - 4
                svg.text(px, py - 11 if above else py + 22, times(q_["anchor_time"]), t.label, anchor="middle")
            for q_ in s["points"]:
                svg.text(sx(q_["bytes"]), mt + ph + 20, size_label(q_["bytes"]).replace(" MiB", "M").replace(" GiB", "G"), t.tick, anchor="middle")
                svg.text(sx(q_["bytes"]), mt + ph + 40, f"{q_['zipir_mbs']:.0f}", t.tick, anchor="middle")
        y = mt + ph + 56
    y = legend(svg, y + 8, [("line", "comparator", "the comparator named over each column, its time / zipir's"), ("dash", "zipir", "zipir (1x)")])
    svg.text(0, y + 16, "Under each size (M is MiB): zipir's own MB/s in that preset", t.tick)
    svg.h = y + 22
    svg.desc = f"{c['name']}: each preset's comparator's compression time over zipir's at growing input sizes, per shape: " + "; ".join(
        f"{p} against {lanes[p][0]['anchor_label']}: " + ", ".join(
            f"{s['shape']} {times(s['points'][0]['anchor_time'])} to {times(s['points'][-1]['anchor_time'])}" for s in lanes[p]) for p in presets) + "."
    return svg.done()


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("report", type=Path)
    ap.add_argument("out", type=Path)
    ap.add_argument("--palette", type=Path, default=ROOT / "assets" / "palette.json")
    ap.add_argument("--png", action="store_true", help="also write each figure as a PNG (needs `magick`)")
    a = ap.parse_args()
    report = json.loads(a.report.read_text())
    palette = json.loads(a.palette.read_text())
    a.out.mkdir(parents=True, exist_ok=True)
    written = []
    for mode in ("light", "dark"):
        theme = Theme(palette, mode)
        svg, rows = figure_summary(report, theme)
        figs = [("summary", svg)]
        figs += [(f"presets-{c['id']}", figure_presets(report, c, theme)) for c in report["codecs"]]
        figs += [("decode", figure_decode(report, theme)), ("memory", figure_memory(report, theme))]
        figs += [(f"scaling-{c['id']}", figure_scaling(report, c, theme)) for c in report["codecs"]]
        figs += [("items", figure_items(report, theme))]
        for stem, out in figs:
            if out:
                (a.out / f"{stem}-{mode}.svg").write_text(out)
                written.append(f"{stem}-{mode}.svg")
    (a.out / "summary.md").write_text(summary_table(report, rows))
    if a.png:
        pngs(a.out, written, palette)
    print(f"{a.out}: {len(written)} figures{' with their PNGs' if a.png else ''} and summary.md")


def pngs(outdir, names, palette):
    """Each SVG in `names` as OUTDIR/STEM.png: 200 dpi on its theme's page colour, 256 colours, no dithering."""
    # fontconfig told to look in assets/fonts, so the renderer draws the figure font from the repository
    conf = tempfile.NamedTemporaryFile("w", suffix=".conf", delete=False)
    conf.write('<?xml version="1.0"?>\n<!DOCTYPE fontconfig SYSTEM "fonts.dtd">\n<fontconfig>\n'
               f'  <dir>{ROOT / "assets" / "fonts"}</dir>\n'
               '  <include ignore_missing="yes">/etc/fonts/fonts.conf</include>\n</fontconfig>\n')
    conf.close()
    try:
        env = {**os.environ, "FONTCONFIG_FILE": conf.name}
        for name in names:
            svg = outdir / name
            page = palette["dark" if name.endswith("-dark.svg") else "light"]["surface"]
            part = svg.with_suffix(".png.part")
            subprocess.run(["magick", "-density", "200", "-background", page, f"RSVG:{svg}", "-flatten",
                            "-dither", "None", "-colors", "256", "-define", "png:compression-level=9",
                            f"PNG8:{part}"], env=env, check=True)
            part.replace(svg.with_suffix(".png"))
    finally:
        os.unlink(conf.name)


if __name__ == "__main__":
    main()
