#!/usr/bin/env python3
"""Merge AHledger seed into the live faction history after a Full scan.

Keeps today's low/market/units from the live SV (from your scan) when present,
and fills/replaces past points from the seed so Sniper usuals have depth.

Safe only while WoW is closed.
"""

from __future__ import annotations

import datetime as dt
import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

import repair_ahledger_outliers as r

SEED_PATH = Path(__file__).resolve().parent / "ahledger_rp_horde_seed.json"
MAX_POINTS = 14


def wow_running() -> bool:
    try:
        out = subprocess.check_output(
            ["tasklist", "/FI", "IMAGENAME eq Wow.exe", "/NH"],
            text=True,
            stderr=subprocess.DEVNULL,
        )
        return "Wow.exe" in out
    except Exception:  # noqa: BLE001
        return False


def merge_line(live_raw: str | None, seed_raw: str, today: int) -> str:
    seed = r.parse_history_line(seed_raw)
    if not seed:
        raise ValueError("bad seed line")
    live = r.parse_history_line(live_raw) if live_raw else None

    # Build past points from seed (all seed days as points, newest first)
    seed_days = list(seed["points"])
    if seed.get("market") or seed.get("low"):
        seed_days.insert(
            0,
            {
                "day": seed["day"],
                "value": seed.get("market") or seed.get("low"),
                "units": seed.get("units") or 1,
            },
        )

    live_today_price = r.day_price(live) if live else None
    live_day = live["day"] if live else today

    if live and live_today_price and live.get("units"):
        # Keep live today; use seed days older than live today as points
        points = []
        for p in seed_days:
            if p["day"] < live_day and p.get("value"):
                points.append(p)
            if len(points) >= MAX_POINTS:
                break
        # If seed had nothing older, keep live points that aren't poison outliers vs seed
        if len(points) < 3 and live.get("points"):
            for p in live["points"]:
                if p.get("value") and p["day"] < live_day:
                    points.append(p)
                if len(points) >= MAX_POINTS:
                    break
        parts = [f"{p['day']}@{p['value']}@{max(1, p.get('units') or 1)}" for p in points[:MAX_POINTS]]
        low = live.get("low") or live_today_price
        market = live.get("market") or live_today_price
        units = live.get("units") or 1
        return f"{live_day}#{low}#{market}#{units}#{';'.join(parts)}"

    # No trustworthy live today: use seed pack for today number
    return r.pack_history(
        [
            {
                "day": p["day"],
                "value": p["value"],
                "low": p["value"],
                "units": max(1, p.get("units") or 1),
            }
            for p in reversed(seed_days)
            if p.get("value")
        ],
        today,
    )


def main() -> int:
    if wow_running():
        print("WoW is running — quit first", file=sys.stderr)
        return 2
    if not SEED_PATH.exists():
        print(f"missing seed {SEED_PATH}", file=sys.stderr)
        return 1

    seed = json.loads(SEED_PATH.read_text(encoding="utf-8"))
    lines: dict[str, str] = seed["lines"]
    sv = r.default_sv_path()
    text = sv.read_text(encoding="utf-8", errors="surrogateescape")
    _, hist_start, hist_end = r.find_faction_history_span(text, r.FACTION_KEY)
    body = text[hist_start:hist_end]
    entries = {k: (s, e, v) for k, v, s, e in r.extract_history_entries(body)}

    today = r.day_of_date(dt.date.today())
    repairs: dict[str, str] = {}
    for key, seed_raw in lines.items():
        live_raw = entries[key][2] if key in entries else None
        live = r.parse_history_line(live_raw) if live_raw else None
        live_pts = len(live["points"]) if live else 0
        # Always merge: ensure >=3 complete past days from seed when seed is deeper
        seed_rec = r.parse_history_line(seed_raw)
        seed_depth = len(seed_rec["points"]) + (1 if r.day_price(seed_rec) else 0)
        if live and live_pts >= 3 and seed_depth <= live_pts + (1 if r.day_price(live) else 0):
            # live already as deep or deeper — still refresh if live usual looks empty
            continue
        try:
            repairs[key] = merge_line(live_raw, seed_raw, today)
        except Exception as e:  # noqa: BLE001
            print(f"skip {key}: {e}")

    print(f"faction={r.FACTION_KEY}")
    print(f"seed={len(lines)} live_entries={len(entries)} to_merge={len(repairs)}")
    if not repairs:
        print("nothing to merge")
        return 0

    backup = sv.with_suffix(sv.suffix + f".bak-relegate-{dt.datetime.now():%Y%m%d-%H%M%S}")
    shutil.copy2(sv, backup)
    print(f"backup={backup}")

    new_body = body
    for key, new_val in sorted(
        ((k, v) for k, v in repairs.items() if k in entries),
        key=lambda kv: entries[kv[0]][0],
        reverse=True,
    ):
        start, end, _old = entries[key]
        old_seg = new_body[start:end]
        m = re.match(r'(\["' + re.escape(key) + r'"\]\s*=\s*")[^"]*(")', old_seg)
        if not m:
            continue
        replacement = m.group(1) + new_val + m.group(2) + old_seg[m.end() :]
        new_body = new_body[:start] + replacement + new_body[end:]

    missing = [k for k in repairs if k not in entries]
    if missing:
        chunk = "".join(
            f'\n["{k}"] = "{repairs[k]}",'
            for k in sorted(missing, key=lambda x: int(x.split(":")[0]))
        )
        new_body = new_body + chunk

    sv.write_text(text[:hist_start] + new_body + text[hist_end:], encoding="utf-8", errors="surrogateescape")
    print(f"merged={len(repairs) - len(missing)} created={len(missing)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
