#!/usr/bin/env python3
"""A/B of two zipir builds on any slice of the corpus: shapes, sizes, codecs, presets, operations.

    python3 -I bench/lib/zab.py                        working tree against HEAD, every shape at 4 MiB
    python3 -I bench/lib/zab.py --codec zstd --preset dense --shape 'fastq*,bam'
    python3 -I bench/lib/zab.py --a 885ae1f --b HEAD --op decompress --size 64K
    python3 -I bench/lib/zab.py --time --codec gzip    matched timing on cycles, one pinned CPU

Builds (--a, default HEAD; --b, default wt): any revision bench/lib/builds.py takes. Selection:
--shape GLOB,... (shape ids), --family sequencing,ms,general,edge, --size 64K|4M|cut (default 4M),
--codec gzip,zlib,deflate,bgzf,zstd,lz4,snappy, --preset fast,even,dense (compression), --op compress,decompress.
Decompression reads the corpus's own encodings of the chosen size, every encoder the built tiers wrote
(at 64K and 4M, one per codec at its three lane levels; at the cut, every encoder of encoders.tsv), so both
builds decode the same bytes.

Quick (the default; seconds): each subject runs once per build under `perf stat`, which gives its
user-space instructions (the same count zebrac reads, to 0.0001%) and its output. Instructions do
not move with load, so subjects run several at a time (--jobs, default 4). Every output of B is
checked: a compressed file must decode to its input with the format's reference decoder, a
decompressed one must equal the plaintext. A's results come from the store when it holds them.

Time (--time; minutes): each subject's A and B commands, with their start-up twins on empty input,
run in matched zebrac rounds pinned to one CPU (--cpu, default 12), under the timing lock
measure.py takes. The change is B's median net cycles over A's, with twice its standard error from
the two cycle spreads (sd / sqrt(n)); a change inside that is reported as level.

Both modes add their results to the store (store.py), so a build measured once is never measured
again on the same input: quick rows are marked `quick`, timed rows `ab`.
"""

import argparse
import concurrent.futures as cf
import fcntl
import fnmatch
import hashlib
import json
import math
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from paths import DATA  # noqa: E402
import build as corpus  # noqa: E402
import builds  # noqa: E402
import store  # noqa: E402

ZEBRAC = "zebrac"
LOCK = "/var/tmp/zipir-measure.lock"
FORMATS = ("gzip", "zlib", "deflate", "bgzf", "zstd", "lz4", "snappy")
PRESETS = ("fast", "even", "dense")


def empty_input(op, fmt):
    """The start-up twin's input: an empty plaintext, or the format's compressed empty stream, made once by the
    format's reference encoder exactly as measure.py's twins are."""
    import measure
    return DATA / measure.empty_inputs()["plain" if op == "compress" else fmt]["path"]


# zipir's presets as the store keys them: the levels tools/peers.tsv gives its lanes, as measure.py does
LEVEL = {"fast": "1", "even": "5", "dense": "9"}
PRESET_OF = {v: k for k, v in LEVEL.items()}


def argv(binary, op, fmt, level, path):
    if op == "compress":
        return [str(binary), "compress", "--format", fmt, f"--{PRESET_OF.get(level, level)}", str(path)]
    return [str(binary), "decompress", "--format", "auto" if fmt == "bgzf" else fmt, str(path)]


class Subject:
    def __init__(self, op, fmt, level, shape, size, inp, plain, plain_bytes, encoder="", enc_level=""):
        self.op, self.fmt, self.level, self.shape, self.size = op, fmt, level, shape, size
        self.inp, self.plain, self.plain_bytes, self.encoder, self.enc_level = inp, plain, plain_bytes, encoder, enc_level

    @property
    def name(self):
        what = PRESET_OF.get(self.level, self.level) if self.op == "compress" else f"{self.encoder}-{self.enc_level}"
        return f"{self.op} {self.fmt} {what} {self.shape}/{self.size}"


