#!/usr/bin/env python3
"""zipir builds by revision: the CLI at any commit or of the working tree, built once and kept.

    python3 -I bench/lib/builds.py REV...     build (or find) each revision and print its key and binary

A revision is `wt` (the working tree), anything `git rev-parse` takes (HEAD, a tag, a short hash), or
a key already built (`zipir@3fa2c91d0b7e`, `zipir@3fa2c91d0b7e+d41d8cd9`). Every build is the `zipir`
CLI from `zig build -Doptimize=ReleaseFast`, so every version is
timed through the same interface: `compress --format F --fast|--even|--dense FILE` and
`decompress --format F FILE`, both writing to stdout.

Keys and places:
    zipir@COMMIT12         a commit; builds/COMMIT12/bin/zipir in the data directory.
    zipir@COMMIT12+DIFF8   the working tree: HEAD and the hash of its changes to build.zig,
                           build.zig.zon and src/ (tracked edits and untracked files). The same edits
                           give the same key, so an unchanged tree is never rebuilt.
    KEY#adapters-HASH8     the records adapters for small items (tools/zig built against the same
                           library source), in builds/NAME/adapters-HASH8/; HASH8 covers
                           tools/build.zig, tools/build.zig.zon and tools/zig, so an edit there builds
                           them again and its results are stored apart.
A commit is built in builds/tree/, one source tree that each commit is extracted over (no tree is
ever deleted; files a later commit removed stay and are not built), so Zig's cache there makes the
next build incremental. The working tree is built in place; every build installs into its own
builds/NAME/ prefix.
"""

import hashlib
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from paths import DATA, ROOT  # noqa: E402

BUILDS = DATA / "builds"
SOURCES = ("build.zig", "build.zig.zon", "src")
ZIG = ["zig", "build", "-j4", "-Doptimize=ReleaseFast"]


def git(*args, binary=False):
    r = subprocess.run(["git", "-C", str(ROOT), *args], capture_output=True, check=True)
    return r.stdout if binary else r.stdout.decode().strip()


def tree_diff():
    """Hash of the working tree's changes to the sources against HEAD; '' when there are none."""
    h = hashlib.sha256()
    diff = git("diff", "HEAD", "--binary", "--", *SOURCES, binary=True)
    untracked = git("ls-files", "--others", "--exclude-standard", "-z", "--", *SOURCES, binary=True).split(b"\0")
    if not diff and not any(untracked):
        return ""
    h.update(diff)
    for name in sorted(p for p in untracked if p):
        h.update(name + b"\0" + (ROOT / name.decode()).read_bytes())
    return h.hexdigest()[:8]


def built(key):
    path = BUILDS / key.split("@", 1)[1] / "bin" / "zipir"
    return path if path.exists() else None


def find(rev="wt"):
    """(key, binary path, label) of revision `rev` when it is already built, else None; builds nothing."""
    if rev.startswith("zipir@"):
        path = built(rev)
        return (rev, path, rev.split("@", 1)[1]) if path else None
    if rev == "wt":
        head = git("rev-parse", "HEAD")[:12]
        diff = tree_diff()
        name = f"{head}+{diff}" if diff else head
    else:
        name = git("rev-parse", "--verify", f"{rev}^{{commit}}")[:12]
    path = built(f"zipir@{name}")
    return (f"zipir@{name}", path, name) if path else None


def build(rev="wt", quiet=False):
    """(key, binary path, label) of revision `rev`, building it only when it was never built."""
    say = (lambda m: None) if quiet else (lambda m: print(m, file=sys.stderr, flush=True))
    if rev.startswith("zipir@"):
        path = built(rev)
        if not path:
            raise SystemExit(f"{rev} was never built here")
        return rev, path, rev.split("@", 1)[1]
    if rev == "wt":
        head = git("rev-parse", "HEAD")[:12]
        diff = tree_diff()
        name = f"{head}+{diff}" if diff else head
        out = BUILDS / name
        if not (out / "bin" / "zipir").exists():
            say(f"build: working tree ({name})")
            subprocess.run([*ZIG, "--prefix", str(out)], cwd=ROOT, check=True, stdout=subprocess.DEVNULL)
        return f"zipir@{name}", out / "bin" / "zipir", f"working tree {name}"
    commit = git("rev-parse", "--verify", f"{rev}^{{commit}}")[:12]
    out = BUILDS / commit
    if not (out / "bin" / "zipir").exists():
        say(f"build: {commit} (git archive into builds/tree)")
        tree = BUILDS / "tree"
        tree.mkdir(parents=True, exist_ok=True)
        subprocess.run(["tar", "-x", "-C", str(tree)], input=git("archive", commit, binary=True), check=True)
        (tree / ".commit").write_text(commit + "\n")
        subprocess.run([*ZIG, "--prefix", str(out)], cwd=tree, check=True, stdout=subprocess.DEVNULL)
    return f"zipir@{commit}", out / "bin" / "zipir", commit


RECORD_FORMATS = ("zlib", "deflate", "zstd", "lz4", "snappy")
# The records adapters are built from these as well as from the library's sources (the build key's SOURCES).
ADAPTER_SOURCES = ("tools/build.zig", "tools/build.zig.zon", "tools/zig")


