import sqlite3
import tempfile
import unittest
from collections import Counter
from pathlib import Path

import repair_backblaze as repair
import repair_creative_cloud as adobe
from datetime import datetime


class BackblazeRepairTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        self.path = Path(self.folder.name) / "Usage.sqlite"
        self.db = sqlite3.connect(self.path)
        self.addCleanup(self.db.close)
        self.db.executescript("""
            CREATE TABLE apps(id INTEGER PRIMARY KEY, key UNIQUE, display_name, kind, bundle_id, bundle_path, symbol_name);
            CREATE TABLE usage_hour(hour, app_id, network, bytes_down, bytes_up, idle_down, idle_up,
                                    PRIMARY KEY(hour, app_id, network));
            CREATE TABLE usage_minute(minute, app_id, network, bytes_down, bytes_up,
                                      PRIMARY KEY(minute, app_id, network));
            CREATE TABLE total_minute(minute, network, bytes_down, bytes_up, idle);
            CREATE TABLE recording_gap(observed);
            CREATE TABLE meta(key PRIMARY KEY, value);
            INSERT INTO apps (id,key) VALUES (1,'system.unknown-process'), (2,'system.mac'),
                (3,'system.unmatched'), (4,'com.backblaze.Backblaze'), (5,'system.gap');
            INSERT INTO usage_hour VALUES (0,2,1,400000,20000000,200000,10000000),
                (3600,1,3,40,2000,20,1000), (3600,4,3,10,100,0,0),
                (3600,2,3,10,200,0,0), (3600,3,3,1,100,0,0), (3600,5,3,2,200,0,0);
            INSERT INTO usage_minute VALUES (3600,1,3,20,1000), (3660,1,3,20,1000),
                (3660,4,3,10,100), (3720,2,3,10,200), (3720,3,3,1,100), (3720,5,3,2,200);
            INSERT INTO total_minute VALUES (3600,3,20,1000,1), (3660,3,30,1100,0), (3720,3,13,500,0);
            INSERT INTO recording_gap VALUES (3720.25);
        """)

    def test_only_supported_bytes_move_and_aggregates_balance(self):
        evidence = Counter({60: 20000000, 3600: 1000, 3720: 1000})
        backup = repair.repair(self.path, evidence, apply=True)
        self.assertTrue(backup.exists())
        with sqlite3.connect(backup) as original:
            self.assertEqual(original.execute("SELECT sum(bytes_up) FROM usage_minute WHERE app_id=1").fetchone(), (2000,))
        hours = dict((row[0:2], row[2:]) for row in self.db.execute(
            "SELECT hour,app_id,network,bytes_down,bytes_up,idle_down,idle_up FROM usage_hour"))
        self.assertEqual(hours[0, 4], (1, 400000, 20000000, 200000, 10000000))
        self.assertEqual(hours[3600, 4], (3, 30, 1100, 20, 1000))
        self.assertEqual(hours[3600, 1], (3, 20, 1000, 0, 0))
        self.assertEqual(hours[3600, 2], (3, 10, 200, 0, 0))
        self.assertEqual(hours[3600, 3], (3, 1, 100, 0, 0))
        self.assertEqual(hours[3600, 5], (3, 2, 200, 0, 0))
        self.assertEqual(self.db.execute("SELECT count(*) FROM usage_minute WHERE minute<3600").fetchone(), (0,))
        self.assertEqual(self.db.execute("SELECT value FROM meta WHERE key='estimate_end.com.backblaze.Backblaze'").fetchone(), (3660,))
        after = list(self.db.iterdump())
        repair.repair(self.path, Counter({3660: 1000}), apply=True)
        self.assertEqual(list(self.db.iterdump()), after)

    def test_preview_and_no_match_leave_database_untouched(self):
        before = list(self.db.iterdump())
        repair.repair(self.path, Counter({3600: 1000}), apply=False)
        repair.repair(self.path, Counter({3720: 1000}), apply=True)
        self.assertEqual(list(self.db.iterdump()), before)

    def test_failure_rolls_back_all_changes(self):
        self.db.executescript("""CREATE TRIGGER fail_write BEFORE UPDATE ON usage_hour
                               BEGIN SELECT RAISE(ABORT, 'failure'); END;""")
        before = list(self.db.iterdump())
        with self.assertRaises(sqlite3.IntegrityError):
            repair.repair(self.path, Counter({3600: 1000}), apply=True)
        self.assertEqual(list(self.db.iterdump()), before)

    def test_hourly_only_history_keeps_mixed_downloads_and_limits_uploads(self):
        self.db.executescript("""
            DELETE FROM usage_minute;
            DELETE FROM total_minute;
            UPDATE usage_hour SET bytes_down=12000000 WHERE hour=0;
        """)
        repair.repair(self.path, Counter({60: 10000000}), apply=True)
        rows = self.db.execute("""SELECT app_id,bytes_down,bytes_up,idle_down,idle_up
                                  FROM usage_hour WHERE hour=0 ORDER BY app_id""").fetchall()
        self.assertEqual(rows, [(2, 11450000, 9000000, 190834, 4500000),
                                (4, 550000, 11000000, 9166, 5500000)])
        self.assertEqual(self.db.execute("SELECT count(*) FROM usage_minute").fetchone(), (0,))

    def test_adjacent_minutes_share_one_allowance_and_skip_download_heavy_rows(self):
        self.db.executescript("""
            UPDATE usage_minute SET bytes_down=20000, bytes_up=1000000 WHERE app_id=1;
        """)
        minutes, _ = repair.match(self.db, Counter({3600: 1000000}))
        self.assertEqual(minutes[3600, 1, 3], (20000, 1000000))
        self.assertEqual(minutes[3660, 1, 3], (8000, 100000))
        self.db.execute("UPDATE usage_minute SET bytes_down=2000000 WHERE app_id=1")
        self.assertFalse(repair.match(self.db, Counter({3600: 1000000}))[0])

    def test_worker_receipts_ignore_deletions_and_deduplication(self):
        folder = Path(self.folder.name) / "bzbackup/bzdatacenter"
        folder.mkdir(parents=True)
        (folder / "bz_done_20261101_0.dat").write_bytes(b"".join(
            b"5\t" + action + b"\t---\t20261101080059\t-\tu--\t-\t-\t-\t-\t-\t-\t1234\tunused\n"
            for action in (b"+", b"=", b"x", b"-")))
        self.assertEqual(repair.transfers(Path(self.folder.name), 1793520000), {1793520000: 1234})

    def test_package_log_needs_a_completed_short_transfer(self):
        lines = [
            "12/12/26 16:08:59:900 | Going to download the file at /tmp/AdobeLightroom-mul.zip",
            "12/12/26 16:09:04:000 | ********End********",
            "12/12/26 16:10:04:000 | Going to download the file at /tmp/manifest.xml",
            "12/12/26 16:10:09:000 | ********End********",
            "12/12/26 16:12:04:000 | Going to download the file at /tmp/AdobeCameraRaw8.0All.zip",
            "12/13/26 12:00:03:000 | ********End********",
            "12/13/26 14:10:04:000 | Going to download the file at /tmp/AdobePhotoshop28-Core.zip",
        ]
        start = int(datetime(2026, 12, 12, 16, 8).timestamp())
        self.assertEqual(adobe.package_minutes(lines), {start, start + 60})

    def test_adobe_repairs_only_supported_downloads_and_preserves_backup_marker(self):
        self.db.executescript("""
            INSERT INTO meta VALUES ('estimate_end.com.backblaze.Backblaze', 1500);
            UPDATE usage_minute SET bytes_down=20000000 WHERE app_id IN (1,2,3);
            UPDATE usage_hour SET bytes_down=40000000 WHERE app_id IN (1,2,3);
            INSERT INTO usage_minute VALUES (3720,1,3,10000000,1000);
            UPDATE usage_hour SET bytes_down=50000000,bytes_up=3000 WHERE app_id=1;
        """)
        backup = adobe.repair(self.path, {3600, 3720}, apply=True)
        self.assertTrue(backup.exists())
        self.assertEqual(self.db.execute("""SELECT minute,bytes_down,bytes_up FROM usage_minute
                                         JOIN apps ON apps.id=app_id WHERE key=?""", (adobe.APP,)).fetchall(),
                         [(3600, 20000000, 1000)])
        self.assertEqual(dict(self.db.execute("SELECT * FROM meta"))["estimate_end.com.backblaze.Backblaze"], 1500)
        self.assertIsNone(adobe.repair(self.path, {3660}, apply=True))


if __name__ == "__main__":
    unittest.main()