def select(a):
    rows = corpus.read_tsv(DATA / "index.tsv") if hasattr(corpus, "read_tsv") else store_rows()
    shapes = [s for s in (a.shape or "*").split(",") if s]
    fams = set(a.family.split(",")) if a.family else None
    codecs = [c for c in (a.codec or ",".join(FORMATS)).split(",") if c]
    presets = [p for p in (a.preset or ",".join(PRESETS)).split(",") if p]
    ops = [o for o in (a.op or "compress,decompress").split(",") if o]
    bad = [c for c in codecs if c not in FORMATS] + [p for p in presets if p not in PRESETS] + [o for o in ops if o not in ("compress", "decompress")]
    if bad:
        raise SystemExit(f"unknown: {', '.join(bad)}")
    ok = lambda r: any(fnmatch.fnmatch(r["id"], g) for g in shapes) and (not fams or r["family"] in fams)
    plain = {}
    for r in rows:
        if not ok(r):
            continue
        if a.size == "cut" and r["kind"] == "plain" and "cut" in r["roles"].split(","):
            plain[r["id"]] = r
        elif r["kind"] == "view" and r["size"] == a.size:
            plain[r["id"]] = r
    subs = []
    for sid, p in sorted(plain.items()):
        if "compress" in ops:
            for fmt in codecs:
                for pre in presets:
                    subs.append(Subject("compress", fmt, LEVEL[pre], sid, a.size, p["path"], p["path"], int(p["bytes"])))
        if "decompress" in ops:
            for r in rows:
                # the shape cut's encodings carry the role `cut`; their size is the cut's own label (16M, all)
                at_size = "cut" in r["roles"].split(",") if a.size == "cut" else r["size"] == a.size
                if r["kind"] == "enc" and r["id"] == sid and r["format"] in codecs and at_size:
                    subs.append(Subject("decompress", r["format"], "-", sid, a.size, r["path"], p["path"], int(p["bytes"]),
                                        r["encoder"], r["level"]))
    if not subs:
        raise SystemExit("the selection holds no subject (is the size built? see build.py list)")
    return subs


def store_rows():
    lines = (DATA / "index.tsv").read_text().splitlines()
    head = lines[0].split("\t")
    return [dict(zip(head, l.split("\t"))) for l in lines[1:] if l]


# Quick: instructions, bytes and identity ---------------------------------------------------------


def perf_run(cmd, out_path):
    with open(out_path, "wb") as f:
        p = subprocess.run(["perf", "stat", "-x,", "-e", "instructions:u,cycles:u", "--", *cmd], stdout=f, stderr=subprocess.PIPE)
    counts = {}
    for line in p.stderr.decode(errors="replace").splitlines():
        parts = line.split(",")
        if len(parts) > 2 and parts[2].split(":")[0] in ("instructions", "cycles") and parts[0].replace(".", "").isdigit():
            counts[parts[2].split(":")[0]] = float(parts[0])
    return p.returncode, counts


def same_bytes(a, b):
    with open(a, "rb") as x, open(b, "rb") as y:
        while True:
            i, j = x.read(1 << 20), y.read(1 << 20)
            if i != j:
                return False
            if not i:
                return True


def quick_one(binary, s, scratch, check):
    out = scratch / hashlib.sha1(f"{binary}{s.name}".encode()).hexdigest()
    try:
        rc, c = perf_run(argv(binary, s.op, s.fmt, s.level, DATA / s.inp), out)
        ok, why = rc == 0 and "instructions" in c, "" if rc == 0 else f"exit {rc}"
        if ok and check:
            try:
                if s.op == "compress":
                    corpus.verify(s.fmt, out, DATA / s.plain)
                elif not same_bytes(out, DATA / s.plain):
                    ok, why = False, "decoded bytes differ from the plaintext"
            except Exception as e:  # noqa: BLE001 - a failed check is a result
                ok, why = False, str(e)[:160]
        return {"instr": c.get("instructions"), "cycles": c.get("cycles"), "out": out.stat().st_size, "ok": ok, "why": why}
    finally:
        out.unlink(missing_ok=True)


def twins(binary, subs, scratch):
    """Start-up instructions per (op, format, level) on empty input, subtracted from every subject."""
    keys = sorted({(s.op, s.fmt, s.level) for s in subs})
    out = {}
    for op, fmt, level in keys:
        path = empty_input(op, fmt)
        runs = [perf_run(argv(binary, op, fmt, level, path), scratch / "twin")[1].get("instructions") for _ in range(3)]
        (scratch / "twin").unlink(missing_ok=True)
        if not any(runs):
            raise SystemExit(f"start-up twin {op} {fmt} level {level} on {path.name}: perf stat gave no instruction count")
        out[(op, fmt, level)] = min(r for r in runs if r)
    return out


