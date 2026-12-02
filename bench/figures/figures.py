#!/usr/bin/env python3
"""Draw the benchmark report's figures from a run's report.json, in light and dark.

usage: python3 figures.py REPORT.json OUTDIR [--palette assets/palette.json] [--png]

Writes OUTDIR/summary-{light,dark}.svg, and per codec presets-, decode-, memory-, scaling- and items-CODEC-
{light,dark}.svg, plus OUTDIR/summary.md, the at-a-glance table that goes under the summary figure.
Every colour, line width, marker size and text size comes from the palette's figure block; the figures
draw the numbers they are given and compute no ranking. Standard library only.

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
                                       equal_speed (even, dense), equal_speed_beyond, incompressible}},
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
W = 826  # the width GitHub shows a figure at in a README column, so 1 px in the file is 1 px on the page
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
        self.size = t["size"]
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


def heading(svg, title, lines, y=22):
    svg.text(0, y, title, svg.t.emph, weight=600, size=14)
    rows = wrap(" ".join(lines), CW, svg.t.size)  # one paragraph, wrapped inside the figure
    for i, line in enumerate(rows):
        svg.text(0, y + 20 + 16 * i, line, svg.t.label)
    return y + 20 + 16 * len(rows) + 8


def legend(svg, y, items):
    """One row of swatches: (kind, role or None, text). Wraps at the figure's width."""
    x = 0
    for kind, role, text in items:
        w = 22 + width(text, svg.t.size) + 22
        if x + w > CW and x:
            x, y = 0, y + 20
        if kind == "line":
            s = svg.t.series[role]
            svg.line(x, y - 4, x + 16, y - 4, s["colour"], s["line"], opacity=s["opacity"])
        elif kind == "dash":
            svg.line(x, y - 4, x + 16, y - 4, svg.t.series[role]["colour"] if role else svg.t.leader, 2 if role else 1, dash="4 3")
        elif kind.startswith("shape:"):
            svg.mark(x + 8, y - 4, role, kind[6:])
        elif kind in ("dot", "ring", "square", "hollow-square"):
            svg.dot(x + 8, y - 4, role, hollow=kind in ("ring", "hollow-square"), r=4, square="square" in kind)
        elif kind == "bar":
            svg.rect(x, y - 9, 16, 9, svg.t.series[role]["colour"], svg.t.series[role]["opacity"])
        elif kind == "hollow-bar":
            svg.rect(x, y - 9, 16, 9, svg.t.surface, stroke=svg.t.series[role]["colour"])
        svg.text(x + 22, y, text, svg.t.label)
        x += w
    return y + 10


def name(report, tool, level=None):
    n = report["tools"].get(tool, tool)
    return f"{n} {level}" if level not in (None, "-", "") else n


# ---- shared: a median with its 10th to 90th percentile ------------------------------------------


def q(stat):
    """(median, p10, p90) of a statistic, or None."""
    if not stat or stat.get("median") is None:
        return None
    return stat["median"], stat.get("p10", stat["median"]), stat.get("p90", stat["median"])


def pct(x):
    """A multiple of zipir's as a signed percentage of the comparator against zipir: 1.11 -> +11%."""
    v = 100 * (x - 1)
    return f"{v:+.1f}%" if abs(v) < 9.95 else f"{v:+.0f}%"


