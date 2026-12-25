#!/usr/bin/env python3
"""The peak memory of every command of a run, counted exactly, in the run's peaks.tsv. Nothing is timed here.

    python3 -I bench/lib/peaks.py RUN [--jobs 4]

The peak that Linux keeps for a process (wait4, and zebrac with it) is added up in batches for each CPU core, so it can
be several hundred KB too low, which is half of what a small program holds. Here each command runs under ptrace.
Resident memory falls only in a call that gives memory back or ends the program, so it is read before each of those,
counted page by page (smaps_rollup); the largest reading is the peak. Threads count with their process, and of several
processes the largest stands, as it does in wait4. A command runs RUNS times and its median peak stands, because a
garbage collector does not always run at the same moment. Linux on x86-64 only.
"""

import argparse
import concurrent.futures
import ctypes
import os
import signal
import statistics
import struct
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

RUNS = 3
TRACEME, CONT_TO_SYSCALL, SETOPTIONS, SYSCALL_INFO = 0, 24, 0x4200, 0x420E
OPTIONS = 0x01 | 0x02 | 0x04 | 0x08 | 0x10 | 0x100000  # mark syscalls, follow fork, vfork, clone and exec, die with us
WALL = 0x40000000
MMAP, MAP_FIXED = 9, 0x10
GIVES_BACK = {11, 12, 25, 28, 59, 60, 231}  # munmap, brk, mremap, madvise, execve, exit, exit_group

libc = ctypes.CDLL(None, use_errno=True)
libc.ptrace.argtypes = (ctypes.c_long, ctypes.c_long, ctypes.c_void_p, ctypes.c_void_p)
libc.ptrace.restype = ctypes.c_long


def resident(tid):
    """Resident bytes of a stopped thread's process, or 0 when it is already gone."""
    try:
        for line in open(f"/proc/{tid}/smaps_rollup"):
            if line.startswith("Rss:"):
                return int(line.split()[1]) * 1024
    except OSError:
        pass
    return 0


def start(argv):
    """The command stopped at its first instruction, its output thrown away, its messages kept in memory."""
    messages = os.memfd_create("messages")
    pid = os.fork()
    if pid == 0:
        try:
            null = os.open("/dev/null", os.O_RDWR)
            os.dup2(null, 0), os.dup2(null, 1), os.dup2(messages, 2)
            libc.ptrace(TRACEME, 0, None, None)
            os.execv(argv[0], argv)
        finally:
            os._exit(127)
    _, st = os.waitpid(pid, 0)
    if not os.WIFSTOPPED(st):
        raise OSError(f"cannot run {argv[0]}")
    libc.ptrace(SETOPTIONS, pid, None, OPTIONS)
    return pid, messages


def peak(argv):
    """(the largest resident memory of the command in bytes, its exit status, what it said)."""
    pid, messages = start(argv)
    info = ctypes.create_string_buffer(88)
    most, status, known = 0, None, {pid}
    libc.ptrace(CONT_TO_SYSCALL, pid, None, None)
    while True:
        try:
            tid, st = os.waitpid(-1, WALL)
        except ChildProcessError:
            break
        if not os.WIFSTOPPED(st):
            status = st if tid == pid else status
            continue
        sig = os.WSTOPSIG(st)
        if sig == signal.SIGTRAP | 0x80:
            libc.ptrace(SYSCALL_INFO, tid, ctypes.c_void_p(len(info)), ctypes.addressof(info))
            if info.raw[0] == 1:
                call, flags = struct.unpack_from("<Q", info, 24)[0], struct.unpack_from("<Q", info, 56)[0]
                if call in GIVES_BACK or (call == MMAP and flags & MAP_FIXED):
                    most = max(most, resident(tid))
            sig = 0
        elif sig == signal.SIGTRAP or (sig == signal.SIGSTOP and tid not in known):
            sig = 0
        known.add(tid)
        libc.ptrace(CONT_TO_SYSCALL, tid, None, sig)
    said = os.pread(messages, 4096, 0).decode(errors="replace").strip()
    os.close(messages)
    return most, os.waitstatus_to_exitcode(status), said


def measure(argv):
    """The median peak over RUNS runs, and what went wrong, if anything did."""
    runs = [peak(argv) for _ in range(RUNS)]
    wrong = next((f"exit {code}: {said}" for most, code, said in runs if code or not most), "")
    return int(statistics.median(most for most, _, _ in runs)), wrong


def main():
    from aggregate import read_tsv
    from paths import DATA
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("run", help="a run that measure.py made; its checks.tsv names the commands")
    ap.add_argument("--jobs", type=int, default=4, help="commands run at once (default 4)")
    a = ap.parse_args()
    folder = DATA / "results" / a.run
    rows = read_tsv(folder / "checks.tsv")
    with concurrent.futures.ProcessPoolExecutor(a.jobs) as pool:
        found = list(pool.map(measure, [r["command"].split(" ") for r in rows], chunksize=4))
    bad = [f"{r['command']}: {wrong}" for r, (_, wrong) in zip(rows, found) if wrong]
    if bad:
        raise SystemExit("\n".join(bad[:20] + [f"{len(bad)} of {len(rows)} commands failed; nothing written"]))
    with open(folder / "peaks.tsv", "w") as f:
        f.write("tool\top\tlevel\tinput\tpeak_bytes\n")
        for r, (most, _) in zip(rows, found):
            f.write(f"{r['tool']}\t{r['op']}\t{r['level']}\t{r['input']}\t{most}\n")
    print(f"{folder / 'peaks.tsv'}: {len(rows):,} commands")


if __name__ == "__main__":
    main()
