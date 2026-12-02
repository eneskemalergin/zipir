#!/usr/bin/env python3
"""The measurement store: every subject ever measured, kept so that nothing is measured twice.

    python3 -I bench/lib/store.py import RUN...     add the subjects of RUN folders under the data directory's results/
    python3 -I bench/lib/store.py summary           what the store holds, per build

A subject is one command on one input: a tool binary, a format, an operation, a level and an input
file. Its key is what decides the result: the host, the binary's content hash, the format (one zipir
binary serves every format), the operation, the level and the input's content hash. A peer's subject is measured once and read back for every later zipir
build; a changed binary or input has a new hash, so it is measured again.

Speed across runs is compared in CPU cycles, never in wall time. The same peer binaries on the same
inputs, measured hours apart under different load, moved by a median of 0.4% and a 90th percentile
of 2% in cycles, against 1% and 58% in wall time; instructions moved by 0.00% and 0.12% at the 99th
percentile. Wall time is kept for comparisons inside one batch only.

store.sqlite (in the data directory, paths.DATA) has three tables:
    file_hash  content hashes of files, keyed by path, size and mtime, so a file is read once
    build      every binary measured: tool, kind (peer, zipir), version, commit, diff, content hash
    sample     one row per measured subject: its key, its zebrac summaries (cycles, instructions,
               wall time, peak RSS), its start-up twin's, the output bytes and where it ran
"""

import csv
import hashlib
import json
import os
import platform
import re
import sqlite3
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from paths import DATA, ROOT  # noqa: E402

DB = DATA / "store.sqlite"

SCHEMA = """
create table if not exists file_hash (path text primary key, size integer, mtime_ns integer, sha text);
create table if not exists build (
    fp text primary key, tool text, kind text, version text, rev text, diff text, sha text, path text, made text);
create table if not exists sample (
    id integer primary key, host text, fp text, tool text, op text, level text, input_sha text,
    input text, fmt text, shape text, size text, part text, plain_bytes integer, input_bytes integer,
    out_bytes integer, input_encoder text, input_level text, n integer,
    cycles real, cycles_sd real, instr real, wall real, wall_q1 real, wall_q3 real, wall_sd real, rss real,
    twin_cycles real, twin_wall real, twin_instr real, twin_rss real,
    run text, batch text, cpu integer, load real, at text);
drop index if exists sample_key;
create index if not exists sample_key6 on sample(host, fp, fmt, op, level, input_sha);
create index if not exists sample_fp on sample(fp);
"""
COLS = ("host", "fp", "tool", "op", "level", "input_sha", "input", "fmt", "shape", "size", "part", "plain_bytes",
        "input_bytes", "out_bytes", "input_encoder", "input_level", "n", "cycles", "cycles_sd", "instr", "wall", "wall_q1",
        "wall_q3", "wall_sd", "rss", "twin_cycles", "twin_wall", "twin_instr", "twin_rss", "run", "batch", "cpu", "load", "at")


def connect(path=DB, readonly=False):
    if readonly and not Path(path).exists():
        # a data directory that has measured nothing yet: an empty store, so a plan prices from its constants
        db = sqlite3.connect(":memory:")
        db.row_factory = sqlite3.Row
        db.executescript(SCHEMA)
        return db
    if readonly:
        db = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=30)
        db.row_factory = sqlite3.Row
        return db
    db = sqlite3.connect(path, timeout=30)
    db.row_factory = sqlite3.Row
    db.execute("pragma journal_mode=wal")
    db.execute("pragma synchronous=normal")
    db.executescript(SCHEMA)
    return db


def host():
    """The machine a cycle count belongs to: its CPU model and host name."""
    model = next((l.split(":", 1)[1].strip() for l in open("/proc/cpuinfo") if l.startswith("model name")), platform.processor())
    return f"{model}@{platform.node()}"


def sha(db, path):
    """Content hash of a file, read once per (path, size, mtime)."""
    path = Path(path).resolve()
    st = path.stat()
    row = db.execute("select size, mtime_ns, sha from file_hash where path = ?", (str(path),)).fetchone()
    if row and row["size"] == st.st_size and row["mtime_ns"] == st.st_mtime_ns:
        return row["sha"]
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while chunk := f.read(1 << 20):
            h.update(chunk)
    digest = h.hexdigest()[:20]
    db.execute("insert or replace into file_hash values (?, ?, ?, ?)", (str(path), st.st_size, st.st_mtime_ns, digest))
    return digest


