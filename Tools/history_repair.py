"""Shared local snapshot, row transfer and validation for one-time history repairs."""

from contextlib import closing
from datetime import datetime
import sqlite3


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


def apply_plan(path, planner, *, key, name, slug, apply=False, bundle_path=None, symbol=None):
    """Run the planner in the same snapshot used for the verified transfer."""
    marker = "estimate_end." + key
    uri = path.resolve().as_uri()
    mode = "rw" if apply else "ro"
    with closing(sqlite3.connect(uri + "?mode=" + mode, uri=True)) as db, db:
        db.execute("PRAGMA foreign_keys=ON")
        db.execute("BEGIN IMMEDIATE" if apply else "BEGIN")
        if db.execute("SELECT 1 FROM meta WHERE key=?", (marker,)).fetchone():
            print("History was already repaired.")
            return
        minutes, hours = planner(db)
        print(f"Matched {len(minutes)} minute rows and {len(hours)} hour rows.")
        print(f"Downloaded {sum(v['down'] for v in hours.values())} B, uploaded {sum(v['up'] for v in hours.values())} B")
        if not apply or not hours:
            return

        folder = path.parent / "Backups"
        folder.mkdir(mode=0o700, exist_ok=True)
        backup = folder / f"{path.stem}-before-{slug}-{datetime.now():%Y%m%d-%H%M%S-%f}.sqlite"
        backup.touch(mode=0o600, exist_ok=False)
        # A separate reader includes committed WAL rows while the write lock
        # prevents changes between this snapshot and the transaction below.
        with closing(sqlite3.connect(uri + "?mode=ro", uri=True)) as source, closing(sqlite3.connect(backup)) as copy:
            source.backup(copy)
            if copy.execute("PRAGMA integrity_check").fetchall() != [("ok",)]:
                raise ValueError("Backup failed integrity check")
        print(f"Backup saved to {backup}")
        before = totals(db)
        db.execute("""INSERT INTO apps (key,display_name,kind,bundle_id,bundle_path,symbol_name)
                      VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT(key) DO NOTHING""",
                   (key, name, "app" if bundle_path else "system", key if bundle_path else None, bundle_path, symbol))
        target = db.execute("SELECT id FROM apps WHERE key=?", (key,)).fetchone()[0]
        start = min(t for t, _, _ in hours)
        db.execute("INSERT INTO meta VALUES (?,?)", ("estimate_start." + key, start))
        for row, amounts in minutes.items():
            move(db, "usage_minute", row, target, amounts)
        for row, counts in hours.items():
            move(db, "usage_hour", row, target, [counts[k] for k in ("down", "up", "idle_down", "idle_up")])
        end = max(t for t, _, _ in minutes) + 60 if minutes else max(t for t, _, _ in hours) + 3600
        db.execute("INSERT INTO meta VALUES (?,?)", (marker, end))
        if totals(db) != before or db.execute("PRAGMA foreign_key_check").fetchone():
            raise ValueError("History verification failed")
        if db.execute("PRAGMA integrity_check").fetchall() != [("ok",)]:
            raise ValueError("Database failed integrity check")
        return backup
