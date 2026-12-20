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

APP = "com.backblaze.Backblaze"
MARKER = "estimate_end." + APP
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


def move(db, table, key, target, amounts):
    time_column = "minute" if table == "usage_minute" else "hour"
    columns = ["bytes_down", "bytes_up"]
    if table == "usage_hour":
        columns.extend(["idle_down", "idle_up"])
    where = f"{time_column}=? AND app_id=? AND network=?"
    current = db.execute(f"SELECT {','.join(columns)} FROM {table} WHERE {where}", key).fetchone()
    amounts = list(amounts)
    if len(columns) == 4:
        # A partial minute flushed before sleep can have both active and idle
        # traffic but only one minute flag. Respect the authoritative hour split.
        for i in (0, 1):
            minimum = amounts[i] - (current[i] - current[i + 2])
            amounts[i + 2] = max(minimum, min(current[i + 2], amounts[i + 2]))
    rest = [old - amount for old, amount in zip(current, amounts)]
    if min(rest + amounts) < 0:
        raise ValueError("Transfer would overdraw history")
    if any(rest):
        sets = ", ".join(f"{col}=?" for col in columns)
        db.execute(f"UPDATE {table} SET {sets} WHERE {where}", (*rest, *key))
    else:
        db.execute(f"DELETE FROM {table} WHERE {where}", key)
    adds = ", ".join(f"{col}={col}+excluded.{col}" for col in columns)
    marks = ",".join("?" for _ in columns)
    db.execute(f"""INSERT INTO {table} ({time_column},app_id,network,{','.join(columns)})
                   VALUES (?,?,?,{marks}) ON CONFLICT({time_column},app_id,network)
                   DO UPDATE SET {adds}""", (key[0], target, key[2], *amounts))


def totals(db):
    return (list(db.execute("""SELECT minute, network, sum(bytes_down), sum(bytes_up)
                               FROM usage_minute GROUP BY minute, network ORDER BY 1,2""")),
            list(db.execute("""SELECT hour, network, sum(bytes_down), sum(bytes_up), sum(idle_down), sum(idle_up)
                               FROM usage_hour GROUP BY hour, network ORDER BY 1,2""")))


def repair(path, evidence, apply=False):
    uri = path.resolve().as_uri()
    mode = "rw" if apply else "ro"
    with closing(sqlite3.connect(uri + "?mode=" + mode, uri=True)) as db, db:
        db.execute("PRAGMA foreign_keys=ON")
        db.execute("BEGIN IMMEDIATE" if apply else "BEGIN")
        if db.execute("SELECT 1 FROM meta WHERE key=?", (MARKER,)).fetchone():
            print("History was already repaired.")
            return
        minutes, hours = match(db, evidence)
        print(f"Matched {len(minutes)} minute rows and {len(hours)} hour rows.")
        print(f"Downloaded {sum(v['down'] for v in hours.values())} B, uploaded {sum(v['up'] for v in hours.values())} B")
        if not apply or not hours:
            return

        folder = path.parent / "Backups"
        folder.mkdir(mode=0o700, exist_ok=True)
        backup = folder / f"{path.stem}-before-backblaze-{datetime.now():%Y%m%d-%H%M%S-%f}.sqlite"
        backup.touch(mode=0o600, exist_ok=False)
        # A separate reader includes committed WAL rows while the write lock
        # prevents changes between this snapshot and the transaction below.
        with closing(sqlite3.connect(uri + "?mode=ro", uri=True)) as source, closing(sqlite3.connect(backup)) as copy:
            source.backup(copy)
            if copy.execute("PRAGMA integrity_check").fetchall() != [("ok",)]:
                raise ValueError("Backup failed integrity check")
        print(f"Backup saved to {backup}")
        before = totals(db)
        db.execute("""INSERT INTO apps (key,display_name,kind,bundle_id,bundle_path)
                      VALUES (?, 'Backblaze', 'app', ?, '/Applications/Backblaze.app')
                      ON CONFLICT(key) DO NOTHING""", (APP, APP))
        target = db.execute("SELECT id FROM apps WHERE key=?", (APP,)).fetchone()[0]
        for key, amounts in minutes.items():
            move(db, "usage_minute", key, target, amounts)
        for key, counts in hours.items():
            move(db, "usage_hour", key, target, [counts[k] for k in ("down", "up", "idle_down", "idle_up")])
        end = max(t for t, _, _ in minutes) + 60 if minutes else max(t for t, _, _ in hours) + 3600
        db.execute("INSERT INTO meta VALUES (?,?)", (MARKER, end))
        if totals(db) != before or db.execute("PRAGMA foreign_key_check").fetchone():
            raise ValueError("History verification failed")
        if db.execute("PRAGMA integrity_check").fetchall() != [("ok",)]:
            raise ValueError("Database failed integrity check")
        return backup


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("database", type=Path)
    parser.add_argument("--apply", action="store_true", help="Back up the closed database and commit verified changes")
    args = parser.parse_args()
    with closing(sqlite3.connect(args.database.resolve().as_uri() + "?mode=ro", uri=True)) as source:
        start = source.execute("SELECT min(hour) FROM total_hour").fetchone()[0]
    if start is not None:
        repair(args.database, transfers(Path("/Library/Backblaze.bzpkg/bzdata"), start), args.apply)
