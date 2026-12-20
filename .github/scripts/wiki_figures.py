#!/usr/bin/env python3
"""Draws the wiki's figures as light and dark PNG pairs into wiki/assets/.

Each figure is a function of the theme, drawn with figkit from the wiki-build skill (FIGKIT names its folder;
default ~/.claude/skills/wiki-build/scripts), in the colours and font of assets/palette.json and assets/fonts/, and
rasterized by headless Firefox. The values are the ones the
pages show: the bytes of `zipir compress` on `zipir\\n`, the blocks and index of `seq 1 40000` as BGZF, the frame
of 300,000 random bytes as zstd, and the workspace sizes asserted in the source.

usage: wiki_figures.py [SVG_DIR]     (SVG_DIR defaults to a fresh folder under /var/tmp)
"""

import os
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, os.environ.get("FIGKIT", str(Path.home() / ".claude/skills/wiki-build/scripts")))
import json  # noqa: E402

import figkit  # noqa: E402
from figkit import Figure, build  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
HEADER, DATA, CHECK, INDEX = "header", "data", "check", "index"


def palette():
    """The project's palette, assets/palette.json: one colour set for every figure."""
    return json.loads((ROOT / "assets/palette.json").read_text())


def slots():
    """The first two categorical slots the palette leaves free (figure_roles) whose categorical_labels take small text
    inside in both modes: the first for headers, the second for checks. Slots with a role (zipir, peers, comparator)
    keep their meaning for results figures."""
    pal = palette()
    labels = pal["categorical_labels"]
    usable = [k for k, role in enumerate(pal["figure_roles"])
              if role == "free" and labels["light"][k]["text_inside"] and labels["dark"][k]["text_inside"]]
    return usable[0], usable[1]


def theme(name):
    """GitHub's page colours from figkit, so the figures sit on the wiki page; every mark colour, the label inside each
    categorical mark, and the text, grid and axis colours of the palette's figure block, from the palette."""
    pal = palette()
    p, labels, text = pal[name], pal["categorical_labels"][name], pal["figure"]["text"]
    header, check = slots()
    return GITHUB_THEME(name, header=p["categorical"][header], header_label=labels[header]["label"],
                        check=p["categorical"][check], check_label=labels[check]["label"], data=p["ramp"][0],
                        index=p["accent"], accent=p["accent"], accent_text=p["accent_text"],
                        ink=p[text["emphasis"]], ink2=p[text["labels"]], tick=p[text["ticks"]],
                        grid=p[pal["figure"]["grid"]["colour"]], axis=p[pal["figure"]["axis"]["colour"]],
                        leader=p[pal["figure"]["leader"]["colour"]])


def leader_width():
    return palette()["figure"]["leader"]["width"]


def text_size():
    return palette()["figure"]["text"]["size"]


def emphasis():
    return palette()["figure"]["text"]["emphasis_weight"]


def label(f, t, role):
    """The colour of text inside a mark of `role`: the palette's label for a categorical slot, else the ink that
    reads best on the fill."""
    return t.get(f"{role}_label") or f.ink_on(t[role])


GITHUB_THEME = figkit.theme
figkit.theme = theme


def font_style():
    """The palette's figure font, embedded from assets/fonts/ so the rasterizer draws it whether or not it is
    installed: the regular face at 400 and the medium face at 500."""
    import base64
    family = palette()["figure"]["text"]["font"]
    faces = []
    for weight, name in ((400, "Regular"), (500, "Medium")):
        data = base64.b64encode((ROOT / f"assets/fonts/JetBrainsMono-{name}.ttf").read_bytes()).decode()
        faces.append(f"@font-face {{ font-family: '{family}'; font-weight: {weight}; "
                     f"src: url(data:font/ttf;base64,{data}) format('truetype'); }}")
    return f"<style>{' '.join(faces)}</style>", family


STYLE, FAMILY = font_style()
figkit.FONT = figkit.MONO = f"'{FAMILY}', DejaVu Sans Mono, monospace"
FIGKIT_SVG = figkit.Figure.svg


def svg_with_font(self):
    self.defs["font"] = STYLE
    return FIGKIT_SVG(self)


figkit.Figure.svg = svg_with_font


