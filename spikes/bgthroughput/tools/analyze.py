"""Summarise BGSpike CSVs: bytes moved while the app was in the background, and suspension gaps."""
import csv
import re
import sys
from pathlib import Path

MIB = 1 << 20


def summarise(path: Path) -> dict:
    rows = list(csv.DictReader(path.open()))
    mode = re.search(r"run-(\w+)-", path.name).group(1)
    background_at = next((float(r["t_seconds"]) for r in rows if r["note"] == "enter-background"), None)
    end = next((r for r in rows if r["note"].startswith("end ")), rows[-1])
    end_t, end_bytes = float(end["t_seconds"]), int(end["bytes"])
    bg_rows = [r for r in rows if background_at is not None and float(r["t_seconds"]) >= background_at]
    bytes_at_bg = int(next(r["bytes"] for r in rows if r["note"] == "enter-background")) if background_at else 0
    times = [float(r["t_seconds"]) for r in bg_rows]
    gaps = [b - a for a, b in zip(times, times[1:])]
    # Last time bytes increased while backgrounded, from samples taken by a live process.
    last_growth = None
    previous = bytes_at_bg
    for r in bg_rows:
        if r["state"] != "active" and int(r["bytes"]) > previous:
            last_growth = float(r["t_seconds"])
        previous = max(previous, int(r["bytes"]))
    events = sorted({re.sub(r"\{.*", "", r["note"])[:60] for r in rows if r["note"] and r["note"] not in ("enter-background", "enter-foreground") and not r["note"].startswith(("start ", "end "))})
    window = end_t - background_at if background_at else 0
    # Rate while the screen was locked, from the lock event the live process logged to the end.
    locked = next((r for r in rows if r["note"] == "device-locked"), None)
    locked_rate = None
    if locked and float(locked["t_seconds"]) < end_t:
        locked_s = end_t - float(locked["t_seconds"])
        locked_rate = round((end_bytes - int(locked["bytes"])) / MIB / locked_s, 2)
    return {
        "mode": mode,
        "background_s": round(window),
        "bg_MiB": round((end_bytes - bytes_at_bg) / MIB),
        "bg_MiBps": round((end_bytes - bytes_at_bg) / MIB / window, 2) if window else 0,
        "locked_MiBps": locked_rate,
        "longest_gap_s": round(max(gaps), 1) if gaps else None,
        "last_growth_s": last_growth,
        "events": "; ".join(events),
    }


for arg in sys.argv[1:]:
    s = summarise(Path(arg))
    print(" | ".join(f"{k}={v}" for k, v in s.items()))
