"""Where the benchmark engine finds things: one definition every module imports.

ROOT is the repository this file belongs to, so the peers, their binaries and the manifests always come from
the same checkout as the engine. DATA holds everything the engine makes (built inputs, the result store, zipir
builds, run results); it is gitignored, `data/bench` by default, or the directory named by ZIPIR_BENCH_DATA.
"""

import os
from pathlib import Path

LIB = Path(__file__).resolve().parent
ROOT = LIB.parent.parent
MANIFESTS = ROOT / "bench" / "corpus"
# Resolved, so a file has one path whichever link leads to the data directory (built.tsv records them).
DATA = Path(os.environ.get("ZIPIR_BENCH_DATA", str(ROOT / "data" / "bench"))).resolve()
BIN = ROOT / "tools" / "bin"
PEERS = ROOT / "tools" / "peers.tsv"
# Toolchains tools/install.sh unpacks from the archives pinned in tools/common.sh (a shape may read a file from one).
TOOLCHAINS = ROOT / "tools" / ".local" / "toolchains"