def gzip_member(t):
    data = bytes.fromhex("1f8b08000000000000ffabca2cc82ce2020061 38bc5e06000000".replace(" ", ""))
    roles = [HEADER] * 10 + [DATA] * 8 + [CHECK] * 8
    f = Figure(t, width=740, height=270, xlim=(-0.6, 26.6), ylim=(-3.5, 3.2))
    for i, b in enumerate(data):
        fill = t[roles[i]]
        f.box(i + 0.05, i + 0.95, -0.55, 0.55, fill)
        f.text(i + 0.5, 0, f"{b:02x}", label(f, t, roles[i]), size=text_size(), anchor="middle", mono=True)
    for x0, x1, caption in ((0, 10, "header, 10 bytes"), (10, 18, "DEFLATE, 8 bytes"), (18, 22, "CRC-32"),
                          (22, 26, "ISIZE")):
        f.span(x0 + 0.05, x1 - 0.05, 1.45, caption, color=t["leader"], text_color=t["ink"])
    for k, (x0, x1, caption) in enumerate(((0, 2, "magic"), (2, 3, "CM 8"), (3, 4, "FLG"), (4, 8, "MTIME 0"),
                                         (8, 9, "XFL"), (9, 10, "OS 255"))):
        y = -1.25 if k % 2 == 0 else -1.95
        f.line((x0 + x1) / 2, -0.6, (x0 + x1) / 2, y + 0.12, t["leader"], leader_width())
        f.text((x0 + x1) / 2, y, caption, t["ink2"], size=text_size(), anchor="middle", baseline="top")
    f.text(20, -1.25, "0x5ebc3861", t["ink2"], size=text_size(), anchor="middle", baseline="top", mono=True)
    f.text(24, -1.25, "6 bytes", t["ink2"], size=text_size(), anchor="middle", baseline="top")
    f.text(14, -1.25, "the 6 bytes, coded", t["ink2"], size=text_size(), anchor="middle", baseline="top")
    f.text(-0.5, -3.0, "Both trailer fields are little-endian; ISIZE is the plain length modulo 2^32.", t["ink2"],
           size=text_size())
    return f


def bgzf_index(t):
    blocks = [(0, 28275, 0, 65280), (28275, 22325, 65280, 65280), (50600, 22302, 130560, 65280),
              (72902, 11287, 195840, 33054)]
    eof = (84189, 28)
    csize, usize = 84217, 228894
    span_c, span_u = 700 / csize, 700 / usize
    f = Figure(t, width=760, height=330, xlim=(-20, 720), ylim=(-4.1, 3.6))
    f.text(-20, 3.05, "numbers.txt.gz, compressed offsets (coffset)", t["ink"], size=text_size(), weight=emphasis())
    f.text(-20, -0.4, "numbers.txt, uncompressed offsets (uoffset)", t["ink"], size=text_size(), weight=emphasis())
    for k, (c, s, u, n) in enumerate(blocks):
        f.box(c * span_c + 1, (c + s) * span_c - 1, 1.6, 2.5, t[HEADER])
        f.text((c + s / 2) * span_c, 2.05, f"block {k}", label(f, t, HEADER), size=text_size(), anchor="middle")
        f.text(c * span_c + 2, 1.35, f"{c:,}", t["ink2"], size=text_size(), baseline="top", mono=True)
        f.box(u * span_u + 1, (u + n) * span_u - 1, -1.75, -0.85, t[DATA])
        f.text((u + n / 2) * span_u, -1.3, f"block {k}\n{n:,}", label(f, t, DATA), size=text_size(), anchor="middle")
        f.text(u * span_u + 2, -2.0, f"{u:,}", t["ink2"], size=text_size(), baseline="top", mono=True)
    f.box(eof[0] * span_c + 1, 700, 1.6, 2.5, t["muted"])
    f.text(705, 2.05, "EOF", t["ink2"], size=text_size())
    for k, (c, s, u, n) in enumerate(blocks[1:], 1):
        f.dot(c * span_c, 1.6, t[INDEX], r=5)
        f.dot(u * span_u, -0.85, t[INDEX], r=5)
    f.text(-20, 0.55, ".gzi: one (coffset, uoffset) pair, the dots, for each data block after the first", t["accent_text"],
           size=text_size())
    u = 100000
    k, (c, s, u0, n) = 1, blocks[1]
    f.vline(u * span_u, -3.45, -1.75)
    f.text(u * span_u + 6, -2.85, f"byte {u:,}: block 1 starts at uoffset {u0:,}, so uoffset {u - u0:,} in it",
           t["accent_text"], size=text_size())
    f.text(u * span_u + 6, -3.6, f"virtual offset = {c:,} << 16 | {u - u0:,} = {(c << 16) | (u - u0):,}",
           t["accent_text"], size=text_size(), mono=True)
    return f


