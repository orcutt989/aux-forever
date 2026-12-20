#!/usr/bin/env python3
"""Repair poisoned auxForever history days from AHledger RP Horde US.

Finds items whose local usual/today price is far above AHledger's 7d/30d median,
fetches that item's daily series, and rewrites only those history lines.

Usage:
  python tools/repair_ahledger_outliers.py --dry-run
  python tools/repair_ahledger_outliers.py --apply

Close WoW before --apply (SavedVariables are overwritten on logout).
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import re
import shutil
import sys
import time
import urllib.request
from pathlib import Path

MARKET = "forever.rp.horde.us"
API = "https://api.ahledger.com"
FACTION_KEY = "CAMWOW US2 Realm 11 RP|Horde"

# aux usual (or today market) must be at least this many times the AHledger ref
RATIO = 3.0  # aux >= 3x AHledger median (or local usual) counts as poisoned
# and at least this many copper absolute gap (ignore tiny noise)
MIN_GAP = 500  # 5 silver
# never treat as outlier below this aux price unless ratio is extreme
MIN_AUX_COPPER = 1000  # 10 silver
MAX_POINTS = 14
HALF_LIFE = 7.0
REQUEST_GAP_S = 0.05  # stay well under 300/min


def day_number_of(year: int, month: int, day: int) -> int:
    """Match aux.core.history day_number_of (Howard Hinnant days_from_civil)."""
    if month <= 2:
        year -= 1
    era = year // 400
    yoe = year - era * 400
    doy = (153 * (month + (-3 if month > 2 else 9)) + 2) // 5 + day - 1
    doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    return era * 146097 + doe - 719468


def day_of_date(d: dt.date) -> int:
    return day_number_of(d.year, d.month, d.day)


def money(c: int | None) -> str:
    if c is None:
        return "?"
    c = int(c)
    g, c = divmod(c, 10000)
    s, c = divmod(c, 100)
    parts = []
    if g:
        parts.append(f"{g}g")
    if s or g:
        parts.append(f"{s}s")
    parts.append(f"{c}c")
    return " ".join(parts)


def http_get(url: str, timeout: float = 30.0) -> bytes:
    req = urllib.request.Request(
        url,
        headers={
            "User-Agent": "aux-forever-outlier-repair/1.0",
            "Accept": "*/*",
        },
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.read()


def fetch_pricetable() -> dict[int, dict]:
    text = http_get(f"{API}/v1/pricetable/{MARKET}").decode("utf-8", "replace")
    rows: dict[int, dict] = {}
    for i, line in enumerate(text.splitlines()):
        if i == 0:
            continue
        parts = line.split(":")
        if len(parts) < 9:
            continue
        try:
            item_id = int(parts[0])
        except ValueError:
            continue

        def num(p: str) -> int | None:
            return int(p) if p != "" else None

        rows[item_id] = {
            "median": num(parts[1]),
            "min": num(parts[2]),
            "qty": num(parts[3]),
            "median7d": num(parts[4]),
            "median30d": num(parts[5]),
            "low30d": num(parts[6]),
            "high30d": num(parts[7]),
        }
    return rows


def fetch_series(item_id: int) -> list[dict]:
    raw = http_get(f"{API}/v1/prices/{MARKET}/{item_id}?range=30d")
    data = json.loads(raw.decode("utf-8"))
    series = data.get("series") or []
    # collapse to one point per UTC calendar day (keep last / prefer higher qty)
    by_day: dict[dt.date, dict] = {}
    for pt in series:
        t = dt.datetime.fromisoformat(pt["t"].replace("Z", "+00:00")).date()
        med = pt.get("median")
        mn = pt.get("min")
        qty = pt.get("quantity") or 0
        if med is None and mn is None:
            continue
        value = med if med is not None else mn
        prev = by_day.get(t)
        if prev is None or qty >= prev["units"]:
            by_day[t] = {
                "date": t,
                "day": day_of_date(t),
                "value": int(value),
                "low": int(mn if mn is not None else value),
                "units": int(qty) if qty else 1,
            }
    return sorted(by_day.values(), key=lambda x: x["day"])


def parse_history_line(s: str) -> dict | None:
    # day#low#market#units#points
    m = re.match(r"^(\d+)#(\d*)#(\d*)#(\d*)#(.*)$", s)
    if not m:
        return None
    day = int(m.group(1))
    low = int(m.group(2)) if m.group(2) else None
    market = int(m.group(3)) if m.group(3) else None
    units = int(m.group(4)) if m.group(4) else None
    points = []
    rest = m.group(5)
    if rest:
        for part in rest.split(";"):
            if not part:
                continue
            pm = re.match(r"^(\d+)@(\d*)@(\d*)$", part)
            if not pm:
                continue
            points.append(
                {
                    "day": int(pm.group(1)),
                    "value": int(pm.group(2)) if pm.group(2) else None,
                    "units": int(pm.group(3)) if pm.group(3) else None,
                }
            )
    return {"day": day, "low": low, "market": market, "units": units, "points": points}


def day_price(rec: dict) -> int | None:
    if rec.get("market") is not None:
        return rec["market"]
    return rec.get("low")


def compute_usual(rec: dict) -> int | None:
    points = [p for p in rec["points"] if p.get("value")]
    if not points:
        return day_price(rec)
    newest = points[0]["day"]
    weighted = []
    total = 0.0
    for p in points:
        w = 0.5 ** ((newest - p["day"]) / HALF_LIFE)
        total += w
        weighted.append((p["value"], w))
    if total <= 0:
        return points[0]["value"]
    weighted = [(v, w / total) for v, w in weighted]
    weighted.sort(key=lambda x: x[0])
    acc = 0.0
    for v, w in weighted:
        acc += w
        if acc >= 0.5 - 1e-9:
            return v
    return weighted[-1][0]


def pack_history(days: list[dict], today: int) -> str:
    """Pack AHledger daily points into an aux history line."""
    if not days:
        raise ValueError("empty series")
    days = sorted(days, key=lambda x: x["day"])
    if len(days) > MAX_POINTS + 1:
        days = days[-(MAX_POINTS + 1) :]
    newest = days[-1]
    if newest["day"] >= today:
        past = list(reversed(days[:-1]))[:MAX_POINTS]
        parts = [f"{p['day']}@{p['value']}@{max(1, p['units'])}" for p in past]
        return (
            f"{today}#{newest['low']}#{newest['value']}#{max(1, newest['units'])}"
            f"#{';'.join(parts)}"
        )
    # AHledger behind local today: keep all days as complete past points
    points = list(reversed(days))[:MAX_POINTS]
    parts = [f"{p['day']}@{p['value']}@{max(1, p['units'])}" for p in points]
    return f"{today}####{';'.join(parts)}"

def find_faction_history_span(text: str, faction_key: str) -> tuple[int, int, int]:
    """Return (faction_start, history_table_content_start, history_table_content_end)."""
    faction_re = re.compile(r'\["' + re.escape(faction_key) + r'"\]\s*=\s*\{')
    fm = faction_re.search(text)
    if not fm:
        raise SystemExit(f"faction block not found: {faction_key}")
    hist_re = re.compile(r'\["history"\]\s*=\s*\{')
    hm = hist_re.search(text, fm.end())
    if not hm:
        raise SystemExit("history table not found under faction")
    # find matching closing brace for history table
    i = hm.end()
    depth = 1
    while i < len(text) and depth:
        ch = text[i]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
        i += 1
    # content is inside the braces
    return fm.start(), hm.end(), i - 1


def extract_history_entries(history_body: str) -> list[tuple[str, str, int, int]]:
    """List of (key, value, start, end) absolute to history_body."""
    entries = []
    for m in re.finditer(r'\["(\d+:\d+)"\]\s*=\s*"([^"]*)"\s*,?', history_body):
        entries.append((m.group(1), m.group(2), m.start(), m.end()))
    return entries


def is_outlier(aux_price: int | None, ref: int | None, ratio: float) -> bool:
    if aux_price is None or aux_price < MIN_AUX_COPPER:
        return False
    if ref is None or ref <= 0:
        return False
    if aux_price - ref < MIN_GAP:
        return False
    return aux_price >= ref * ratio


def default_sv_path() -> Path:
    return Path(
        r"C:\Program Files (x86)\World of Warcraft\_forever_\WTF\Account"
        r"\80268612#2\SavedVariables\auxForever.lua"
    )


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--sv", type=Path, default=default_sv_path())
    ap.add_argument("--dry-run", action="store_true", help="report only (default)")
    ap.add_argument("--apply", action="store_true", help="write repairs into SavedVariables")
    ap.add_argument("--ratio", type=float, default=RATIO)
    ap.add_argument("--limit", type=int, default=0, help="max items to repair (0=all)")
    args = ap.parse_args()
    ratio = args.ratio
    dry = not args.apply

    if not args.sv.exists():
        print(f"missing SavedVariables: {args.sv}", file=sys.stderr)
        return 1

    print(f"market={MARKET}")
    print(f"sv={args.sv}")
    print("fetching AHledger pricetable…")
    table = fetch_pricetable()
    print(f"pricetable items={len(table)}")

    text = args.sv.read_text(encoding="utf-8", errors="surrogateescape")
    _, hist_start, hist_end = find_faction_history_span(text, FACTION_KEY)
    body = text[hist_start:hist_end]
    entries = extract_history_entries(body)
    print(f"aux history entries={len(entries)}")

    today = day_of_date(dt.date.today())
    candidates = []
    for key, raw, start, end in entries:
        item_id_s, ending = key.split(":", 1)
        item_id = int(item_id_s)
        # AHledger is plain item ids; do not overwrite random-suffix gear keys
        if ending != "0":
            continue
        rec = parse_history_line(raw)
        if not rec:
            continue
        usual = compute_usual(rec)
        today_p = day_price(rec)
        aux_price = max(x for x in (usual, today_p) if x is not None) if (
            usual or today_p
        ) else None
        if aux_price is None:
            continue
        row = table.get(item_id)
        ref = None
        if row:
            ref = row.get("median7d") or row.get("median30d") or row.get("median")
        # all observed day values (today + past points)
        day_vals = [p["value"] for p in rec["points"] if p.get("value")]
        if today_p:
            day_vals.append(today_p)
        if usual:
            day_vals.append(usual)
        peak = max(day_vals) if day_vals else None
        floor = min(day_vals) if day_vals else None

        poisoned_today = is_outlier(today_p, ref, ratio)
        poisoned_usual = is_outlier(usual, ref, ratio)
        poisoned_peak = is_outlier(peak, ref, ratio)
        # local inconsistency: a stored day wildly above the cheapest day.
        # Use a stricter 10x bar so normal market swings are not rewritten.
        poisoned_local = (
            peak is not None
            and floor is not None
            and floor > 0
            and peak >= floor * max(ratio, 10.0)
            and peak - floor >= MIN_GAP
            and peak >= 10000  # at least 1g peak
        )
        # today far above multi-day usual (usual still sane)
        poisoned_today_vs_usual = (
            today_p is not None
            and usual is not None
            and usual > 0
            and today_p >= usual * ratio
            and today_p - usual >= MIN_GAP
            and today_p >= MIN_AUX_COPPER
        )
        if not (
            poisoned_today
            or poisoned_usual
            or poisoned_peak
            or poisoned_local
            or poisoned_today_vs_usual
        ):
            continue
        if poisoned_local or poisoned_today_vs_usual:
            why = "local"
        else:
            why = "ahl"
        candidates.append(
            {
                "key": key,
                "item_id": item_id,
                "raw": raw,
                "start": start,
                "end": end,
                "usual": usual,
                "today": today_p,
                "ref": ref,
                "aux_price": peak or aux_price,
                "why": why,
            }
        )

    candidates.sort(key=lambda c: c["aux_price"], reverse=True)
    if args.limit:
        candidates = candidates[: args.limit]
    print(f"outliers={len(candidates)} (ratio>={ratio}x AHledger median)")
    for c in candidates[:25]:
        print(
            f"  {c['key']:12} aux={money(c['aux_price']):12} "
            f"usual={money(c['usual']):12} today={money(c['today']):12} "
            f"ahl={money(c['ref']):12} ({c['why']})"
        )
    if len(candidates) > 25:
        print(f"  … {len(candidates) - 25} more")

    if dry:
        print("dry-run only; pass --apply after closing WoW to write.")
        return 0

    repairs: dict[str, str] = {}
    failed = 0
    for i, c in enumerate(candidates, 1):
        try:
            series = fetch_series(c["item_id"])
            time.sleep(REQUEST_GAP_S)
            if len(series) < 1:
                print(f"skip {c['key']}: empty AHledger series")
                failed += 1
                continue
            if len(series) < 3:
                # still better than poison; pad nothing, sniper may stay thin
                pass
            new_line = pack_history(series, today)
            repairs[c["key"]] = new_line
            print(
                f"[{i}/{len(candidates)}] {c['key']}: "
                f"{money(c['aux_price'])} -> {len(series)} days "
                f"(newest {money(series[-1]['value'])})"
            )
        except Exception as e:  # noqa: BLE001
            print(f"fail {c['key']}: {e}")
            failed += 1

    if not repairs:
        print("nothing to write")
        return 1

    backup = args.sv.with_suffix(args.sv.suffix + f".bak-{dt.datetime.now():%Y%m%d-%H%M%S}")
    shutil.copy2(args.sv, backup)
    print(f"backup={backup}")

    # rebuild history body with replacements
    # work from end so offsets stay valid
    new_body = body
    key_to_entry = {k: (s, e, v) for k, v, s, e in entries}
    for key, new_val in sorted(
        repairs.items(), key=lambda kv: key_to_entry[kv[0]][0], reverse=True
    ):
        start, end, _old = key_to_entry[key]
        # replace the quoted value only
        # entry matches full ["key"] = "value",
        old_seg = new_body[start:end]
        m = re.match(r'(\["' + re.escape(key) + r'"\]\s*=\s*")[^"]*(")', old_seg)
        if not m:
            print(f"could not rewrite {key}")
            continue
        replacement = m.group(1) + new_val + m.group(2)
        # preserve trailing comma/whitespace from old_seg after the closing quote
        tail = old_seg[m.end() :]
        new_body = new_body[:start] + replacement + tail + new_body[end:]

    new_text = text[:hist_start] + new_body + text[hist_end:]
    args.sv.write_text(new_text, encoding="utf-8", errors="surrogateescape")
    print(f"wrote {len(repairs)} repairs ({failed} failed)")
    print("start WoW (or /reload if already up after a clean exit) and re-check Sniper.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
