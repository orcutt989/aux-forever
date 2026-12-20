#!/usr/bin/env python3
"""One-shot full seed of auxForever history from AHledger RP Horde US.

Fetches every pricetable item's daily series and packs aux history lines.
Safe while WoW is running: use --fetch to build the seed file only.
Apply only when WoW is closed (--apply), or SavedVariables will be overwritten on logout.

Usage:
  python tools/seed_ahledger_history.py --fetch
  python tools/seed_ahledger_history.py --apply
  python tools/seed_ahledger_history.py --fetch --apply   # only if WoW is closed
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import re
import shutil
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

# Reuse packing / SV helpers from the outlier repair tool
sys.path.insert(0, str(Path(__file__).resolve().parent))
import repair_ahledger_outliers as r  # noqa: E402

SEED_PATH = Path(__file__).resolve().parent / "ahledger_rp_horde_seed.json"
# AHledger: 300 req/min per address (price history counts). Stay ~200/min.
REQUEST_GAP_S = 0.3
MAX_RETRIES = 8

def wow_running() -> bool:
    try:
        import subprocess

        out = subprocess.check_output(
            ["tasklist", "/FI", "IMAGENAME eq Wow.exe", "/NH"],
            text=True,
            stderr=subprocess.DEVNULL,
        )
        return "Wow.exe" in out
    except Exception:  # noqa: BLE001
        return False


def fetch_series_retry(item_id: int) -> list[dict]:
    last_err: Exception | None = None
    for attempt in range(MAX_RETRIES):
        try:
            return r.fetch_series(item_id)
        except urllib.error.HTTPError as e:
            last_err = e
            if e.code == 429:
                # Honor Retry-After when present; otherwise exponential backoff
                retry_after = e.headers.get("Retry-After") if e.headers else None
                wait = float(retry_after) if retry_after and str(retry_after).isdigit() else (5 * (2**attempt))
                print(f"  429 on {item_id}; sleeping {wait:.0f}s")
                time.sleep(wait)
                continue
            if e.code >= 500:
                time.sleep(1 + attempt)
                continue
            raise
        except Exception as e:  # noqa: BLE001
            last_err = e
            time.sleep(1 + attempt)
    raise RuntimeError(f"item {item_id}: {last_err}")


def build_seed(limit: int = 0) -> dict:
    print(f"market={r.MARKET}")
    print("fetching pricetable…")
    table = r.fetch_pricetable()
    ids = sorted(table.keys())
    if limit:
        ids = ids[:limit]
    eta_min = len(ids) * REQUEST_GAP_S / 60
    print(
        f"items={len(ids)} @ {REQUEST_GAP_S}s gap "
        f"(~{60 / REQUEST_GAP_S:.0f}/min, under AHledger 300/min; ETA ~{eta_min:.0f} min)"
    )
    today = r.day_of_date(dt.date.today())
    lines: dict[str, str] = {}
    empty = 0
    failed = 0
    for i, item_id in enumerate(ids, 1):
        try:
            series = fetch_series_retry(item_id)
            time.sleep(REQUEST_GAP_S)
            if not series:
                empty += 1
                continue
            lines[f"{item_id}:0"] = r.pack_history(series, today)
            if i % 100 == 0 or i == len(ids):
                print(f"  [{i}/{len(ids)}] packed={len(lines)} empty={empty} failed={failed}")
        except Exception as e:  # noqa: BLE001
            failed += 1
            print(f"  fail {item_id}: {e}")
            time.sleep(REQUEST_GAP_S)
    seed = {
        "market": r.MARKET,
        "faction": r.FACTION_KEY,
        "fetched_at": dt.datetime.now(dt.timezone.utc).isoformat(),
        "today": today,
        "count": len(lines),
        "empty": empty,
        "failed": failed,
        "lines": lines,
    }
    SEED_PATH.write_text(json.dumps(seed), encoding="utf-8")
    print(f"wrote seed {SEED_PATH} ({len(lines)} lines, {empty} empty, {failed} failed)")
    return seed


def apply_seed(sv: Path, seed: dict) -> int:
    if wow_running():
        print(
            "WoW is running — refusing to write SavedVariables.\n"
            "Quit the game fully, then re-run: python tools/seed_ahledger_history.py --apply",
            file=sys.stderr,
        )
        return 2
    if not sv.exists():
        print(f"missing {sv}", file=sys.stderr)
        return 1

    lines: dict[str, str] = seed["lines"]
    text = sv.read_text(encoding="utf-8", errors="surrogateescape")
    _, hist_start, hist_end = r.find_faction_history_span(text, r.FACTION_KEY)
    body = text[hist_start:hist_end]
    entries = {k: (s, e, v) for k, v, s, e in r.extract_history_entries(body)}

    backup = sv.with_suffix(sv.suffix + f".bak-fullseed-{dt.datetime.now():%Y%m%d-%H%M%S}")
    shutil.copy2(sv, backup)
    print(f"backup={backup}")

    # Replace existing :0 keys from the end; collect brand-new keys to append.
    new_body = body
    updated = 0
    created = 0
    for key, new_val in sorted(
        ((k, v) for k, v in lines.items() if k in entries),
        key=lambda kv: entries[kv[0]][0],
        reverse=True,
    ):
        start, end, _old = entries[key]
        old_seg = new_body[start:end]
        m = re.match(r'(\["' + re.escape(key) + r'"\]\s*=\s*")[^"]*(")', old_seg)
        if not m:
            continue
        replacement = m.group(1) + new_val + m.group(2)
        tail = old_seg[m.end() :]
        new_body = new_body[:start] + replacement + tail + new_body[end:]
        updated += 1

    missing = [k for k in lines if k not in entries]
    if missing:
        # insert before closing of history table (new_body is table interior)
        chunk = "".join(f'\n["{k}"] = "{lines[k]}",' for k in sorted(missing, key=lambda x: int(x.split(":")[0])))
        new_body = new_body + chunk
        created = len(missing)

    new_text = text[:hist_start] + new_body + text[hist_end:]
    sv.write_text(new_text, encoding="utf-8", errors="surrogateescape")
    print(f"applied seed: updated={updated} created={created} total_seed={len(lines)}")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--sv", type=Path, default=r.default_sv_path())
    ap.add_argument("--fetch", action="store_true", help="download + pack seed JSON (safe while playing)")
    ap.add_argument("--apply", action="store_true", help="write seed into SavedVariables (WoW must be closed)")
    ap.add_argument("--limit", type=int, default=0, help="limit items (testing)")
    ap.add_argument("--seed", type=Path, default=SEED_PATH)
    args = ap.parse_args()

    if not args.fetch and not args.apply:
        print("pass --fetch and/or --apply", file=sys.stderr)
        return 1

    seed = None
    if args.fetch:
        seed = build_seed(limit=args.limit)
    elif args.seed.exists():
        seed = json.loads(args.seed.read_text(encoding="utf-8"))
        print(f"loaded seed {args.seed} ({seed.get('count')} lines, fetched {seed.get('fetched_at')})")
    else:
        print(f"no seed at {args.seed}; run --fetch first", file=sys.stderr)
        return 1

    if args.apply:
        return apply_seed(args.sv, seed if seed is not None else json.loads(args.seed.read_text(encoding="utf-8")))
    print("fetch done — run --apply after you quit WoW.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
