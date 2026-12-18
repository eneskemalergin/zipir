"""The zipir logo files: icon, README logos, section strips and the social card.

The icon is a 160 x 160 near-black tile with an amber border. On it stands a
zipper made of data cells. Below the slider its teeth interlock into one closed
chain between two tapes; above it the tapes part at 45 degrees and the teeth
hang loose, the last ones fading into scattered cells. The slider and its pull
are amber: the one signal colour. Below the zipper is a foot with the Z of the
Zig logo seated in it, as on the other Zig tools of the family.

The name is set in outlined JetBrains Mono Bold; its z is amber, so the name
carries the family's Zig signal. The dots of its two i's are square modules in
the same amber, and both have jumped off their letters to the same height:
zipir is the Turkish zıpır (lively, restless), spelled with dotless i's. On a light page the amber deepens to burnt amber, which keeps 3:1 contrast
on white.

The section strip is 480 x 28: teeth of data cells either side of the Zig Z,
closed near the centre and scattering into cells at the ends, with one amber
tooth each side.

Every shape is computed from the constants below, so rebuilding gives the
same files.

Usage:
  python brand.py --mono JETBRAINS_MONO --inter INTER [--address ADDR] [--sheet]
                  [--fonts ARCHIVE [--web-fonts INTER_ARCHIVE]] OUTDIR

JETBRAINS_MONO and INTER are the variable fonts (TTF or WOFF2). Needs
fontTools, brotli for WOFF2 input, and uharfbuzz. To make the PNG that a
repository's social preview takes, render social-preview.svg at 1280 x 640.
"""

from __future__ import annotations

import argparse
import io
import json
import sys
from pathlib import Path

NAME = "zipir"

# The palette: the Zenteomics Toolchain scheme, which every Zig tool of the family uses. Figures put zipir in the
# first categorical slot (the signal) and every peer in the second (the comparator). Written out as
# palette.json, which the dashboard, the bench report and the wiki figures read.
PALETTE = {
    "dark": {
        "surface": "#151515", "card": "#1c1b19", "raised": "#262420", "ink": "#f4eed7", "muted": "#a39b88",
        "subtle": "#b8b09b", "trace": "#8a8372", "ramp": ["#363432", "#60584e", "#938470", "#ccb597", "#ffe8c9"],
        "accent": "#f7a41d", "accent_hi": "#ffbc4a", "accent_text": "#f7a41d",
        "ok": "#39ced9", "warn": "#fad12f", "fail": "#ee3e76",
        "grid": "rgba(244, 238, 215, 0.07)", "line": "rgba(247, 164, 29, 0.11)", "line_strong": "rgba(247, 164, 29, 0.26)",
        "rule": "#6c6a61", "accent_soft": "rgba(247, 164, 29, 0.1)",
        "categorical": ["#f7a41d", "#aeaba2", "#738ac5", "#73cbfa", "#aeca8d", "#c3776d", "#199b97", "#db9bc9"],
        "sequential": ["#372f2a", "#544235", "#74553c", "#946a3e", "#b5803b", "#d49733", "#f2b121", "#ffcf6d",
                       "#ffefd1"],
        "diverging": ["#98d3ff", "#4db2ec", "#558cb2", "#51687b", "#484742", "#746350", "#a1805b", "#d09f64",
                      "#ffc073"],
    },
    "light": {
        "surface": "#f5f2ea", "card": "#fcfbf9", "raised": "#e4dfd2", "ink": "#151515", "muted": "#5a554c",
        "subtle": "#5a554c", "trace": "#4a453e", "ramp": ["#ddd9d6", "#bdb1a7", "#9c8876", "#755c44", "#473016"],
        "accent": "#b66c11", "accent_hi": "#c17d10", "accent_text": "#925300",
        "ok": "#267a67", "warn": "#954a04", "fail": "#740058",
        "grid": "rgba(21, 21, 21, 0.07)", "line": "rgba(146, 83, 0, 0.14)", "line_strong": "rgba(146, 83, 0, 0.3)",
        "rule": "#898884", "accent_soft": "rgba(146, 83, 0, 0.08)",
        "categorical": ["#b66c11", "#67635b", "#005486", "#9770a5", "#7f3c34", "#4a8b62", "#a45b79", "#788347"],
        "sequential": ["#e8e2d9", "#dac6ae", "#d1aa7d", "#c88c49", "#bf6d04", "#9b5b23", "#764a2c", "#533b2d",
                       "#332a27"],
        "diverging": ["#026689", "#078ab9", "#6facd0", "#b1cee1", "#f4f0eb", "#dec6b2", "#c59d79", "#aa7542",
                      "#8c5001"],
    },
}
# What each categorical slot means in a results figure: zipir, every peer, and the one comparator a codec is
# judged against. A figure that explains rather than reports takes only the free slots, so one colour never
# carries two meanings.
FIGURE_ROLES = ["zipir", "peers", "comparator", "free", "free", "free", "free", "free"]
TEXT_MIN, LARGE_TEXT_MIN = 4.5, 3.0  # WCAG 2 contrast for text, and for large text (24 px, or 18.7 px bold)
RULE_MIN = 3.0  # WCAG 2 non-text contrast: a 1 px line a reader must see, on the surface and on a card


def contrast(a: str, b: str) -> float:
    """WCAG 2 contrast ratio of two #rrggbb colours."""
    def lum(h: str) -> float:
        c = [int(h[i:i + 2], 16) / 255 for i in (1, 3, 5)]
        c = [v / 12.92 if v <= 0.04045 else ((v + 0.055) / 1.055) ** 2.4 for v in c]
        return 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]
    hi, lo = sorted((lum(a), lum(b)), reverse=True)
    return (hi + 0.05) / (lo + 0.05)


