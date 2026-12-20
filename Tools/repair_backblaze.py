"""One-time, local repair of pre-fix Data Monitor history. Preview by default."""

import argparse
import calendar
from collections import Counter, defaultdict
from contextlib import closing
from datetime import datetime, timedelta, timezone
from pathlib import Path
import re
import sqlite3
import zipfile

from history_repair import apply_plan

APP = "com.backblaze.Backblaze"
LEGACY = "system.mac"
UNRESOLVED = "system.unknown-process"


def transfers(root, start):
    """Only timestamps and sizes. Ignore file names, deduplications and deletions."""
    sent = Counter()
    pattern = re.compile(rb"^(\d{4}-\d\d-\d\d \d\d:\d\d):\d\d - +\w+ +- +throttle [^-]+- +\d+ kBits/sec - +(\d+) bytes ")

    def read_log(stream):
        for line in stream:
            match = pattern.match(line)
            if match:
                # Transmission reports use local wall time.
                stamp = int(datetime.fromisoformat(match[1].decode()).timestamp())
                if stamp >= start:
                    sent[stamp] += int(match[2])

    for path in (root / "bzlogs/bzreports_lastfilestransmitted").glob("[0-3][0-9].*"):
        if path.suffix == ".log":
            with path.open("rb") as stream:
                read_log(stream)
        elif path.suffix == ".zip":
            with zipfile.ZipFile(path) as archive:
                for name in archive.namelist():
                    if name.endswith(".log"):
                        with archive.open(name) as stream:
                            read_log(stream)

    # Reports rotate. For dates no longer covered, use completed upload records
    # (UTC). Their pre-compression sizes are evidence of activity, not wire counts.
    # Never add the two sources together for the same day.
    covered = {datetime.fromtimestamp(t).date() for t in sent}
    earliest = (datetime.fromtimestamp(start, timezone.utc) - timedelta(days=5)).strftime("%Y%m%d")
    timestamps = {}
    for path in (root / "bzbackup/bzdatacenter").glob("bz_done_????????_*.dat"):
        if path.name[8:16] < earliest:
            continue
        with path.open("rb") as stream:
            for line in stream:
                if not line.startswith(b"5\t+\t"):
                    continue
                fields = line.split(b"\t", 13)
                if (len(fields) != 14 or fields[2] not in (b"---", b"m--") or not fields[5].startswith(b"u")
                        or len(fields[3]) != 14 or not fields[3].isdigit() or not fields[12].isdigit()):
                    continue
                key = fields[3][:12]
                if key not in timestamps:
                    utc = datetime.strptime(key.decode(), "%Y%m%d%H%M")
                    timestamps[key] = calendar.timegm(utc.timetuple())
                stamp = timestamps[key]
                if stamp >= start and datetime.fromtimestamp(stamp).date() not in covered:
                    sent[stamp] += int(fields[12])
    return sent


def match(db, evidence):
    """Plan transfers out of the two old unknown categories, never out of named apps."""
    # Allow 10% for headers and transport overhead. Spend each allowance only once,
    # even across a minute boundary or a change of network.
    remaining = Counter({stamp: size * 11 // 10 for stamp, size in evidence.items()})
    minutes = {}
    hours = defaultdict(Counter)
    retained = db.execute("""SELECT coalesce((SELECT min(minute) FROM total_minute),
                                            (SELECT max(hour) + 3600 FROM usage_hour))""").fetchone()[0]
    gaps = {int(t) // 60 * 60 for t, in db.execute("SELECT observed FROM recording_gap")}
    for t, src, network, down, up, idle, key, hour in db.execute("""
            SELECT m.minute, m.app_id, m.network, m.bytes_down, m.bytes_up, t.idle, a.key, h.hour
            FROM usage_minute m JOIN apps a ON a.id=m.app_id
            JOIN total_minute t USING (minute,network)
            JOIN usage_hour h ON h.app_id=m.app_id AND h.network=m.network
                AND h.hour<=m.minute AND h.hour>m.minute-3600
            WHERE a.key IN (?,?) AND m.network IN (1,2,3) AND m.bytes_up>m.bytes_down
            ORDER BY m.minute, m.bytes_up DESC""", (UNRESOLVED, LEGACY)):
        if t in gaps:
            continue
        # Completions can fall just across the minute boundary. Only bridge it
        # for substantial upload-heavy traffic, never for small background chatter.
        if not evidence.get(t) and (up < 1_000_000 or up < 10 * down):
            continue
        moved = 0
        for stamp in (t - 60, t, t + 60):
            amount = min(remaining[stamp], up - moved)
            remaining[stamp] -= amount
            moved += amount
        if not moved:
            continue
        # Limit incoming acknowledgements to the range observed during backups.
        # The legacy category also contains unrelated downloads, so cap it tighter.
        received = min(down, moved * (5 if key == LEGACY else 8) // 100)
        minutes[t, src, network] = (received, moved)
        hours[hour, src, network].update(down=received, up=moved,
                                         idle_down=received * idle, idle_up=moved * idle)

    # Never invent minute detail for expired data. Require substantial upload
    # evidence in that exact hour and preserve the original idle proportions.
    for t, src, network, down, up, idle_down, idle_up in db.execute("""
            SELECT hour, app_id, network, bytes_down, bytes_up, idle_down, idle_up
            FROM usage_hour JOIN apps ON apps.id=app_id
            WHERE key IN (?,?) AND network IN (1,2,3) AND hour+3600<=? AND bytes_up>bytes_down
            ORDER BY hour, bytes_up DESC""", (UNRESOLVED, LEGACY, retained)):
        stamps = range(t, t + 3600, 60)
        if any(stamp in gaps for stamp in stamps):
            continue
        available = sum(remaining[stamp] for stamp in stamps)
        if available < 10_000_000:
            continue
        moved = min(up, available)
        received = min(down, moved // 20)
        hours[t, src, network].update(down=received, up=moved,
                                     idle_down=received * idle_down // max(1, down), idle_up=moved * idle_up // up)
        left = moved
        for stamp in stamps:
            amount = min(left, remaining[stamp])
            remaining[stamp] -= amount
            left -= amount
    return minutes, hours


def repair(path, evidence, apply=False):
    return apply_plan(path, lambda db: match(db, evidence), key=APP, name="Backblaze", slug="backblaze",
                      apply=apply, bundle_path="/Applications/Backblaze.app")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("database", type=Path)
    parser.add_argument("--apply", action="store_true", help="Back up the closed database and commit verified changes")
    args = parser.parse_args()
    with closing(sqlite3.connect(args.database.resolve().as_uri() + "?mode=ro", uri=True)) as source:
        start = source.execute("SELECT min(hour) FROM total_hour").fetchone()[0]
    if start is not None:
        repair(args.database, transfers(Path("/Library/Backblaze.bzpkg/bzdata"), start), args.apply)