def peer_fp(db, tool, binary, version=""):
    """A peer build's key: its tool name and the content hash of its binary."""
    digest = sha(db, binary)
    fp = f"{tool}#{digest[:12]}"
    db.execute("insert or ignore into build values (?, ?, 'peer', ?, '', '', ?, ?, datetime('now'))",
               (fp, tool, version, digest, str(Path(binary).resolve())))
    return fp


def adapter_fp(db, binary):
    """An installed zipir adapter's key (measure.py --zipir adapters): the suite commit its receipt names and the
    content hash of the binary, so two adapter binaries of one commit (a dirty tree) never share a key."""
    p = Path(binary).resolve()
    receipt = p.parent.parent / "receipt.tsv"
    info = dict(l.split("\t", 1) for l in receipt.read_text().splitlines() if "\t" in l) if receipt.exists() else {}
    commit = info.get("suite_commit", "")[:12]
    digest = sha(db, p)
    fp = f"zipir@adapter-{commit}#{digest[:12]}"
    db.execute("insert or ignore into build values (?, 'zipir', 'zipir', ?, ?, '', ?, ?, datetime('now'))",
               (fp, info.get("version", ""), commit, digest, str(p)))
    return fp


def add(db, rows):
    db.executemany(f"insert into sample ({', '.join(COLS)}) values ({', '.join('?' * len(COLS))})",
                   [tuple(r.get(c) for c in COLS) for r in rows])
    db.commit()


def latest(db, where="", args=()):
    """The newest sample of every key that matches, as dicts."""
    q = f"""select s.* from sample s join (select max(id) id from sample {('where ' + where) if where else ''}
            group by host, fp, fmt, op, level, input_sha) m on s.id = m.id"""
    return [dict(r) for r in db.execute(q, args)]


def have(db, hst, keys):
    """The keys (fp, fmt, op, level, input_sha) among `keys` the store holds timed on host `hst` (a quick
    A/B row, one run under perf stat, holds instructions and bytes but no timing)."""
    found = set()
    for fp, fmt, op, level, ish in keys:
        if db.execute("""select 1 from sample where host = ? and fp = ? and fmt = ? and op = ? and level = ? and input_sha = ?
                         and part != 'quick' limit 1""", (hst, fp, fmt, op, level, ish)).fetchone():
            found.add((fp, fmt, op, level, ish))
    return found


# Import of results/RUN folders written by measure.py --------------------------------------------


def num(x, cast=float):
    try:
        return cast(x)
    except (TypeError, ValueError):
        return None