def from_working_tree(key):
    """Whether build `key` comes from the working tree: a working-tree key, or HEAD's commit while the
    library's sources are unchanged."""
    name = key.split("@", 1)[1]
    commit = name.split("+")[0]
    if "+" in name or git("rev-parse", "HEAD")[:12] == commit and not tree_diff():
        if "+" in name and tree_diff() != name.split("+")[1]:
            raise SystemExit(f"{key}: the working tree has changed since it was built")
        return True
    return False


def adapter_hash(key):
    """Hash of the adapter sources build `key` uses: each file's path and git blob id, from the working tree or
    from the commit, so the same sources give the same hash either way and a plan reads without extracting."""
    if from_working_tree(key):
        names = [n for n in git("ls-files", "-co", "--exclude-standard", "-z", "--", *ADAPTER_SOURCES).split("\0")
                 if n and (ROOT / n).is_file()]
        blobs = git("hash-object", "--", *names).split() if names else []
        rows = sorted(zip(names, blobs))
    else:
        commit = key.split("@", 1)[1].split("+")[0]
        try:
            listing = git("ls-tree", "-r", commit, "--", *ADAPTER_SOURCES)
        except subprocess.CalledProcessError:
            # the commit is gone from the repository: a build made from it keeps its adapters in one directory
            # named by their hash, and that copy is the record of the sources they were built from
            made = sorted((BUILDS / key.split("@", 1)[1]).glob("adapters-*"))
            if len(made) == 1:
                return made[0].name.removeprefix("adapters-")
            raise SystemExit(f"{key}: its commit is not in this repository and its build holds "
                             f"{len(made) or 'no'} adapter directories, so its adapter sources are unknown") from None
        rows = sorted((line.split("\t", 1)[1], line.split()[2]) for line in listing.splitlines())
    return hashlib.sha256("".join(f"{n} {b}\n" for n, b in rows).encode()).hexdigest()[:8]


def adapter_key(key):
    """The store's key for zipir's records subjects: the library build and the adapter sources it ran with."""
    return f"{key}#adapters-{adapter_hash(key)}"


def source_tree(key):
    """The source a build was made from: the working tree for a working-tree key, else builds/tree extracted
    at the commit (again when it holds another one)."""
    commit = key.split("@", 1)[1].split("+")[0]
    if from_working_tree(key):
        return ROOT
    tree = BUILDS / "tree"
    mark = tree / ".commit"
    if not mark.exists() or mark.read_text().strip() != commit:
        tree.mkdir(parents=True, exist_ok=True)
        subprocess.run(["tar", "-x", "-C", str(tree)], input=git("archive", commit, binary=True), check=True)
        mark.write_text(commit + "\n")
    return tree


def adapters_found(key):
    """format -> records adapter of build `key` that is already built; builds nothing."""
    out = BUILDS / key.split("@", 1)[1] / f"adapters-{adapter_hash(key)}"
    return {f: out / f"zipir-{f}" / "bin" / f"zipir-{f}" for f in RECORD_FORMATS
            if (out / f"zipir-{f}" / "bin" / f"zipir-{f}").exists()}


def adapters(key, quiet=False):
    """format -> the path adapter of build `key` for the small-item records mode (tools/zig/zipir.zig built
    against the same source), built once per library build and adapter sources (adapter_hash); without the formats
    that source does not have, and empty when its adapter has no records mode."""
    say = (lambda m: None) if quiet else (lambda m: print(m, file=sys.stderr, flush=True))
    out = BUILDS / key.split("@", 1)[1] / f"adapters-{adapter_hash(key)}"
    found = {f: out / f"zipir-{f}" / "bin" / f"zipir-{f}" for f in RECORD_FORMATS}
    if all(p.exists() for p in found.values()):
        return found
    src = source_tree(key)
    known = (src / "tools" / "build.zig").read_text()
    found = {f: path for f, path in found.items() if f'"{f}"' in known}
    if "compress_records" not in (src / "tools" / "zig" / "zipir.zig").read_text():
        say(f"build: {key} has no records mode in its adapter; its small items are not timed")
        return {}
    for f, path in found.items():
        if not path.exists():
            say(f"build: {key} adapter zipir-{f}")
            subprocess.run([*ZIG, f"-Dadapter=zipir-{f}", "--prefix", str(out / f"zipir-{f}")], cwd=src / "tools",
                           check=True, stdout=subprocess.DEVNULL)
    return found


def register(db, key, path, label):
    """Record a zipir build in the store; returns its key."""
    import store
    db.execute("insert or ignore into build values (?, 'zipir', 'zipir', ?, ?, ?, ?, ?, datetime('now'))",
               (key, subprocess.run([str(path), "--version"], capture_output=True, text=True).stdout.strip(),
                key.split("@", 1)[1].split("+")[0], key.split("+")[1] if "+" in key else "", store.sha(db, path), str(path)))
    db.commit()
    return key


def main():
    for rev in sys.argv[1:] or ["wt"]:
        key, path, label = build(rev)
        print(f"{key}\t{path}\t{label}")


if __name__ == "__main__":
    main()