def labels(mode: str) -> list[dict]:
    """Per categorical slot: the label colour (white or the light ink) that reads best on it, its contrast,
    and whether small text may sit inside a mark of that colour. The palette keeps its slots at one
    lightness so no series outweighs another, so some slots carry no small text inside: label those beside
    the mark, in the surface's ink."""
    out = []
    for c in PALETTE[mode]["categorical"]:
        best = max(("#ffffff", PALETTE["light"]["ink"]), key=lambda t: contrast(c, t))
        ratio = contrast(c, best)
        out.append({"colour": c, "label": best, "contrast": round(ratio, 2),
                    "text_inside": ratio >= TEXT_MIN, "large_text_inside": ratio >= LARGE_TEXT_MIN})
    return out
FONTS = {"display": "Inter", "data": "JetBrains Mono"}
# How a results figure draws, the same in the dashboard, the bench report and the wiki: sizes in px at 1x.
# Every figure ranks its series the same way, zipir over the comparator over every other peer.
FIGURE = {
    "text": {"font": "JetBrains Mono", "size": 11, "ticks": "muted", "labels": "subtle", "emphasis": "ink",
             "emphasis_weight": 500},
    "series": {
        "zipir": {"slot": 0, "line": 2.5, "marker": 5, "marker_selected": 6.5, "opacity": 1},
        "comparator": {"slot": 2, "line": 2, "marker": 4.5, "opacity": 1},
        "peers": {"slot": 1, "line": 1.2, "marker": 3.2, "opacity": 0.75},
    },
    "marker_ring": {"colour": "surface", "width": 2},
    "grid": {"colour": "grid", "width": 1},
    "axis": {"colour": "rule", "width": 1},
    "leader": {"colour": "rule", "width": 1},
    "rules": [
        "Label series at their ends, in text colours; the legend sits under the figure and repeats what the marks mean.",
        "Speed, memory and input-size axes are logarithmic; compression ratio is linear.",
        "Light and dark are drawn separately from their own palettes, never one inverted into the other.",
        "Positions are signed, plus always meaning zipir ahead, with the word beside the number.",
    ],
}

DARK, LIGHT = PALETTE["dark"], PALETTE["light"]
INK = DARK["surface"]
CREAM = DARK["ink"]
AMBER = DARK["accent"]
BURNT = LIGHT["accent"]  # amber on a light page
ASH = DARK["ramp"][2]  # a fading tooth
STONE = DARK["ramp"][1]  # the tapes, and the last scattered cells
TAGLINE = DARK["subtle"]
TRACE = DARK["trace"]


def fmt(v: float) -> str:
    return f"{v:.2f}".rstrip("0").rstrip(".")


# ------------------------------------------------------------------ tile --

TILE = f'<rect x="3" y="3" width="154" height="154" rx="27" fill="{INK}" stroke="{AMBER}" stroke-width="3"/>'

# The Zig logomark's Z in its own 150 x 140 box (https://github.com/ziglang/logo, CC BY-SA 4.0).
Z_POLY = ('<polygon points="56,22 62,36 37,44"/><polygon points="56,22 111,22 111,44 37,44 56,32"/>'
          '<polygon points="116,95 97,117 90,104"/><polygon points="116,95 100,104 97,117 42,117 42,95"/>'
          '<polygon points="150,0 52,117 3,140 101,22"/>')


def zig(cx: float, cy: float, scale: float, fill: str) -> str:
    return (f'<g fill="{fill}" transform="translate({fmt(cx - 75 * scale)} {fmt(cy - 70 * scale)}) '
            f'scale({fmt(scale)})">{Z_POLY}</g>')


# The foot: two cream bars with the Z seated between them, cut at the lean of its diagonal.
FOOT = (
    f'<path d="M46.75 127.3H74.65L66.7 136.8H46.75A4.75 4.75 0 0 1 46.75 127.3Z" fill="{CREAM}"/>'
    f'<path d="M93.6 127.3H113.25A4.75 4.75 0 0 1 113.25 136.8H85.65Z" fill="{CREAM}"/>'
    + zig(80, 132.1, 0.1, AMBER)
)

# ------------------------------------------------------------------ mark --

CX = 80
TOOTH_W, TOOTH_H, TOOTH_R = 22, 5.9, 1.6  # a tooth; rows are TOOTH_PITCH apart
TOOTH_PITCH = 7.5
OVER = 7  # how far a closed tooth reaches past the centre line
CHAIN_TOP, CHAIN_BOT = 80, 120  # the closed chain below the slider
RAIL = TOOTH_W - OVER / 2 + 3  # the closed tapes, just outside the teeth
SHOULDER = 62  # where the tapes part
TAPE_W = 3
OPEN_PITCH = 9
# The open teeth from the slider up: colour, width, height. The last two fade.
OPEN = [(CREAM, 22, 5.9), (CREAM, 20, 5.9), (CREAM, 16, 5.9), (ASH, 10, 5.5), (STONE, 5, 4.5)]
SLIDER_W, SLIDER_H, SLIDER_CUT = 48, 18, 5  # the body; its sides narrow at 45 degrees below SLIDER_CUT
PULL_W, PULL_H, PULL_R = 13, 32, 5.5


def cell(x: float, y: float, w: float, h: float, r: float, fill: str) -> str:
    return f'<rect x="{fmt(x)}" y="{fmt(y)}" width="{fmt(w)}" height="{fmt(h)}" rx="{fmt(r)}" fill="{fill}"/>'


