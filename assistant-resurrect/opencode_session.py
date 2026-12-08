#!/usr/bin/env python3
"""Resolve OpenCode session ids for tmux panes.

usage:
    opencode_session.py session <db-file> <cwd>
        Newest resumable top-level session id for <cwd>, or nothing.

    opencode_session.py runs <log-file> [<cwd> <pid-start-epoch>]...
        One line per (cwd, start) pair: "<session>:<run>", or an empty line when no
        instance matches. This is the per-process answer the database cannot give —
        sessions are keyed by directory, so two panes in one directory would both read
        back the same newest row.

The pairing comes from OpenCode's own log: every process logs under a per-process
`run=<8hex>` field, `message="creating instance" directory=<cwd>` marks that process's
start, and later lines of the same run carry `session.id=ses_...` — including after a
switch made inside the TUI, which is why the last one wins.

Child sessions (subagents) and archived ones are not top-level conversations and cannot
be resumed by id, so `session` excludes both. V1 (<= 1.x) uses table "session", V2 uses
"session_v2"; both can exist after an upgrade, so prefer V2 and fall back to V1.

The database is opened read-only: the writer holds it while its TUI runs, and a
read-write open would create or modify the -shm file and could block on the lock.
"""

import os
import re
import sys
from collections import deque
from datetime import datetime, timezone

TS_RE = re.compile(r"timestamp=(\S+)")
RUN_RE = re.compile(r"run=([0-9a-f]{8})")
DIR_RE = re.compile(r"directory=(\S+)")
SESS_RE = re.compile(r"session\.id=(ses_[A-Za-z0-9]+)")
CREATED_RE = re.compile(r'message="?creating instance"?')

# Lag between the process exec and its "creating instance" line: measured 2.7 s and 2.7 s
# on two instances of 1.19.6. The window is asymmetric because `ps -o lstart=` resolves to
# whole seconds (a start can look up to a second early) while a loaded machine can
# stretch the lag.
EXPECTED_LAG = 2.7
WINDOW_BEFORE = 4.0
WINDOW_AFTER = 120.0


def to_epoch(stamp: str) -> float:
    for fmt in ("%Y-%m-%dT%H:%M:%S.%fZ", "%Y-%m-%dT%H:%M:%SZ"):
        try:
            return (
                datetime.strptime(stamp, fmt).replace(tzinfo=timezone.utc).timestamp()
            )
        except ValueError:
            continue
    return 0.0


def read_log(path: str) -> dict:
    """{run: (created_epoch, directory, last_session_id)} from the log's tail."""
    runs: dict = {}
    # 200k lines is far beyond this log's retention (`cleanup prune=7.days`); deque bounds
    # memory without materialising the whole file.
    with open(path, "r", errors="replace") as fh:
        lines = deque(fh, maxlen=200000)
    for line in lines:
        run = RUN_RE.search(line)
        if not run:
            continue
        created, directory, sess = runs.get(run.group(1), (0.0, "", ""))
        if CREATED_RE.search(line):
            stamp, where = TS_RE.search(line), DIR_RE.search(line)
            if stamp and where:
                created, directory = to_epoch(stamp.group(1)), where.group(1)
        found = SESS_RE.search(line)
        if found:
            sess = found.group(1)  # last one wins: a switch rewrites it
        runs[run.group(1)] = (created, directory, sess)
    return {k: v for k, v in runs.items() if v[0] and v[1]}


def match_runs(path: str, pairs) -> int:
    """Assign each pane the unused run in its directory whose start is closest to it."""
    runs = read_log(path)
    by_dir: dict = {}
    for run, (created, directory, sess) in runs.items():
        if sess:
            by_dir.setdefault(directory, []).append((created, run, sess))

    answers = {}
    for directory, group in by_dir.items():
        group.sort()
        takers = sorted(
            (start, idx)
            for idx, (pair_dir, start) in enumerate(pairs)
            if pair_dir == directory
        )
        taken = set()
        for start, idx in takers:
            best, best_cost = None, None
            for created, run, sess in group:
                if run in taken or not (
                    start - WINDOW_BEFORE <= created <= start + WINDOW_AFTER
                ):
                    continue
                cost = abs((created - start) - EXPECTED_LAG)
                if best_cost is None or cost < best_cost:
                    best, best_cost = (run, sess), cost
            if best:
                taken.add(best[0])
                answers[idx] = f"{best[1]}:{best[0]}"
    for idx in range(len(pairs)):
        print(answers.get(idx, ""))
    return 0


def newest_session(db: str, cwd: str) -> int:
    import sqlite3
    from pathlib import Path

    try:
        # Percent-encode URI metacharacters (? #) in a perfectly valid path, otherwise
        # SQLite silently opens a different filename.
        conn = sqlite3.connect(
            Path(os.path.abspath(db)).as_uri() + "?mode=ro", uri=True
        )
        conn.text_factory = str
    except Exception:
        return 1
    try:
        tables = {
            row[0]
            for row in conn.execute("select name from sqlite_master where type='table'")
        }
        for table in ("session_v2", "session"):
            if table not in tables:
                continue
            cols = {row[1] for row in conn.execute(f"pragma table_info({table})")}
            if "id" not in cols or "directory" not in cols:
                continue
            where = ["directory = ?"]
            if "parent_id" in cols:
                where.append("parent_id is null")
            if "time_archived" in cols:
                where.append("time_archived is null")
            order = "time_updated desc" if "time_updated" in cols else "rowid desc"
            row = conn.execute(
                f"select id from {table} where {' and '.join(where)} order by {order} limit 2",
                [cwd],
            ).fetchone()
            if row and isinstance(row[0], str) and row[0]:
                print(row[0])
                return 0
        return 1
    except Exception:
        return 1
    finally:
        conn.close()


def main(argv) -> int:
    if len(argv) < 3:
        return 2
    mode, path = argv[1], argv[2]
    # "session <db> <cwd>" is four words; "runs <log> <cwd> <start>…" is four or more.
    if mode == "session":
        if len(argv) != 4 or not os.path.isfile(path):
            return 1
        return newest_session(path, argv[3])
    if mode == "runs":
        rest = argv[3:]
        if len(rest) % 2 or not os.path.isfile(path):
            return 1
        pairs = []
        for i in range(0, len(rest), 2):
            try:
                pairs.append((rest[i], float(rest[i + 1])))
            except ValueError:
                return 2
        return match_runs(path, pairs)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