def quick(a, A, B, subs, db, hst):
    scratch = Path(tempfile.mkdtemp(prefix="zipir-zab.", dir="/var/tmp"))
    try:
        res = {}
        for key, binary, check in ((A[0], A[1], False), (B[0], B[1], True)):
            cached = {}
            for r in db.execute("""select fmt, op, level, input_sha, instr, out_bytes, twin_instr from sample
                                   where host = ? and fp = ? and instr is not null and out_bytes is not null order by id""", (hst, key)):
                cached[(r["fmt"], r["op"], r["level"], r["input_sha"])] = r
            todo, got = [], {}
            for s in subs:
                s.sha = store.sha(db, DATA / s.inp)
                hit = cached.get((s.fmt, s.op, s.level, s.sha))
                if hit and hit["twin_instr"] is not None and not (check and a.recheck):
                    got[s.name] = {"instr": hit["instr"], "out": hit["out_bytes"], "ok": True, "why": "", "twin": hit["twin_instr"], "cached": True}
                else:
                    todo.append(s)
            db.commit()
            if todo:
                tw = twins(binary, todo, scratch)
                t = time.monotonic()
                with cf.ThreadPoolExecutor(a.jobs) as ex:
                    futs = {ex.submit(quick_one, binary, s, scratch, check): s for s in todo}
                    for f in cf.as_completed(futs):
                        s = futs[f]
                        r = f.result()
                        r["twin"] = tw[(s.op, s.fmt, s.level)]
                        got[s.name] = r
                print(f"{key}: {len(todo)} subjects run in {time.monotonic() - t:.1f} s, {len(subs) - len(todo)} from the store",
                      file=sys.stderr)
                store.add(db, [row(hst, key, s, got[s.name], "quick") for s in todo if got[s.name]["ok"]])
            else:
                print(f"{key}: all {len(subs)} subjects from the store", file=sys.stderr)
            res[key] = got
        return res
    finally:
        for p in scratch.iterdir():
            p.unlink()
        scratch.rmdir()


def row(hst, key, s, r, part, extra=None):
    d = {"host": hst, "fp": key, "tool": f"zipir-{s.fmt}", "op": s.op, "level": s.level, "input_sha": s.sha, "input": s.inp,
         "fmt": s.fmt, "shape": s.shape, "size": s.size, "part": part, "plain_bytes": s.plain_bytes,
         "input_bytes": (DATA / s.inp).stat().st_size, "out_bytes": r.get("out"), "input_encoder": s.encoder,
         "input_level": s.enc_level, "n": 1, "instr": r.get("instr"), "cycles": r.get("cycles"), "twin_instr": r.get("twin"),
         "at": time.strftime("%Y%m%d-%H%M%S")}
    d.update(extra or {})
    return d


# Time: matched zebrac rounds on cycles -------------------------------------------------------------