def mark() -> str:
    out = []
    # The closed chain: one tooth per row, alternating sides, each reaching OVER past the centre.
    y, k = CHAIN_BOT - TOOTH_PITCH, 0
    while y >= CHAIN_TOP - 1:
        x = CX - TOOTH_W + OVER / 2 if k % 2 == 0 else CX - OVER / 2
        out.append(cell(x, y, TOOTH_W, TOOTH_H, TOOTH_R, CREAM))
        y -= TOOTH_PITCH
        k += 1
    out.append(f'<path d="M{fmt(CX - RAIL)} {fmt(CHAIN_TOP - 2)}V{fmt(CHAIN_BOT)}M{fmt(CX + RAIL)} '
               f'{fmt(CHAIN_TOP - 2)}V{fmt(CHAIN_BOT)}" stroke="{STONE}" stroke-width="{TAPE_W}" '
               'stroke-linecap="round"/>')
    # The open part: each tape leaves the slider's shoulder at 45 degrees; a tooth hangs off its inner edge.
    tape0 = RAIL + 2
    last = SHOULDER
    for j, (fill, w, h) in enumerate(OPEN):
        yy = SHOULDER - OPEN_PITCH - j * OPEN_PITCH
        off = tape0 + (SHOULDER - 2 - yy)  # the tape at this height
        out.append(cell(CX - off + 1.5, yy - h / 2, w, h, TOOTH_R, fill))
        out.append(cell(CX + off - 1.5 - w, yy - h / 2, w, h, TOOTH_R, fill))
        if fill == CREAM:
            last = yy
    for side in (-1, 1):
        x1, y1 = CX + side * tape0, SHOULDER - 2
        run = (y1 - last) + 6
        out.append(f'<path d="M{fmt(x1)} {fmt(y1)}L{fmt(x1 + side * run)} {fmt(y1 - run)}" stroke="{STONE}" '
                   f'stroke-width="{TAPE_W}" stroke-linecap="round"/>')
    # The slider across the joint, and its pull hanging over the chain.
    top, half, cut = SHOULDER - 2, SLIDER_W / 2, SLIDER_CUT
    out.append(f'<path d="M{fmt(CX - half)} {fmt(top)}H{fmt(CX + half)}V{fmt(top + cut)}'
               f'L{fmt(CX + half - SLIDER_H + cut)} {fmt(top + SLIDER_H)}H{fmt(CX - half + SLIDER_H - cut)}'
               f'L{fmt(CX - half)} {fmt(top + cut)}Z" fill="{AMBER}"/>')
    py = top + SLIDER_H - 3
    out.append(f'<rect x="{fmt(CX - PULL_W / 2)}" y="{fmt(py)}" width="{PULL_W}" height="{PULL_H}" '
               f'rx="{PULL_R}" fill="{AMBER}" stroke="{INK}" stroke-width="2.5"/>')
    out.append(cell(CX - 2.6, py + PULL_H - 13, 5.2, 7.5, 2.4, INK))
    return "".join(out)


ICON_DESC = ("A zipper made of data cells on a dark tile. Below the amber slider and its pull the teeth interlock "
             "into one closed chain between two tapes; above it the tapes part at 45 degrees and the loose teeth "
             "fade into scattered cells. The zipper stands on a foot with the amber Z of the Zig logo seated in it.")

# ------------------------------------------------------------------ type --


class Face:
    """One weight of a variable font, shaped with HarfBuzz and drawn as SVG path data."""

    def __init__(self, path: str, wght: float):
        from fontTools.ttLib import TTFont
        from fontTools.varLib.instancer import instantiateVariableFont

        font = instantiateVariableFont(TTFont(path), {"wght": wght})
        font.flavor = None
        buf = io.BytesIO()
        font.save(buf)
        self.data = buf.getvalue()
        self.upem = font["head"].unitsPerEm
        self.cap = font["OS/2"].sCapHeight
        self.glyphs = font.getGlyphSet()
        self.order = font.getGlyphOrder()

    def shape(self, text: str):
        import uharfbuzz as hb

        buf = hb.Buffer()
        buf.add_str(text)
        buf.guess_segment_properties()
        hb.shape(hb.Font(hb.Face(self.data)), buf, {"kern": True, "liga": False, "calt": False})
        return [(self.order[i.codepoint], p.x_advance, p.x_offset) for i, p in zip(buf.glyph_infos, buf.glyph_positions)]

    def ink(self, text: str, track: float = 0.0):
        """Per glyph: (pen recording, x offset in font units); and the ink's left and right edges."""
        from fontTools.pens.boundsPen import BoundsPen
        from fontTools.pens.recordingPen import DecomposingRecordingPen

        items, x, lo, hi = [], 0.0, float("inf"), float("-inf")
        for name, adv, xo in self.shape(text):
            pen = DecomposingRecordingPen(self.glyphs)
            self.glyphs[name].draw(pen)
            bounds = BoundsPen(None)
            pen.replay(bounds)
            if bounds.bounds:
                lo, hi = min(lo, bounds.bounds[0] + x + xo), max(hi, bounds.bounds[2] + x + xo)
            items.append((pen, x + xo))
            x += adv + track * self.upem
        return items, lo, hi

    def set(self, text: str, size: float, x: float, base: float, fills, align: str = "left",
            track: float = 0.0, dots=None) -> tuple[str, float]:
        """Outline `text` at font size `size`. `fills` is one colour, or one per character.
        Alignment uses the ink's edges. Returns the SVG and the ink width.

        `dots` styles the dot of every i: a callable taking the i's index among the i's and the dot's
        bounds in font units (x0, y0, x1, y1), returning (fill, SVG path data in font units) for its
        replacement, or None to keep the font's dot in the letter's colour."""
        from fontTools.pens.boundsPen import BoundsPen
        from fontTools.pens.recordingPen import RecordingPen
        from fontTools.pens.svgPathPen import SVGPathPen
        from fontTools.pens.transformPen import TransformPen

        items, lo, hi = self.ink(text, track)
        s = size / self.upem
        width = (hi - lo) * s
        left = {"left": x, "center": x - width / 2}[align]
        fills = [fills] * len(items) if isinstance(fills, str) else fills
        paths: dict[str, SVGPathPen] = {}
        extra: list[str] = []
        nth_i = 0
        for ch, (pen, ox), fill in zip(text, items, fills):
            tx = (s, 0, 0, -s, left - lo * s + ox * s, base)
            out = paths.setdefault(fill, SVGPathPen(None, ntos=fmt))
            if ch != "i" or dots is None:
                pen.replay(TransformPen(out, tx))
                continue
            contours, cur = [], RecordingPen()
            for op, args in pen.value:
                getattr(cur, op)(*args)
                if op in ("closePath", "endPath"):
                    contours.append(cur)
                    cur = RecordingPen()
            def top(c):
                b = BoundsPen(None)
                c.replay(b)
                return b.bounds
            dot = max(contours, key=lambda c: top(c)[1])
            for c in contours:
                if c is not dot:
                    c.replay(TransformPen(out, tx))
            styled = dots(nth_i, top(dot))
            nth_i += 1
            if styled is None:
                dot.replay(TransformPen(out, tx))
                continue
            dfill, d = styled
            a, b_, c_, d_, e, f_ = tx
            extra.append(f'<path transform="matrix({fmt(a)} 0 0 {fmt(d_)} {fmt(e)} {fmt(f_)})" d="{d}" '
                         f'fill="{dfill}"/>')
        svg = "".join(f'<path d="{p.getCommands()}" fill="{fill}"/>' for fill, p in paths.items() if p.getCommands())
        return svg + "".join(extra), width

    def dot_top(self) -> float:
        """The top of an i's dot redrawn as a square module (its bottom plus its width), in font units."""
        tops = []
        self.set("i", self.upem, 0, 0, "#000", dots=lambda n, b: tops.append(b[1] + b[2] - b[0]) or None)
        return tops[0]

    def width(self, text: str, size: float, track: float = 0.0) -> float:
        _, lo, hi = self.ink(text, track)
        return (hi - lo) * size / self.upem