def import_run(db, run_dir):
    """Every subject of one measure.py run, matched to its batch's zebrac JSON for the cycle spread.
    Peers are keyed by their binary as the run's provenance recorded it (path, size, mtime); a binary
    that has changed since is skipped. zipir rows are keyed by the build that ran: its CLI, its records adapters, or an installed adapter."""
    prov = (run_dir / "provenance.txt").read_text()
    binaries = {}
    for line in prov.splitlines():
        m = re.match(r"tool (\S+): (\S+) (\d+):(\d+)$", line)
        if m:
            binaries[m.group(1)] = (m.group(2), int(m.group(3)), int(m.group(4)))
    hst = next((l.split(": ", 1)[1] for l in prov.splitlines() if l.startswith("host: ")), "")
    hst = f"{hst.split(';')[0].strip()}@{platform.node()}"
    cpu = num(re.search(r"pinned CPU (\d+)", prov).group(1), int) if re.search(r"pinned CPU (\d+)", prov) else None
    rows = list(csv.DictReader(open(run_dir / "results.tsv"), delimiter="\t"))
    by_batch = {}
    for r in rows:
        by_batch.setdefault(r["batch"], []).append(r)
    fps, skipped, out = {}, set(), []
    # a run that timed a zipir build through its CLI names it: "zipir: KEY PATH (...)"
    m = re.search(r"^zipir: (zipir@\S+) (\S+)", prov, re.M)
    if m:
        path = Path(m.group(2)) if m.group(2).startswith("/") else ROOT / m.group(2)
        rev = m.group(1).split("@", 1)[1]
        db.execute("insert or ignore into build values (?, 'zipir', 'zipir', '', ?, ?, ?, ?, datetime('now'))",
                   (m.group(1), rev.split("+")[0], rev.split("+")[1] if "+" in rev else "", sha(db, path), str(path)))
        for r in rows:
            if r["tool"].startswith("zipir-"):
                fps[r["tool"]] = m.group(1)
    # its small items ran through the records adapters, keyed by their sources as well
    ma = re.search(r"^zipir adapters: (zipir@\S+)", prov, re.M)
    for tool, (path, size, mtime) in binaries.items():
        p = (ROOT / path) if not path.startswith("/") else Path(path)
        try:
            st = p.stat()
        except FileNotFoundError:
            skipped.add(tool)
            continue
        if st.st_size != size or st.st_mtime_ns != mtime:
            skipped.add(tool)
            continue
        if tool.startswith("zipir-"):
            fps[tool] = adapter_fp(db, p)
        else:
            fps[tool] = peer_fp(db, tool, p)
    for batch, rs in by_batch.items():
        js = run_dir / "raw" / f"{int(batch):04d}.json"
        res = json.loads(js.read_text())["results"] if js.exists() else []
        if len(res) != len(rs) or any(abs(num(x["wall_time"]["median"]) - num(r["wall_median_ns"])) >= 1 for x, r in zip(res, rs)):
            raise SystemExit(f"{run_dir.name}: batch {batch} does not match its zebrac JSON")
        twins = {(r["tool"], r["op"], r["level"]): (r, x) for r, x in zip(rs, res) if r["part"] == "startup"}
        for r, x in zip(rs, res):
            if r["part"] == "startup" or r["tool"] not in fps:
                continue
            t, tx = twins.get((r["tool"], r["op"], r["level"]), (None, None))
            inp = DATA / r["input"]
            if not inp.exists():
                continue
            out.append({
                "host": hst, "fp": ma.group(1) if ma and r["op"].endswith("-records") and r["tool"].startswith("zipir-") else fps[r["tool"]],
                "tool": r["tool"], "op": r["op"], "level": r["level"],
                "input_sha": sha(db, inp), "input": r["input"], "fmt": r["format"], "shape": r["shape_id"], "size": r["size"],
                "part": r["part"], "plain_bytes": num(r["plain_bytes"], int), "input_bytes": num(r["input_bytes"], int),
                "out_bytes": num(r["output_bytes"], int), "input_encoder": r["input_encoder"], "input_level": r["input_level"],
                "n": num(r["samples"], int), "cycles": x["cpu_cycles"]["median"], "cycles_sd": x["cpu_cycles"]["std_dev"],
                "instr": x["instructions"]["median"], "wall": x["wall_time"]["median"], "wall_q1": x["wall_time"]["q1"],
                "wall_q3": x["wall_time"]["q3"], "wall_sd": x["wall_time"]["std_dev"], "rss": x["peak_rss"]["median"],
                "twin_cycles": tx["cpu_cycles"]["median"] if tx else None, "twin_wall": tx["wall_time"]["median"] if tx else None,
                "twin_instr": tx["instructions"]["median"] if tx else None, "twin_rss": tx["peak_rss"]["median"] if tx else None,
                "run": run_dir.name, "batch": r["batch_id"], "cpu": cpu, "load": num(r["load_before"]), "at": run_dir.name[:15]})
    # A resumed run is imported again whole: its earlier rows are replaced, not kept beside the new ones.
    replaced = db.execute("delete from sample where run = ?", (run_dir.name,)).rowcount
    add(db, out)
    return len(out), replaced, sorted(skipped)


def main():
    args = sys.argv[1:]
    if not args or args[0] not in ("import", "summary"):
        raise SystemExit(__doc__)
    db = connect()
    if args[0] == "import":
        for name in args[1:]:
            n, replaced, skipped = import_run(db, DATA / "results" / name)
            print(f"{name}: {n:,} subjects, {replaced:,} earlier rows replaced" + (f"; skipped (binary changed since): {', '.join(skipped)}" if skipped else ""))
        return
    for r in db.execute("""select b.kind, b.fp, b.rev, count(s.id) n, count(distinct s.input_sha) inputs, min(s.at) first, max(s.at) last
                           from build b left join sample s on s.fp = b.fp group by b.fp order by b.kind desc, b.fp"""):
        print(f"{r['kind']:6} {r['fp']:34} {r['n']:6,} subjects on {r['inputs']:4} inputs  {r['first'] or '':15} {r['last'] or ''}")


if __name__ == "__main__":
    main()
