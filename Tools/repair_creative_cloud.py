"""Recover download bursts from completed Creative Cloud packages on this Mac."""

import argparse
from collections import Counter, defaultdict
from datetime import datetime
from pathlib import Path
import re

from history_repair import apply_plan

APP = "com.adobe.acc.AdobeCreativeCloud"
BUNDLE = "/Applications/Utilities/Adobe Creative Cloud/ACC/Creative Cloud.app"


def package_minutes(lines):
    """Use local download timestamps only. Discard open, ambiguous or overnight transfers."""
    result = set()
    start = None
    for line in lines:
        if "Going to download the file at " not in line and "***End***" not in line:
            continue
        try:
            t = int(datetime.strptime(line[:17], "%m/%d/%y %H:%M:%S").timestamp())
        except ValueError:
            start = None
            continue
        if "Going to download the file at " in line:
            name = line.rstrip().rsplit("/", 1)[-1]
            start = t if re.fullmatch(r"(?:Adobe|CCX-|CC-|com\.adobe\.)[\w.-]+\.zip", name) else None
        else:
            if start is not None and 0 < t - start <= 3600:
                result.update(range(start // 60 * 60, t + 1, 60))
            start = None
    return result


def match(db, evidence):
    minutes = {}
    hours = defaultdict(Counter)
    # Only the former unrecognized-process category is eligible. A recording
    # gap or an upload-heavy minute cannot establish a package download.
    for t, src, net, down, up, idle, hour in db.execute("""
            SELECT m.minute,m.app_id,m.network,m.bytes_down,m.bytes_up,t.idle,h.hour
            FROM usage_minute m JOIN apps a ON a.id=m.app_id
            JOIN total_minute t USING(minute,network)
            JOIN usage_hour h ON h.app_id=m.app_id AND h.network=m.network
                AND m.minute>=h.hour AND m.minute<h.hour+3600
            WHERE a.key='system.unknown-process' AND m.network IN (1,2,3)
                AND m.bytes_down>=10000000 AND m.bytes_down>=10*m.bytes_up
                AND NOT EXISTS (SELECT 1 FROM recording_gap g
                    WHERE g.observed>=m.minute AND g.observed<m.minute+60)"""):
        if t not in evidence:
            continue
        minutes[t, src, net] = (down, up)
        hours[hour, src, net].update(down=down, up=up, idle_down=down*idle, idle_up=up*idle)
    return minutes, hours


def repair(path, evidence, apply=False):
    return apply_plan(path, lambda db: match(db, evidence), key=APP, name="Creative Cloud",
                      slug="creative-cloud", apply=apply, bundle_path=BUNDLE)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("database", type=Path)
    parser.add_argument("--apply", action="store_true", help="Back up and repair the closed database")
    args = parser.parse_args()
    log = Path.home() / "Library/Logs/CreativeCloud/ACC/AdobeDownload/DLM.log"
    with log.open(errors="replace") as stream:
        repair(args.database, package_minutes(stream), args.apply)