def whisker(svg, sx, y, stat, role, hollow=False, label=None, left=None):
    """A median marker on a 10th to 90th percentile line, its value on the side away from zipir's 1x line
    (left of the line when the median is under 1x and the panel has room there)."""
    m = q(stat)
    if not m:
        return
    med, lo, hi = m
    s = svg.t.series[role]
    svg.line(sx(lo), y, sx(hi), y, s["colour"], 2, opacity=0.45)
    svg.dot(sx(med), y, role, hollow=hollow)
    if label is not False:
        text = label or times(med)
        x = sx(min(lo, med)) - 8
        if med < 1 and (left is None or x - width(text, svg.t.size) > left):
            svg.text(x, y + 4, text, svg.t.label, anchor="end")
        else:
            svg.text(sx(max(hi, med, 1)) + 8, y + 4, text, svg.t.label)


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
    rows = summary_rows(report)
    t, meta = theme, report["meta"]
    zb, cb = baselines(report)
    n = len(meta.get("compressible") or [])
    apart = ", ".join(meta.get("incompressible") or [])
    svg = Svg(t, 0, "")
    top = heading(svg, "zipir against each codec's comparator", [
        "Right of the amber line zipir is ahead: the comparator takes longer, writes more, or holds more memory.",
        f"Each marker is the median over {n} compressible shapes, its line the 10th to 90th percentile; timed in",
        f"the same batch as zipir. {apart} are apart (no codec compresses them). Even and dense size is at zipir's speed."]
        + ([f"Peak memory is the whole process: before any input, a comparator's process already holds {mib(cb[0])} to "
            f"{mib(cb[1])} (its runtime and shared libraries), zipir's {mib(zb[0])}"
            + (f" to {mib(zb[1])}" if zb[1] - zb[0] > 2**15 else "") + "."] if zb and cb else []))
    label_w = max(268, 144 + max(width(r["peer"], t.size) for r in rows) + 18)
    gap = 20
    pw = (CW - label_w - 2 * gap) / 3
    panels = [("time", "Time", "its time / zipir's"), ("size", "Output size", "its bytes / zipir's"),
              ("memory", "Peak memory", "its peak / zipir's")]
    rh, group_gap = 19, 12
    y0 = top + 26
    ys, y, last = [], y0, None
    for r in rows:
        if last and r["codec"] != last:
            y += group_gap
        ys.append(y)
        y += rh
        last = r["codec"]
    y_end = y
    for i, (key, title, axis) in enumerate(panels):
        x0 = label_w + i * (pw + gap)
        vals = [1.0]
        for r in rows:
            for k in (key, "size_own") if key == "size" else (key,):
                m = q(r.get(k))
                if m:
                    vals += [m[1], m[2], m[0]]
        lo, hi = pad_log(min(vals), max(vals), 0.08)
        lo, hi = min(lo, 0.8), max(hi, 1.25)
        sx = log_scale(lo, hi, x0, x0 + pw - 50)
        svg.text(x0, y0 - 14, title, t.emph, weight=t.emph_weight)
        for v in thin(log_ticks(lo, hi), sx):
            svg.line(sx(v), y0 - 6, sx(v), y_end, t.grid)
            svg.text(sx(v), y_end + 15, f"{v:g}x", t.tick, anchor="middle")
        svg.line(x0, y_end, x0 + pw - 50, y_end, t.axis)
        svg.text(x0, y_end + 31, axis, t.tick)
        svg.line(sx(1), y0 - 6, sx(1), y_end, t.series["zipir"]["colour"], 2, dash="5 4")
        for r, yy in zip(rows, ys):
            yc = yy + rh / 2
            if key == "size" and r.get("size_own") and q(r["size_own"]):
                svg.dot(sx(r["size_own"]["median"]), yc, r["role"], hollow=True, r=3.5)
            if q(r.get(key)):
                whisker(svg, sx, yc, r[key], r["role"], left=x0)
            else:
                svg.text(sx(1) + 9, yc + 4, "-", t.tick)
    last = None
    for r, yy in zip(rows, ys):
        yc = yy + rh / 2 + 4
        if r["codec"] != last:
            svg.text(0, yc, r["codec"], t.emph, weight=t.emph_weight)
        last = r["codec"]
        svg.text(132, yc, r["label"], t.tick, anchor="end")
        svg.text(144, yc, r["peer"], t.label)
    y = legend(svg, y_end + 58, [
        ("dash", "zipir", "zipir (1x)"), ("dot", "comparator", "the codec's comparator, median"),
        ("ring", "comparator", "size at its own level"), ("dot", "peers", "decode: the fastest streaming peer")])
    svg.h = y + 8
    svg.desc = ("For each codec and preset, the comparator's time, output size and peak memory as multiples of zipir's, "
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


def figure_presets(report, c, theme):
    t = theme
    fr = c["frontier"]
    pts = [f for f in fr["median"] if q(f["speed_vs_zipir_even"]) and q(f["ratio"])]
    comp = {c["comparators"]["fast"]["tool"], c["comparators"]["curve"]["tool"]}
    names = " and ".join(dict.fromkeys(name(report, c["comparators"][k]["tool"]) for k in ("fast", "curve")))
    by = {}
    for f in pts:
        by.setdefault(f["tool"], []).append(f)
    svg = Svg(t, 0, "")
    top = heading(svg, f"{c['name']}: the presets against {names}", [
        f"Each line is one tool's levels: median ratio over {fr['shapes']} compressible shapes against speed, as a multiple",
        "of zipir even's in the same batch. Up is smaller output, right is faster."])
    ml, mr, mt, h = 46, 120, top + 12, 330
    xs = [f["speed_vs_zipir_even"]["median"] for f in pts]
    ys = [f["ratio"]["median"] for f in pts]
    lo, hi = pad_log(min(xs), max(xs), 0.05)
    ylo, yhi = min(ys), max(ys)
    ypad = (yhi - ylo) * 0.1 or 0.1
    sx = log_scale(lo, hi, ml, CW - mr)
    sy = lin_scale(ylo - ypad, yhi + ypad, mt + h, mt)
    for v in thin(log_ticks(lo, hi), sx):
        svg.line(sx(v), mt, sx(v), mt + h, t.grid)
        svg.text(sx(v), mt + h + 15, f"{v:g}x", t.tick, anchor="middle")
    yt = lin_ticks(ylo - ypad, yhi + ypad)
    dec = max(0, -math.floor(math.log10(yt[1] - yt[0]))) if len(yt) > 1 else 1
    for v in yt:
        svg.line(ml, sy(v), CW - mr, sy(v), t.grid)
        svg.text(ml - 8, sy(v) + 4, f"{v:.{dec}f}", t.tick, anchor="end")
    svg.line(ml, mt + h, CW - mr, mt + h, t.axis)
    svg.text(ml, mt + h + 32, "speed against zipir even (1x), log scale", t.tick)
    svg.text(ml, mt - 8, "compression ratio, input over output, median", t.tick)
    order = sorted(by, key=lambda k: (k.startswith("zipir-"), k in comp))
    cf, cc = c["comparators"]["fast"]["tool"], c["comparators"]["curve"]["tool"]
    peers = sorted(t_ for t_ in by if not t_.startswith("zipir-") and t_ not in comp)
    shape_of = {t_: PEER_SHAPES[i % len(PEER_SHAPES)] for i, t_ in enumerate(peers)}
    dashed = lambda tool: tool == cf and cf != cc  # the fast comparator, when it is not also the curve comparator
    ends, boxes = [], []  # boxes: what a name must not cover (dots, level numbers, preset names), as (x0, y0, x1, y1)
    for tool in order:
        series = sorted(by[tool], key=lambda f: f["speed_vs_zipir_even"]["median"])
        role = "zipir" if tool.startswith("zipir-") else "comparator" if tool in comp else "peers"
        s_ = t.series[role]
        line = [(sx(f["speed_vs_zipir_even"]["median"]), sy(f["ratio"]["median"])) for f in series]
        svg.path(line, s_["colour"], s_["line"], s_["opacity"], dash="6 4" if dashed(tool) else None)
        for f, (x, y) in zip(series, line):
            if role == "peers":
                svg.mark(x, y, "peers", shape_of[tool])
            else:
                svg.dot(x, y, role, r=s_["marker"] * (0.7 if role != "zipir" else 0.9), square=dashed(tool))
            boxes.append((x - 5, y - 5, x + 5, y + 5))
        if role == "comparator":  # which dot is which level: the curve comparator's under its dots, the fast one's above
            for f, (x, y) in zip(series, line):
                lw = width(f["level"], t.size)
                ly = y - 9 if dashed(tool) else y + 16
                svg.text(x, ly, f["level"], t.label, anchor="middle")
                boxes.append((x - lw / 2, ly - 10, x + lw / 2, ly + 2))
        if role == "comparator":  # only zipir and the comparators are named beside their lines
            ends.append((line[-1][1], name(report, tool), role, line[-1]))
    zl = {f["level"]: f for f in by.get(f"zipir-{c['id']}", [])}
    for p in PRESETS:
        v = c["presets"].get(p)
        f = zl.get(v["zipir"]["level"]) if v else None
        if not f:
            continue
        x, y = sx(f["speed_vs_zipir_even"]["median"]), sy(f["ratio"]["median"])
        svg.text(x, y - 11, p, t.emph, anchor="middle", weight=t.emph_weight)
        boxes.append((x - width(p, t.size) / 2, y - 21, x + width(p, t.size) / 2, y - 9))
    # each name in the first free place near its line's fastest end: beside it, then a step up or down, then on its
    # left; a name moved off its end gets a short leader
    free = lambda b: b[0] >= ml and b[2] <= CW and b[1] >= mt - 4 and b[3] <= mt + h and not any(
        b[0] < q_[2] and q_[0] < b[2] and b[1] < q_[3] and q_[1] < b[3] for q_ in boxes)
    for ey, label, role, (ex, _) in sorted(ends, key=lambda e: e[0]):
        lw = width(label, t.size)
        at = None
        for dy in (0, -14, 14, -28, 28, -42, 42, -56, 56):
            for side in (1, -1):
                lx = ex + 9 if side > 0 else ex - 9 - lw
                b = (lx, ey + 4 + dy - 10, lx + lw, ey + 4 + dy + 2)
                if free(b):
                    at = (lx, ey + 4 + dy, b)
                    break
            if at:
                break
        if not at:
            at = (min(ex + 9, CW - lw), ey + 4, (0, 0, 0, 0))
        lx, ly, b = at
        if abs(ly - ey - 4) > 1:
            svg.line(ex, ey + (-5 if ly < ey else 5), lx - 1 if lx > ex else lx + lw + 1, ly - 4, t.leader)
        boxes.append(b)
        svg.text(lx, ly, label, t.emph if role == "comparator" else t.label, weight=t.emph_weight if role == "comparator" else 400)
    eq = [(p, q(c["presets"][p].get("equal_speed"))) for p in ("even", "dense") if c["presets"].get(p)]
    eq = [(p, m) for p, m in eq if m]
    y = mt + h + 54
    if eq:  # the claim the chart's geometry cannot carry exactly: the median over shapes, with its spread
        cn = name(report, c["comparators"]["curve"]["tool"])
        line = f"At zipir's speed, {cn} would write " + "; ".join(f"{pct(m[0])} at {p} ({pct(m[1])} to {pct(m[2])})" for p, m in eq) + "."
        for ln in wrap(line, CW, t.size):
            svg.text(0, y, ln, t.emph)
            y += 16
        y += 10
    comps = ([("line", "comparator", f"{name(report, cc)}, the comparator for every preset")] if cf == cc else
             [("line", "comparator", f"{name(report, cc)}, the comparator for even and dense"),
              ("dash", "comparator", f"{name(report, cf)}, the comparator for fast")])
    y = legend(svg, y, [("line", "zipir", "zipir: fast, even, dense"), *comps, *[(f"shape:{shape_of[t_]}", "peers", name(report, t_)) for t_ in peers]])
    svg.h = y + 8
    svg.desc = (f"{c['name']} median compression ratio against speed relative to zipir even, for zipir's presets and every "
                "peer's levels; " + "; ".join(f"zipir {p}: {pct(c['presets'][p]['equal_speed']['median'])} at equal speed"
                                              for p in ("even", "dense") if q(c["presets"].get(p, {}).get("equal_speed"))) + ".")
    return svg.done()


def clearance(pt, line):
    """The distance from a point to a polyline."""
    px, py = pt
    best = math.inf
    for (x1, y1), (x2, y2) in zip(line, line[1:]):
        dx, dy = x2 - x1, y2 - y1
        k = max(0, min(1, ((px - x1) * dx + (py - y1) * dy) / ((dx * dx + dy * dy) or 1)))
        best = min(best, math.hypot(px - x1 - k * dx, py - y1 - k * dy))
    return best if line[1:] else math.hypot(px - line[0][0], py - line[0][1])


# ---- per codec: dot rows of multiples (decode, items) ----------------------------------------------


def dot_rows(svg, top, rows, axis, lw=170):
    """Rows of (label, role, stat, hollow): a median marker on its 10th to 90th line, zipir's 1x dashed."""
    t = svg.t
    rh = 24
    x0, x1 = lw, CW - 80
    vals = [1.0] + [v for _, _, s, _ in rows if q(s) for v in q(s)]
    lo, hi = pad_log(min(vals), max(vals), 0.08)
    lo, hi = min(lo, 0.8), max(hi, 1.25)
    sx = log_scale(lo, hi, x0, x1)
    y0 = top + 8
    yend = y0 + len(rows) * rh
    for v in thin(log_ticks(lo, hi), sx):
        svg.line(sx(v), y0 - 4, sx(v), yend, t.grid)
        svg.text(sx(v), yend + 15, f"{v:g}x", t.tick, anchor="middle")
    svg.line(x0, yend, x1, yend, t.axis)
    svg.line(sx(1), y0 - 8, sx(1), yend, t.series["zipir"]["colour"], 2, dash="5 4")
    svg.text(sx(1), y0 - 12, "zipir", t.emph, anchor="middle", weight=t.emph_weight)
    svg.text(x0, yend + 32, axis, t.tick)
    for i, (label, role, stat, hollow) in enumerate(rows):
        yc = y0 + i * rh + rh / 2
        svg.text(x0 - 12, yc + 4, label, t.emph if role == "comparator" else t.label, anchor="end",
                 weight=t.emph_weight if role == "comparator" else 400)
        if q(stat):
            whisker(svg, sx, yc, stat, role, hollow=hollow, left=x0)
        else:
            svg.text(sx(1) + 10, yc + 4, "no time: the pair is flagged", t.tick)
    return yend + 56


def figure_decode(report, c, theme):
    t = theme
    dv = c.get("decode")
    if not dv or not dv.get("peers"):
        return None
    z = q(dv["zipir"]["mbs"])
    fastest = decode_peer(c)
    peers = sorted(dv["peers"], key=lambda p: p["time"]["median"] if q(p["time"]) else 9e9)
    svg = Svg(t, 0, "")
    sub = [f"Each peer's time to decompress the same file as zipir, as a multiple of zipir's: right of 1x, zipir is faster.",
           f"Median over the compressible shapes and inputs ({', '.join(dv['inputs'])}), line the 10th to 90th percentile."]
    if z:
        sub.append(f"zipir itself decompresses at a median {z[0]:.0f} MB/s of output"
                   + (f"; the fastest streaming peer is {name(report, fastest['tool'])}." if fastest else "."))
    top = heading(svg, f"{c['name']}: decompression", sub)
    rows = [(name(report, p["tool"]) + (" *" if p["mode"] != "streaming" else ""), "comparator" if fastest and p is fastest else "peers",
             p["time"], p["mode"] != "streaming") for p in peers]
    y = dot_rows(svg, top, rows, "its time / zipir's, log scale")
    items = [("dash", "zipir", "zipir (1x)"), ("dot", "comparator", "the fastest streaming peer"), ("dot", "peers", "other peers")]
    if any(p["mode"] != "streaming" for p in peers):
        items.append(("ring", "peers", "* holds the whole input"))
    y = legend(svg, y, items)
    svg.h = y + 8
    svg.desc = f"{c['name']} decompression time as a multiple of zipir's: " + "; ".join(
        f"{name(report, p['tool'])} {times(p['time']['median'])}" for p in peers if q(p["time"])) + "."
    return svg.done()


def figure_items(report, c, theme):
    t = theme
    s = c.get("items_summary")
    if not s or not s.get("sets"):
        return None
    cc, dc = name(report, s["compress_comparator"]), name(report, s["decompress_comparator"])
    svg = Svg(t, 0, "")
    top = heading(svg, f"{c['name']}: small items, one at a time", [
        "Each item is compressed or decompressed on its own, with a 4-byte length before it, as a record store does.",
        f"The comparator's time per item as a multiple of zipir's, per set: {cc} compressing, {dc} decompressing.",
        "Median over the set's item sizes, line the 10th to 90th percentile; right of 1x, zipir is faster."])
    rows = []
    for st in s["sets"]:
        rows.append((f"{st['set']}, compress", "comparator", st.get("compress"), False))
        rows.append((f"{st['set']}, decompress", "peers", st.get("decompress"), False))
    y = dot_rows(svg, top, rows, "its time per item / zipir's, log scale", lw=250)
    who = {}
    for st in s["sets"]:
        for p_ in st.get("faster_peers", []):
            who.setdefault(name(report, p_ if isinstance(p_, str) else p_.get("tool", "")), []).append(st["set"])
    if who:
        text = "; ".join(f"{k} is faster than zipir per item on {', '.join(v)}" for k, v in sorted(who.items())) + "."
        for line in wrap(text, CW, t.size):
            svg.text(0, y, line, t.label)
            y += 16
        y += 8
    y = legend(svg, y, [("dash", "zipir", "zipir (1x)"), ("dot", "comparator", f"compressing, against {cc}"),
                        ("dot", "peers", f"decompressing, against {dc}")])
    svg.h = y + 8
    svg.desc = f"{c['name']} small items: the comparator's time per item over zipir's, per set: " + "; ".join(
        f"{st['set']} compress {times(st['compress']['median'])}, decompress {times(st['decompress']['median'])}"
        for st in s["sets"] if q(st.get("compress")) and q(st.get("decompress"))) + "."
    return svg.done()


# ---- per codec: peak memory ----------------------------------------------------------------------


def figure_memory(report, c, theme):
    t = theme
    mv = c.get("memory")
    if not mv or not mv.get("rows"):
        return None
    comp = {c["comparators"]["fast"]["tool"], c["comparators"]["curve"]["tool"]}
    budget = mv.get("budget") or BUDGET.get(c["id"])
    rows = []
    for r in mv["rows"]:
        role = "zipir" if r["tool"].startswith("zipir-") else "comparator" if r["tool"] in comp else "peers"
        enc = {k: v["rss"]["median"] for k, v in r["levels"].items() if k != "decode" and q(v.get("rss"))}
        dec = r["levels"].get("decode", {}).get("rss")
        rows.append({"label": "zipir" if role == "zipir" else name(report, r["tool"]), "role": role,
                     "enc": enc, "dec": dec["median"] if q(dec) else None})
    rows.sort(key=lambda r: (r["role"] != "zipir", max(list(r["enc"].values()) + [r["dec"] or 0])))
    z = rows[0]
    svg = Svg(t, 0, "")
    zl = [lv for rr in mv["rows"] if rr["tool"].startswith("zipir-") for k, lv in rr["levels"].items()]
    zb = [lv["rss"]["median"] - lv["rss_net"]["median"] for lv in zl if q(lv.get("rss")) and q(lv.get("rss_net"))]
    pb = [lv["rss"]["median"] - lv["rss_net"]["median"] for rr in mv["rows"] if not rr["tool"].startswith("zipir-")
          for lv in rr["levels"].values() if q(lv.get("rss")) and q(lv.get("rss_net"))]
    zs = sorted(lv["rss"]["median"] for lv in zl if q(lv.get("rss")))
    sub = ["Whole-process peak resident memory, the median over the compressible shapes, at each level a tool runs.",
           f"zipir peaks at {mib(zs[0])}" + (f" to {mib(zs[-1])}" if zs[-1] - zs[0] > 2**15 else "")
           + (f"; before any input its process already holds {mib(min(zb))}" if zb else "")
           + (f", a peer's {mib(min(pb))} to {mib(max(pb))} (runtime and shared libraries)." if pb else ".")]
    lad = [s_ for s_ in c.get("scaling") or [] if s_["op"] == "compress" and len(s_["points"]) > 1]
    grow = [(s_["shape"], s_["points"][0], s_["points"][-1]) for s_ in lad if s_["points"][-1]["zipir_rss"] - s_["points"][0]["zipir_rss"] > 2**17]
    if grow:  # stated from the ladder, where the input grows
        shp, a0, a1 = grow[0]
        sub.append(f"On the size ladder zipir's peak at even grows with the input, {mib(a0['zipir_rss'])} at {size_label(a0['bytes'])} to "
                   f"{mib(a1['zipir_rss'])} at {size_label(a1['bytes'])} on {shp}, then stays.")
    if budget:
        sub.append(f"The dashed line is zipir's budget for a DEFLATE-format stream, {budget / 1e6:.0f} MB.")
    top = heading(svg, f"{c['name']}: peak memory", sub)
    lw, rh = 150, 22
    vals = [v for r in rows for v in list(r["enc"].values()) + [r["dec"]] if v] + ([budget] if budget else [])
    lo, hi = pad_log(min(vals), max(vals), 0.08)
    x0, x1 = lw, CW - 160
    sx = log_scale(lo, hi, x0, x1)
    y0 = top + 8
    yend = y0 + len(rows) * rh
    for v in thin(log_ticks(lo / 2**20, hi / 2**20), lambda u: sx(u * 2**20)):
        svg.line(sx(v * 2**20), y0 - 4, sx(v * 2**20), yend, t.grid)
        svg.text(sx(v * 2**20), yend + 15, f"{v:g}", t.tick, anchor="middle")
    svg.line(x0, yend, x1, yend, t.axis)
    svg.text(x0, yend + 32, "MiB, log scale", t.tick)
    svg.text(x1 + 14, y0 - 8, "largest level / decode", t.tick)
    if budget:
        svg.line(sx(budget), y0 - 10, sx(budget), yend, t.leader, 1, dash="4 3")
        svg.text(sx(budget) + 5, y0 - 2, "budget", t.tick)
    for i, r in enumerate(rows):
        yc = y0 + i * rh + rh / 2
        svg.text(x0 - 10, yc + 4, r["label"], t.emph if r["role"] != "peers" else t.label, anchor="end",
                 weight=t.emph_weight if r["role"] != "peers" else 400)
        a = list(r["enc"].values()) + ([r["dec"]] if r["dec"] else [])
        if len(a) > 1:
            svg.line(sx(min(a)), yc, sx(max(a)), yc, t.leader)
        if r["dec"]:
            svg.dot(sx(r["dec"]), yc, r["role"], hollow=True, square=True, r=3.6)
        for v in r["enc"].values():
            svg.dot(sx(v), yc, r["role"], r=3.6)
        big = max(r["enc"].values()) if r["enc"] else None
        svg.text(x1 + 14, yc + 4, " / ".join(x for x in (mib(big) if big else "-", mib(r["dec"]) if r["dec"] else "-")), t.label)
    y = legend(svg, yend + 56, [("dot", "peers", "compressing, one dot per level"), ("hollow-square", "peers", "decompressing")])
    svg.h = y + 8
    svg.desc = f"{c['name']} peak memory: " + "; ".join(
        f"{r['label']} {mib(max(r['enc'].values())) if r['enc'] else '-'} compressing, {mib(r['dec']) if r['dec'] else '-'} decompressing" for r in rows) + "."
    return svg.done()


# ---- per codec: scaling with input size ---------------------------------------------------------


def figure_scaling(report, c, theme):
    t = theme
    series = [s for s in c.get("scaling") or [] if s["op"] == "compress" and len(s["points"]) > 1]
    if not series:
        return None
    anchor = series[0]["anchor_label"]
    svg = Svg(t, 0, "")
    top = heading(svg, f"{c['name']}: compression as the input grows", [
        f"Prefixes of each ladder shape at growing sizes, zipir even against {anchor} in the same batch: {anchor}'s time "
        "as a multiple of zipir's, one panel per shape. A flat line holds its standing whatever the input's size; "
        "above 1x, zipir is faster. Under each point, zipir's own speed."])
    sizes = sorted({p["bytes"] for s in series for p in s["points"]})
    vals = [p["anchor_time"] for s in series for p in s["points"] if p.get("anchor_time")]
    lo, hi = pad_log(min(vals), max(vals), 0.15)
    with_one = lo <= 1.0
    cols, gap, ml, h = 2, 46, 46, 150
    pw = (CW - (cols - 1) * gap - cols * ml) / cols
    y = top + 6
    for i, s in enumerate(series):
        col = i % cols
        if col == 0 and i:
            y += h + 74
        x0 = ml + col * (pw + gap + ml)
        x1, mt = x0 + pw, y + 22
        sx = log_scale(sizes[0], sizes[-1], x0 + 10, x1 - 10)
        sy = log_scale(lo, hi, mt + h, mt)
        svg.text(x0 - ml, mt - 10, s["shape"], t.emph, weight=t.emph_weight)
        for b in sizes:
            svg.line(sx(b), mt, sx(b), mt + h, t.grid)
            svg.text(sx(b), mt + h + 15, size_label(b).replace(" ", ""), t.tick, anchor="middle")
        for v in thin(log_ticks(lo, hi), sy, 18):
            svg.line(x0, sy(v), x1, sy(v), t.grid)
            svg.text(x0 - 6, sy(v) + 4, f"{v:g}x", t.tick, anchor="end")
        svg.line(x0, mt + h, x1, mt + h, t.axis)
        if with_one:
            svg.line(x0, sy(1), x1, sy(1), t.series["zipir"]["colour"], 2, dash="5 4")
        pts = [p for p in s["points"] if p.get("anchor_time")]
        line = [(sx(p["bytes"]), sy(p["anchor_time"])) for p in pts]
        st = t.series["comparator"]
        svg.path(line, st["colour"], st["line"], st["opacity"])
        for p, (px, py) in zip(pts, line):
            svg.dot(px, py, "comparator", r=3.2)
            svg.text(px, py - 9, times(p["anchor_time"]), t.label, anchor="middle")
            under = py + 18 <= mt + h - 6  # zipir's MB/s under the point, or above its value when the axis is too close
            svg.text(px, py + 18 if under else py - 23, f"{p['zipir_mbs']:.0f}", t.tick, anchor="middle")
        missing = [b for b in sizes if b > pts[-1]["bytes"]]
        if missing:
            svg.text(x1, mt + h - 8, f"no {', '.join(size_label(b) for b in missing)}: the input is {size_label(pts[-1]['bytes'])}",
                     t.tick, anchor="end")
    y += h + 70
    note = ("1x (zipir) is drawn dashed" if with_one else f"zipir (1x) sits below every panel's range: {anchor} is slower at every size") +         "; the numbers under the points are zipir even's MB/s."
    for ln in wrap(note, CW, t.size):
        svg.text(0, y, ln, t.tick)
        y += 16
    y = legend(svg, y + 8, [("line", "comparator", f"{anchor}'s time / zipir's")] + ([("dash", "zipir", "zipir even (1x)")] if with_one else []))
    svg.h = y + 8
    svg.desc = f"{c['name']}: {anchor}'s compression time over zipir even's at growing input sizes, per shape: " + "; ".join(
        f"{s['shape']} {times(s['points'][0]['anchor_time'])} at {size_label(s['points'][0]['bytes'])} to "
        f"{times(s['points'][-1]['anchor_time'])} at {size_label(s['points'][-1]['bytes'])}" for s in series) + "."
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
        (a.out / f"summary-{mode}.svg").write_text(svg)
        written.append(f"summary-{mode}.svg")
        for c in report["codecs"]:
            for kind, draw in (("presets", figure_presets), ("decode", figure_decode), ("memory", figure_memory),
                               ("scaling", figure_scaling), ("items", figure_items)):
                out = draw(report, c, theme)
                if out:
                    (a.out / f"{kind}-{c['id']}-{mode}.svg").write_text(out)
                    written.append(f"{kind}-{c['id']}-{mode}.svg")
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
