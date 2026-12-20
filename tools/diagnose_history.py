#!/usr/bin/env python3
import datetime as dt
import re
from pathlib import Path

import repair_ahledger_outliers as r

text = Path(r.default_sv_path()).read_text(encoding="utf-8", errors="surrogateescape")
print("bytes", len(text))
print("brace_delta", text.count("{") - text.count("}"))

# tooltip settings near account
for m in re.finditer(r'\["(tooltip|value|daily|usually)"\]\s*=\s*([^\n,]+)', text):
    print("kv", m.group(1), m.group(2).strip()[:80])

fs, hs, he = r.find_faction_history_span(text, r.FACTION_KEY)
body = text[hs:he]
entries = r.extract_history_entries(body)
print("history_entries", len(entries))
print("today", r.day_of_date(dt.date.today()))

for want in ["2589:0", "2802:0", "4306:0", "6519:0", "2770:0"]:
    hit = next((e for e in entries if e[0] == want), None)
    if not hit:
        print(want, "MISSING")
        continue
    k, v, s, e = hit
    rec = r.parse_history_line(v)
    latest = r.day_price(rec) or (rec["points"][0]["value"] if rec["points"] else None)
    print(
        want,
        "latest",
        latest,
        "usual",
        r.compute_usual(rec),
        "pts",
        len(rec["points"]),
        "day",
        rec["day"],
        "raw",
        v[:100],
    )

# how many have neither today nor points?
emptyish = 0
for k, v, s, e in entries:
    rec = r.parse_history_line(v)
    if not rec:
        emptyish += 1
        continue
    latest = r.day_price(rec) or (rec["points"][0]["value"] if rec["points"] else None)
    if not latest:
        emptyish += 1
print("no_latest", emptyish)

# faction keys present
for m in re.finditer(r'\["(CAMWOW[^"]+)"\]\s*=\s*\{', text):
    print("faction", m.group(1))