def timed(a, A, B, subs, db, hst):
    lock = open(LOCK, "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        raise SystemExit(f"another timing run holds {LOCK}; timing runs go one after another")
    scratch = Path(tempfile.mkdtemp(prefix="zipir-zab.", dir="/var/tmp"))
    out = {A[0]: {}, B[0]: {}}
    rows = []
    try:
        t0 = time.monotonic()
        for i, s in enumerate(subs, 1):
            s.sha = store.sha(db, DATA / s.inp)
            empty = empty_input(s.op, s.fmt)
            cmds = [" ".join(argv(b, s.op, s.fmt, s.level, p)) for b in (A[1], B[1]) for p in (DATA / s.inp, empty)]
            js = scratch / "z.json"
            n = a.rounds
            subprocess.run(["taskset", "-c", str(a.cpu), ZEBRAC, "--color", "never", "-q", "-w", "1", "-i", str(n), "-a", str(n),
                            "-d", "1", f"--json={js}", "--", *cmds], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
            res = json.loads(js.read_text())["results"]
            js.unlink()
            for key, (x, tw) in ((A[0], res[0:2]), (B[0], res[2:4])):
                r = {"cycles": x["cpu_cycles"]["median"], "cycles_sd": x["cpu_cycles"]["std_dev"], "instr": x["instructions"]["median"],
                     "twin": tw["instructions"]["median"], "twin_cycles": tw["cpu_cycles"]["median"], "n": x["sample_count"],
                     "wall": x["wall_time"]["median"], "twin_wall": tw["wall_time"]["median"], "rss": x["peak_rss"]["median"]}
                out[key][s.name] = r
                rows.append(row(hst, key, s, r, "ab", {
                    "n": r["n"], "cycles": r["cycles"], "cycles_sd": r["cycles_sd"], "wall": r["wall"], "wall_q1": x["wall_time"]["q1"],
                    "wall_q3": x["wall_time"]["q3"], "wall_sd": x["wall_time"]["std_dev"], "rss": r["rss"], "twin_cycles": r["twin_cycles"],
                    "twin_wall": r["twin_wall"], "twin_rss": tw["peak_rss"]["median"], "cpu": a.cpu, "load": os.getloadavg()[0]}))
            if i % 25 == 0 or i == len(subs):
                print(f"[{i}/{len(subs)}] {time.monotonic() - t0:.0f} s", file=sys.stderr, flush=True)
        # output bytes come from the quick run's store rows when present; timing does not write outputs
        store.add(db, rows)
        return out
    finally:
        for p in scratch.iterdir():
            p.unlink()
        scratch.rmdir()
        lock.close()


# Report -----------------------------------------------------------------------------------------


def gmean(xs):
    xs = [x for x in xs if x and x > 0]
    return math.exp(sum(math.log(x) for x in xs) / len(xs)) if xs else None


def pct(x):
    return "-" if x is None else f"{100 * (x - 1):+.2f}%"


def report(a, A, B, subs, res, mode):
    ra, rb = res[A[0]], res[B[0]]
    bad = [(s, rb[s.name]["why"]) for s in subs if not rb[s.name].get("ok", True)]
    rows = []
    for s in subs:
        x, y = ra.get(s.name), rb.get(s.name)
        if not x or not y:
            continue
        if mode == "quick":
            ix, iy = (x["instr"] or 0) - (x.get("twin") or 0), (y["instr"] or 0) - (y.get("twin") or 0)
            speed = iy / ix if ix > 0 and iy > 0 else None
            se = 0.0
        else:
            cx, cy = x["cycles"] - x["twin_cycles"], y["cycles"] - y["twin_cycles"]
            speed = cy / cx if cx > 0 and cy > 0 else None
            se = math.hypot(x["cycles_sd"] / x["cycles"], y["cycles_sd"] / y["cycles"]) / math.sqrt(max(1, min(x["n"], y["n"])))
        size = (y["out"] / x["out"]) if s.op == "compress" and x.get("out") and y.get("out") else None
        rows.append((s, speed, se, size))
    metric = "instructions" if mode == "quick" else "cycles"
    print(f"\n{A[0]} -> {B[0]}: {metric} (net of start-up) and compressed size, B over A; {len(rows)} subjects")
    groups = {}
    for s, sp, se, sz in rows:
        groups.setdefault((s.op, s.fmt, PRESET_OF.get(s.level, s.level) if s.op == "compress" else "-"), []).append((s, sp, se, sz))
    print(f"{'op':10} {'codec':8} {'preset':6} {'n':>4} {metric:>12} {'size':>9}   largest {metric} change")
    for (op, fmt, lvl), g in sorted(groups.items()):
        sp = gmean([x[1] for x in g])
        sz = gmean([x[3] for x in g]) if op == "compress" else None
        worst = max(g, key=lambda x: abs(math.log(x[1])) if x[1] else 0)
        print(f"{op:10} {fmt:8} {lvl:6} {len(g):4} {pct(sp):>12} {pct(sz):>9}   {pct(worst[1])} {worst[0].shape}")
    if mode == "time":
        moved = [(s, sp, se) for s, sp, se, _ in rows if sp and abs(sp - 1) > max(0.01, 2 * se)]
        print(f"\nbeyond the noise (twice the standard error, at least 1%): {len(moved)} of {len(rows)}")
        for s, sp, se in sorted(moved, key=lambda x: -abs(math.log(x[1])))[:a.top]:
            print(f"  {pct(sp):>9} +-{100 * 2 * se:.1f}%  {s.name}")
    else:
        top = [x for x in sorted((x for x in rows if x[1]), key=lambda x: -abs(math.log(x[1])))[:a.top] if abs(x[1] - 1) > 0.0005]
        if not top:
            print(f"\nno subject's {metric} moved by more than 0.05%")
        else:
            print(f"\nlargest {metric} changes:")
            for s, sp, _, sz in top:
                print(f"  {pct(sp):>9}  size {pct(sz):>8}  {s.name}")
    if bad:
        print(f"\nFAILED identity on {len(bad)} subjects:")
        for s, why in bad[:20]:
            print(f"  {s.name}: {why}")
    return 1 if bad else 0


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0], formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--a", default="HEAD"), ap.add_argument("--b", default="wt")
    ap.add_argument("--shape"), ap.add_argument("--family"), ap.add_argument("--size", default="4M")
    ap.add_argument("--codec"), ap.add_argument("--preset"), ap.add_argument("--op")
    ap.add_argument("--time", action="store_true"), ap.add_argument("--rounds", type=int, default=5)
    ap.add_argument("--cpu", type=int, default=12), ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--top", type=int, default=12), ap.add_argument("--recheck", action="store_true", help="run B again even when stored")
    a = ap.parse_args()
    subs = select(a)
    A, B = builds.build(a.a), builds.build(a.b)
    db = store.connect()
    hst = store.host()
    for key, path, _ in (A, B):
        builds.register(db, key, path, _)
    if A[0] == B[0]:
        print(f"note: A and B are the same build ({A[0]})", file=sys.stderr)
    print(f"{len(subs)} subjects: {A[0]} (A) against {B[0]} (B)", file=sys.stderr)
    if a.time:
        res = timed(a, A, B, subs, db, hst)
        q = quick(a, A, B, subs, db, hst)  # sizes and identity, from the store when already checked
        for k in res:
            for name in res[k]:
                res[k][name]["out"] = q[k][name]["out"]
                res[k][name]["ok"], res[k][name]["why"] = q[k][name]["ok"], q[k][name]["why"]
        raise SystemExit(report(a, A, B, subs, res, "time"))
    raise SystemExit(report(a, A, B, subs, quick(a, A, B, subs, db, hst), "quick"))


if __name__ == "__main__":
    main()