def zstd_frame(t):
    parts = [("frame header", 6, HEADER, "6"), ("block 0", 3, HEADER, "3"), ("", 131072, DATA, "131,072 raw"),
             ("block 1", 3, HEADER, "3"), ("", 131072, DATA, "131,072 raw"), ("block 2", 3, HEADER, "3"),
             ("", 37856, DATA, "37,856 raw"), ("checksum", 4, CHECK, "4")]
    widths = {6: 52, 3: 34, 4: 52, 131072: 150, 37856: 92}
    f = Figure(t, width=760, height=250, xlim=(0, 760), ylim=(-3.8, 2.6))
    x, starts = 4, []
    for name, n, role, text in parts:
        w = widths[n]
        starts.append((x, w))
        f.box(x, x + w - 2, -0.5, 0.5, t[role])
        f.text(x + (w - 2) / 2, 0, text, label(f, t, role), size=text_size(), anchor="middle", mono=True)
        x += w
    for i, (name, n, role, text) in enumerate(parts):
        if not name:
            continue
        x0, w = starts[i]
        if name.startswith("block"):
            x1 = starts[i + 1][0] + starts[i + 1][1] - 2
            f.span(x0, x1, 0.95, name, color=t["leader"], text_color=t["ink2"], size=text_size())
        else:
            f.text(x0 + (w - 2) / 2, -0.75, name, t["ink2"], size=text_size(), anchor="middle", baseline="top")
    f.text(4, 2.15, "300,000 random bytes as one zstd frame at any preset: 300,019 bytes (widths not to scale)",
           t["ink"], size=text_size(), weight=emphasis())
    f.text(4, -1.95, "Data that does not compress is stored in raw blocks of at most 128 KiB, each behind a 3-byte "
           "header,", t["ink2"], size=text_size())
    f.text(4, -2.6, "so the frame grows by fixed bytes only:", t["ink2"], size=text_size())
    f.text(4, -3.35, "6 + 3 x 3 + 4 = 19 bytes over the input", t["accent_text"], size=text_size(), mono=True)
    return f


def workspaces(t):
    import math
    rows = [("zstd.Decompressor", 8_939_904), ("zstd.Compressor", 5_013_952), ("bgzf.Compressor", 657_552),
            ("gzip/zlib Compressor", 428_632), ("deflate.Compressor", 428_624), ("bgzf.BlockEncoder", 428_592),
            ("snappy.Compressor", 427_776), ("lz4.Compressor", 427_072), ("lz4/snappy BlockEncoder", 262_784),
            ("bgzf.Decompressor", 175_648), ("gzip.Decompressor", 175_296), ("zlib.Decompressor", 175_288),
            ("deflate.Decompressor", 175_280), ("lz4.Decompressor", 174_432), ("snappy.Decompressor", 146_240),
            ("bgzf.BlockDecoder", 76_516), ("zstd.SliceDecoder", 26_624),
            ("gzip/zlib/deflate SliceDecoder", 10_980)]
    lo, hi = 4.0, 7.0
    x0, x1 = 250, 700
    X = lambda v: x0 + (math.log10(v) - lo) / (hi - lo) * (x1 - x0)
    f = Figure(t, width=760, height=40 + 26 * len(rows) + 50, xlim=(0, 760), ylim=(-len(rows) - 1.6, 1.0))
    for d, caption in ((4, "10 KB"), (5, "100 KB"), (6, "1 MB"), (7, "10 MB")):
        f.line(X(10 ** d), 0.4, X(10 ** d), -len(rows) + 0.4, t["grid"], 1.0)
        f.text(X(10 ** d), -len(rows) - 0.15, caption, t["tick"], size=text_size(), anchor="middle", baseline="top")
    for i, (name, v) in enumerate(rows):
        y = -i
        f.box(x0, X(v), y - 0.32, y + 0.32, t[HEADER])
        f.text(x0 - 8, y, name, t["ink"], size=text_size(), anchor="end", mono=True)
        f.text(X(v) + 6, y, f"{v:,}", t["tick"], size=text_size(), mono=True)
    f.text(x0, -len(rows) - 1.15, "bytes, log scale", t["ink2"], size=text_size())
    return f


FIGURES = [("gzip-member", gzip_member), ("bgzf-index", bgzf_index), ("zstd-frame", zstd_frame),
           ("workspaces", workspaces)]

if __name__ == "__main__":
    svg_dir = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(tempfile.mkdtemp(prefix="zipir-wiki-svg.", dir="/var/tmp"))
    build(FIGURES, png_dir=ROOT / "wiki/assets", svg_dir=svg_dir)
    print(svg_dir)