DOT_HOPS = (130, 130)  # how far each i's dot has jumped above where the font puts it, in font units; both alike
LOGO_H, LOGO_BASE = 210, 202  # the README logo: the name's baseline leaves the highest dot clear of the tile


def hopping_dots(signal: str):
    """The i dots as square modules in the signal colour, each lifted by its DOT_HOPS."""
    def dot(n: int, bounds) -> tuple[str, str]:
        x0, y0, x1, _ = bounds
        w, cx, y = x1 - x0, (x0 + x1) / 2, y0 + DOT_HOPS[n % len(DOT_HOPS)]
        return signal, f"M{fmt(cx - w / 2)} {fmt(y)}H{fmt(cx + w / 2)}V{fmt(y + w)}H{fmt(cx - w / 2)}Z"
    return dot


def wordmark(mono: Face, size: float, x: float, base: float, ink: str, signal: str, align: str = "left"):
    """'zipir' at font size `size`: the z and the hopping i dots in the signal colour."""
    return mono.set(NAME, size, x, base, [signal] + [ink] * (len(NAME) - 1), align=align, dots=hopping_dots(signal))


def name(mono: Face, cx: float, base: float, cap: float, ink: str, signal: str) -> str:
    """'zipir' with cap height `cap`, centred on cx."""
    return wordmark(mono, cap * mono.upem / mono.cap, cx, base, ink, signal, align="center")[0]


# ----------------------------------------------------------------- strip --

STRIP_W, STRIP_H = 480, 28
STRIP_TOOTH_W, STRIP_TOOTH_H, STRIP_PITCH = 4, 7, 6.5  # a tooth stands upright; teeth step along the chain
STRIP_OVER = 2.5  # how far a closed tooth reaches past the chain's centre line
STRIP_CLEAR = 22  # from the centre to the first tooth
STRIP_TEETH = 30  # teeth each side
STRIP_OPEN_FROM = 14  # from this tooth outward the two rows part, one more unit per tooth, and thin out
STRIP_LIT = 4  # the amber tooth each side, counted from the centre


def strip_body(ink: str, signal: str) -> str:
    mid = STRIP_H / 2
    quiet, lit = [], []
    for side in (-1, 1):
        for k in range(STRIP_TEETH):
            x = STRIP_W / 2 + side * (STRIP_CLEAR + k * STRIP_PITCH)
            x = x if side > 0 else x - STRIP_TOOTH_W
            part = max(0, k - STRIP_OPEN_FROM + 1)
            upper = k % 2 == 0
            if part and (k * 7 + (side > 0)) % 5 < min(4, part // 3):
                continue  # thinned out: the open ends scatter
            y = (mid - STRIP_TOOTH_H + STRIP_OVER / 2 - part) if upper else (mid - STRIP_OVER / 2 + part)
            h = STRIP_TOOTH_H if part < 6 else max(2.5, STRIP_TOOTH_H - (part - 5))
            (lit if k == STRIP_LIT else quiet).append(
                f'<rect x="{fmt(x)}" y="{fmt(y)}" width="{STRIP_TOOTH_W}" height="{fmt(h)}" rx="0.9"/>')
    return (f'<defs><linearGradient id="fade" x1="0" y1="0" x2="{STRIP_W}" y2="0" gradientUnits="userSpaceOnUse">'
            '<stop offset="0" stop-color="#fff" stop-opacity="0"/><stop offset=".3" stop-color="#fff"/>'
            '<stop offset=".7" stop-color="#fff"/><stop offset="1" stop-color="#fff" stop-opacity="0"/>'
            f'</linearGradient><mask id="ends"><rect width="{STRIP_W}" height="{STRIP_H}" fill="url(#fade)"/></mask></defs>'
            f'<g mask="url(#ends)"><g fill="{ink}">{"".join(quiet)}</g><g fill="{signal}">{"".join(lit)}</g></g>'
            + zig(STRIP_W / 2, STRIP_H / 2, 0.17, signal))


STRIP_DESC = ("Teeth of data cells either side of the Z of the Zig logo, closed near the centre and scattering "
              "into cells at the ends; the same tooth each side is amber.")

# ------------------------------------------------------------------ card --

CARD_W, CARD_H, CARD_M = 1280, 640, 64
CARD_LABEL = "ZIG LIBRARY FOR STREAMING COMPRESSION"
CARD_SENTENCE = "Streaming compression for Zig in fixed memory: gzip, zlib, BGZF, zstd, LZ4 and Snappy."
CARD_FACTS = ["gzip", "zlib", "DEFLATE", "BGZF", "zstd", "LZ4", "Snappy"]


def wrap(face: Face, text: str, size: float, width: float) -> list[str]:
    lines, cur = [], ""
    for word in text.split():
        trial = f"{cur} {word}".strip()
        if cur and face.width(trial, size) > width:
            lines.append(cur)
            cur = word
        else:
            cur = trial
    return lines + [cur]


def card(mono: Face, mono_r: Face, inter: Face, inter_label: Face, address: str | None) -> str:
    s = 2.4  # the icon, raised so the strip has room below it
    ix, iy = CARD_M + 8, (CARD_H - 160 * s) / 2 - 32
    icon = f'<g transform="translate({fmt(ix)} {fmt(iy)}) scale({s})">{TILE}{mark()}{FOOT}</g>'
    x0, right = ix + 160 * s + 72, CARD_W - CARD_M
    tw = right - x0
    rec, y = [], 0.0
    rec.append(inter_label.set(CARD_LABEL, 20, x0, y + 15, TAGLINE, track=0.18)[0])
    size = min(108, tw / (len(NAME) * 0.6))
    cap = size * mono.cap / mono.upem
    hop = (mono.dot_top() + max(DOT_HOPS)) * size / mono.upem - cap  # the highest jumped dot, above the cap
    y += 15 + 26 + hop + cap
    rec.append(wordmark(mono, size, x0, y, CREAM, AMBER)[0])
    lines = wrap(inter, CARD_SENTENCE, 30, tw)
    if len(lines) > 2:
        raise SystemExit(f"the card sentence takes {len(lines)} lines; it must fit in two")
    y += 22 + 0.25 * cap  # room for the p below the baseline
    for line in lines:
        y += 40
        rec.append(inter.set(line, 30, x0, y, CREAM)[0])
    y += 30
    fx, fh, fs, pad = x0, 46, 21, 14
    for fact in CARD_FACTS:
        fw = mono_r.width(fact, fs) + 2 * pad
        rec.append(f'<rect x="{fmt(fx)}" y="{fmt(y)}" width="{fmt(fw)}" height="{fh}" rx="6" fill="none" '
                   f'stroke="{CREAM}" stroke-width="2.2"/>')
        base = y + fh / 2 + fs * mono_r.cap / mono_r.upem / 2
        rec.append(mono_r.set(fact, fs, fx + pad, base, CREAM)[0])
        fx += fw + 12
    y += fh
    if address:
        y += 42
        rec.append(mono_r.set(address, 22, x0, y, TRACE)[0])
    height = y + 6
    dy = iy + 80 * s - height / 2
    rule = (f'<path d="M{fmt(x0 - 36)} {fmt(dy - 4)}V{fmt(dy + height)}" stroke="{TRACE}" stroke-width="2" '
            'stroke-linecap="round"/>')
    record = f'<g transform="translate(0 {fmt(dy)})">{"".join(rec)}</g>'
    strip = (f'<g transform="translate({fmt((CARD_W - 2 * STRIP_W) / 2)} {fmt(CARD_H - CARD_M - 2 * STRIP_H)}) '
             f'scale(2)">{strip_body(CREAM, AMBER)}</g>')
    desc = (f"The zipir icon beside the name zipir, its z and its jumping i dots amber; the sentence: {CARD_SENTENCE} The formats "
            f"{', '.join(CARD_FACTS)}, and the zipir section strip along the foot.")
    return svg_doc(CARD_W, CARD_H, f'<rect width="{CARD_W}" height="{CARD_H}" fill="{INK}"/>'
                   + icon + rule + record + strip, desc)


# -------------------------------------------------------------- wordmark --


def wordmark_file(mono: Face) -> str:
    """The name alone, outlined, for a page's top bar: cream with an amber z and dots, each part also classed
    "ink" or "signal" so a page that switches themes recolours it from its own colours."""
    size = 100
    lift = (mono.dot_top() + max(DOT_HOPS)) * size / mono.upem  # the highest jumped dot, above the baseline
    width = mono.width(NAME, size)
    base = lift + 2
    svg, _ = wordmark(mono, size, 0, base, CREAM, AMBER)
    svg = svg.replace(f'fill="{CREAM}"', f'fill="{CREAM}" class="ink"').replace(f'fill="{AMBER}"', f'fill="{AMBER}" class="signal"')
    depth = 0.25 * size  # room for the p below the baseline
    h = base + depth
    return svg_doc(int(round(width)) + 1, int(round(h)), svg,
                   "The name zipir: its z and the two dots that have jumped off its i's in amber.")


# ----------------------------------------------------------------- sheet --

SHEET_W, SHEET_M = 1600, 64


def sheet(mono: Face, mono_r: Face, inter: Face, inter_label: Face) -> str:
    """One page of the rules: logos, sizes, the name, the strip, the palette, the figure palettes, the type."""
    d, l = PALETTE["dark"], PALETTE["light"]
    out, y = [], SHEET_M

    def label(text: str, yy: float) -> None:
        out.append(inter_label.set(text, 15, SHEET_M, yy, AMBER, track=0.2)[0])

    def note(text: str, x: float, yy: float, fill: str = TAGLINE, size: float = 15) -> None:
        out.append(inter.set(text, size, x, yy, fill)[0])

    def panel(x: float, yy: float, w: float, h: float, fill: str) -> None:
        out.append(f'<rect x="{fmt(x)}" y="{fmt(yy)}" width="{fmt(w)}" height="{fmt(h)}" rx="14" fill="{fill}"/>')

    half = (SHEET_W - 2 * SHEET_M - 32) / 2
    xr = SHEET_M + half + 32
    # logos
    label("LOGO", y)
    y += 24
    logo_h = LOGO_H * 1.5 + 18 + 54  # the logo at 1.5 times, its top margin, and room for the caption
    panel(SHEET_M, y, half, logo_h, d["surface"])
    panel(xr, y, half, logo_h, l["surface"])
    body = TILE + mark() + FOOT
    for x0, ink, sig in ((SHEET_M, CREAM, AMBER), (xr, INK, BURNT)):
        out.append(f'<g transform="translate({fmt(x0 + half / 2 - 120)} {fmt(y + 18)}) scale(1.5)">{body}'
                   f'{name(mono, 80, LOGO_BASE, 26, ink, sig)}</g>')
    note("Dark surface", SHEET_M + 20, y + logo_h - 18)
    note("Light surface: the tile stays dark; the name's amber deepens", xr + 20, y + logo_h - 18, l["muted"])
    y += logo_h + 56
    # icon sizes and the name
    label("ICON AND NAME", y)
    y += 24
    panel(SHEET_M, y, SHEET_W - 2 * SHEET_M, 230, d["surface"])
    x = SHEET_M + 40
    for size in (128, 64, 32, 16):
        out.append(f'<g transform="translate({fmt(x)} {fmt(y + 40)}) scale({fmt(size / 160)})">{body}</g>')
        note(f"{size}", x, y + 200)
        x += size + 40
    out.append(wordmark(mono, 110, x + 60, y + 150, CREAM, AMBER)[0])
    note("JetBrains Mono Bold, outlined. The z and the i dots carry the signal; the dots have jumped off", x + 60, y + 190)
    note("their letters: zipir is the Turkish zıpır (lively), spelled with dotless i's.", x + 60, y + 212)
    y += 230 + 56
    # strip
    label("SECTION STRIP", y)
    y += 24
    panel(SHEET_M, y, half, 90, d["surface"])
    panel(xr, y, half, 90, l["surface"])
    for x0, ink, sig in ((SHEET_M, CREAM, AMBER), (xr, INK, BURNT)):
        out.append(f'<g transform="translate({fmt(x0 + (half - STRIP_W * 1.4) / 2)} {fmt(y + 25)}) scale(1.4)">'
                   f'{strip_body(ink, sig)}</g>')
    y += 90 + 56
    # palette
    label("PALETTE", y)
    y += 24
    for x0, pal, title in ((SHEET_M, d, "dark"), (xr, l, "light")):
        panel(x0, y, half, 300, pal["surface"])
        sw = [("surface", pal["surface"]), ("raised", pal["raised"]), ("ink", pal["ink"]), ("muted", pal["muted"]),
              ("trace", pal["trace"]), ("accent", pal["accent"]), ("accent text", pal["accent_text"])]
        for k, (nm, c) in enumerate(sw):
            cx = x0 + 24 + k * 98
            out.append(f'<rect x="{fmt(cx)}" y="{fmt(y + 24)}" width="84" height="56" rx="8" fill="{c}" '
                       f'stroke="{pal["trace"]}" stroke-opacity=".5"/>')
            out.append(inter.set(nm, 13, cx, y + 100, pal["ink"])[0])
            out.append(mono_r.set(c, 12, cx, y + 118, pal["muted"])[0])
        for k, c in enumerate(pal["ramp"]):
            out.append(f'<rect x="{fmt(x0 + 24 + k * 56)}" y="{fmt(y + 150)}" width="48" height="32" rx="6" fill="{c}"/>')
        out.append(inter.set("field ramp", 13, x0 + 24, y + 200, pal["muted"])[0])
        for k, st in enumerate(("ok", "warn", "fail")):
            bx = x0 + 330 + k * 96
            out.append(f'<rect x="{fmt(bx)}" y="{fmt(y + 150)}" width="84" height="32" rx="6" fill="none" '
                       f'stroke="{pal["trace"]}"/><circle cx="{fmt(bx + 16)}" cy="{fmt(y + 166)}" r="5" fill="{pal[st]}"/>')
            out.append(mono_r.set(st, 13, bx + 30, y + 171, pal["ink"])[0])
        out.append(inter.set("status, always with its word", 13, x0 + 330, y + 200, pal["muted"])[0])
        out.append(inter.set(f"Toolchain, {title} surface", 13, x0 + 24, y + 280, pal["muted"])[0])
    y += 300 + 56
    # figures
    label("FIGURES", y)
    y += 24
    for x0, pal in ((SHEET_M, d), (xr, l)):
        panel(x0, y, half, 330, pal["surface"])
        for k, (role, c) in enumerate(zip(FIGURE_ROLES, pal["categorical"])):
            cx, cy = x0 + 24 + (k % 4) * 168, y + 24 + (k // 4) * 52
            out.append(f'<rect x="{fmt(cx)}" y="{fmt(cy)}" width="28" height="28" rx="5" fill="{c}"/>')
            out.append(inter.set(role, 14, cx + 38, cy + 13, pal["ink"])[0])
            out.append(mono_r.set(c, 12, cx + 38, cy + 28, pal["muted"])[0])
        for k, c in enumerate(pal["sequential"]):
            out.append(f'<rect x="{fmt(x0 + 24 + k * 36)}" y="{fmt(y + 150)}" width="32" height="40" fill="{c}"/>')
        out.append(inter.set("sequential: one quantity", 13, x0 + 24, y + 210, pal["muted"])[0])
        for k, c in enumerate(pal["diverging"]):
            out.append(f'<rect x="{fmt(x0 + 380 + k * 36)}" y="{fmt(y + 150)}" width="32" height="40" fill="{c}"/>')
        out.append(inter.set("diverging: above and below zero", 13, x0 + 380, y + 210, pal["muted"])[0])
        out.append(inter.set("Slot 1 is zipir, slot 2 every peer, slot 3 the comparator; slots 4 to 8 are free for", 13,
                             x0 + 24, y + 270, pal["muted"])[0])
        out.append(inter.set("figures that explain. A figure never colours a peer amber.", 13, x0 + 24, y + 290, pal["muted"])[0])
    y += 330 + 56
    # type
    label("TYPE", y)
    y += 24
    panel(SHEET_M, y, SHEET_W - 2 * SHEET_M, 170, d["surface"])
    out.append(inter.set("Inter: headings, labels, prose", 34, SHEET_M + 28, y + 60, CREAM)[0])
    out.append(inter_label.set("TAGLINES AND SECTION LABELS, SEMIBOLD, TRACKED", 15, SHEET_M + 28, y + 96, TAGLINE,
                               track=0.2)[0])
    out.append(mono_r.set("JetBrains Mono: data, code, numbers   1.24x   48 213 frames   0.4% smaller", 22,
                          SHEET_M + 28, y + 140, CREAM)[0])
    y += 170 + SHEET_M
    desc = ("The zipir brand sheet: the logo on dark and light surfaces, the icon at four sizes and the name, the "
            "section strip, the palette with its field ramp and status colours, the figure palettes, and the type.")
    return svg_doc(SHEET_W, int(y), f'<rect width="{SHEET_W}" height="{int(y)}" fill="{d["raised"]}"/>' + "".join(out),
                   desc)


# ----------------------------------------------------------------- fonts --

# The figure font, built from JetBrains Mono's official release (https://github.com/JetBrains/JetBrainsMono,
# release v2.304, SIL Open Font License 1.1, no reserved font name): the two weights figures use, as static
# fonts cut to the characters figures need. The archive and the font inside it are pinned.
FONT_ARCHIVE = "JetBrainsMono-2.304.zip"
FONT_URL = "https://github.com/JetBrains/JetBrainsMono/releases/download/v2.304/JetBrainsMono-2.304.zip"
FONT_ARCHIVE_SHA256 = "6f6376c6ed2960ea8a963cd7387ec9d76e3f629125bc33d1fdcd7eb7012f7bbf"
FONT_MEMBER = "fonts/variable/JetBrainsMono[wght].ttf"
FONT_MEMBER_SHA256 = "662a196d58f1183bf2d77428b6d5283fe3f45161ab021bea4036bc98e5cac016"
FONT_WEIGHTS = {"Regular": 400, "Medium": 500}  # the figure block's text and emphasis weights
FONT_CHARS = ([*range(0x20, 0x7F), *range(0xA0, 0x100), *range(0x2010, 0x2028), 0x2030, 0x2032, 0x2033,
               *range(0x2190, 0x2194), 0x2212, 0x2248, 0x2264, 0x2265, 0x2009, 0x202F])
# The page font, built from Inter's official release (https://github.com/rsms/inter, release v4.1, SIL Open
# Font License 1.1). With JetBrains Mono it is embedded in the benchmark dashboard as variable WOFF2 cut to the
# same characters, every weight kept.
INTER_ARCHIVE = "Inter-4.1.zip"
INTER_URL = "https://github.com/rsms/inter/releases/download/v4.1/Inter-4.1.zip"
INTER_ARCHIVE_SHA256 = "9883fdd4a49d4fb66bd8177ba6625ef9a64aa45899767dde3d36aa425756b11e"
INTER_MEMBER = "InterVariable.ttf"
INTER_MEMBER_SHA256 = "4989b125924991b90d05b2d16e0e388c48f7d5bb8b30539bbf9c755278d0ccaf"
# The dashboard's fonts keep fontTools' default layout features and the ones its page sets: Inter's
# alternate digits and letters, JetBrains Mono's slashed zero.
WEB_FEATURES = ["cv11", "ss01", "zero"]


def pinned(archive: Path, name: str, sha: str, member: str, member_sha: str, licence: str) -> tuple[bytes, bytes]:
    """A font and its licence from a release archive, each checked against its pinned SHA-256."""
    import hashlib
    import zipfile

    data = archive.read_bytes()
    if hashlib.sha256(data).hexdigest() != sha:
        raise SystemExit(f"{archive}: not the pinned {name} (SHA-256 differs)")
    with zipfile.ZipFile(io.BytesIO(data)) as z:
        font, text = z.read(member), z.read(licence)
    if hashlib.sha256(font).hexdigest() != member_sha:
        raise SystemExit(f"{member}: not the pinned font (SHA-256 differs)")
    return font, text


def cut(font, flavor: str | None = None, features: list[str] | None = None) -> bytes:
    """`font` cut to FONT_CHARS with every name kept, and every layout feature or the default ones and
    `features`; saved without the build's date."""
    from fontTools import subset

    opts = subset.Options()
    opts.name_IDs, opts.name_languages, opts.notdef_outline = ["*"], ["*"], True
    opts.layout_features = ["*"] if features is None else opts.layout_features + features
    opts.flavor = flavor
    sub = subset.Subsetter(opts)
    sub.populate(unicodes=FONT_CHARS)
    sub.subset(font)
    font["head"].modified = font["head"].created  # the build's date never enters the file
    font.recalcTimestamp = False  # nor does saving set it to now
    font.flavor = flavor
    buf = io.BytesIO()
    font.save(buf, reorderTables=True)
    return buf.getvalue()


def write(outdir: Path, out: dict) -> None:
    for name, blob in out.items():
        (outdir / name).parent.mkdir(parents=True, exist_ok=True)
        (outdir / name).write_bytes(blob)
        print(outdir / name, f"{len(blob) / 1024:.1f} KB")


def web_fonts(mono_archive: Path, inter_archive: Path, outdir: Path) -> dict:
    """The dashboard's fonts: JetBrains Mono and Inter as variable WOFF2, and Inter's licence."""
    from fontTools.ttLib import TTFont

    mono, _ = pinned(mono_archive, FONT_ARCHIVE, FONT_ARCHIVE_SHA256, FONT_MEMBER, FONT_MEMBER_SHA256, "OFL.txt")
    inter, licence = pinned(inter_archive, INTER_ARCHIVE, INTER_ARCHIVE_SHA256, INTER_MEMBER, INTER_MEMBER_SHA256,
                            "LICENSE.txt")
    out = {"fonts/JetBrainsMono-latin.woff2": cut(TTFont(io.BytesIO(mono)), "woff2", WEB_FEATURES),
           "fonts/Inter-latin.woff2": cut(TTFont(io.BytesIO(inter)), "woff2", WEB_FEATURES),
           "fonts/OFL-Inter.txt": licence}
    write(outdir, out)
    return out


def fonts(archive: Path, outdir: Path) -> dict:
    """The figure font files from the pinned release archive: one static TTF per weight, and the licence."""
    from fontTools.ttLib import TTFont
    from fontTools.varLib.instancer import instantiateVariableFont

    var, licence = pinned(archive, FONT_ARCHIVE, FONT_ARCHIVE_SHA256, FONT_MEMBER, FONT_MEMBER_SHA256, "OFL.txt")
    out = {}
    for style, wght in FONT_WEIGHTS.items():
        font = instantiateVariableFont(TTFont(io.BytesIO(var)), {"wght": wght}, updateFontNames=True)
        out[f"fonts/JetBrainsMono-{style}.ttf"] = cut(font)
    out["fonts/OFL.txt"] = licence
    write(outdir, out)
    return out


# ----------------------------------------------------------------- files --


def svg_doc(w: int, h: int, body: str, desc: str) -> str:
    return (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}" width="{w}" height="{h}" role="img" '
            f'aria-labelledby="title description">\n  <title id="title">zipir</title>\n'
            f'  <desc id="description">{desc}</desc>\n  {body}\n</svg>\n')


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--mono", required=True, help="JetBrains Mono variable font")
    ap.add_argument("--inter", required=True, help="Inter variable font")
    ap.add_argument("--address", help="repository address for the social card")
    ap.add_argument("--sheet", action="store_true", help="also write brand-sheet.svg, the page of the rules")
    ap.add_argument("--fonts", type=Path, metavar="ARCHIVE", help=f"also write fonts/ from the pinned {FONT_ARCHIVE}")
    ap.add_argument("--web-fonts", type=Path, metavar="INTER_ARCHIVE",
                    help=f"with --fonts, also write the dashboard's WOFF2 fonts, Inter from the pinned {INTER_ARCHIVE}")
    ap.add_argument("outdir", type=Path)
    a = ap.parse_args()
    mono, mono_r = Face(a.mono, 700), Face(a.mono, 400)
    inter, inter_label = Face(a.inter, 400), Face(a.inter, 600)
    body = TILE + mark() + FOOT
    named = " Below it the name zipir, its z and the two dots that have jumped off its i's in amber."
    files = {
        "zipir-icon.svg": svg_doc(160, 160, body, ICON_DESC),
        "logo-readme-dark.svg": svg_doc(160, LOGO_H, body + name(mono, 80, LOGO_BASE, 26, CREAM, AMBER), ICON_DESC + named),
        "logo-readme-light.svg": svg_doc(160, LOGO_H, body + name(mono, 80, LOGO_BASE, 26, INK, BURNT), ICON_DESC + named),
        "footer-dark.svg": svg_doc(STRIP_W, STRIP_H, strip_body(CREAM, AMBER), STRIP_DESC),
        "footer-light.svg": svg_doc(STRIP_W, STRIP_H, strip_body(INK, BURNT), STRIP_DESC),
        "social-preview.svg": card(mono, mono_r, inter, inter_label, a.address),
    }
    files["wordmark.svg"] = wordmark_file(mono)
    if a.sheet:
        files["brand-sheet.svg"] = sheet(mono, mono_r, inter, inter_label)
    if a.web_fonts and not a.fonts:
        raise SystemExit("--web-fonts needs --fonts, the JetBrains Mono archive")
    if a.fonts:
        fonts(a.fonts, a.outdir)
    if a.web_fonts:
        web_fonts(a.fonts, a.web_fonts, a.outdir)
    for mode, c in PALETTE.items():
        for ground in ("surface", "card"):
            if contrast(c["rule"], c[ground]) < RULE_MIN:
                sys.exit(f"{mode} rule {c['rule']} is below {RULE_MIN}:1 on {ground}")
    files["palette.json"] = json.dumps({
        "source": "Zenteomics Toolchain scheme", "figure_roles": FIGURE_ROLES, "fonts": FONTS, "figure": FIGURE,
        "text_rule": ("Text on the surface uses ink, muted or subtle, never a series colour. A label goes beside its "
                      "mark in ink; inside a mark only where categorical_labels says text_inside (4.5:1), or for "
                      "large text where large_text_inside (3:1)."),
        "line_rule": ("A line a reader must see (an axis, a span, a leader from a label to its mark) uses rule, "
                      "3:1 or more on the surface and on a card. grid, line and line_strong are below 3:1 on "
                      "purpose: grid for gridlines, line and line_strong for borders and dividers of the page."),
        **PALETTE,
        "categorical_labels": {mode: labels(mode) for mode in PALETTE},
    }, indent=2) + "\n"
    a.outdir.mkdir(parents=True, exist_ok=True)
    for fname, text in files.items():
        (a.outdir / fname).write_text(text)
        print(a.outdir / fname, f"{len(text.encode()) / 1024:.1f} KB")


if __name__ == "__main__":
    main()
