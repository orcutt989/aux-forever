#!/usr/bin/env python3
"""Inspect auxForever SavedVariables structure around faction history."""
from __future__ import annotations

import re
from pathlib import Path

SV = Path(
    r"C:\Program Files (x86)\World of Warcraft\_forever_\WTF\Account"
    r"\80268612#2\SavedVariables\auxForever.lua"
)


def find_matching_brace(text: str, open_pos: int) -> int:
    depth = 0
    i = open_pos
    in_str = False
    while i < len(text):
        ch = text[i]
        if in_str:
            if ch == "\\":
                i += 2
                continue
            if ch == '"':
                in_str = False
            i += 1
            continue
        if ch == '"':
            in_str = True
            i += 1
            continue
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return i
        i += 1
    raise RuntimeError("unbalanced")


def child_keys(block: str, base_offset: int = 0) -> list[tuple[str, int]]:
    """Keys at depth 1 inside a `{...}` block (block includes braces)."""
    depth = 0
    i = 0
    in_str = False
    children = []
    while i < len(block):
        ch = block[i]
        if in_str:
            if ch == "\\":
                i += 2
                continue
            if ch == '"':
                in_str = False
            i += 1
            continue
        if ch == '"':
            in_str = True
            i += 1
            continue
        if ch == "{":
            depth += 1
            i += 1
            continue
        if ch == "}":
            depth -= 1
            i += 1
            continue
        if depth == 1:
            km = re.match(r'\["([^"]+)"\]\s*=\s*', block[i:])
            if km:
                children.append((km.group(1), base_offset + i))
                i += km.end()
                continue
        i += 1
    return children


def main() -> None:
    text = SV.read_text(encoding="utf-8", errors="surrogateescape")
    print("bytes", len(text), "mtime-size-ok")

    print("\n== keys ==")
    for m in re.finditer(r'\["([^"]+)"\]\s*=\s*\{', text):
        k = m.group(1)
        if "CAMWOW" in k or k in {"faction", "account", "character", "realm"}:
            print(f"  {k!r} @ {m.start()}")

    for faction_key in re.findall(r'\["(CAMWOW[^"]+\|Horde)"\]', text):
        print(f"\n== block {faction_key!r} ==")
        m = re.search(r'\["' + re.escape(faction_key) + r'"\]\s*=\s*\{', text)
        block_open = text.find("{", m.start())
        block_close = find_matching_brace(text, block_open)
        block = text[block_open : block_close + 1]
        kids = child_keys(block, block_open)
        print(" children:", [k for k, _ in kids])
        hm = re.search(r'\["history"\]\s*=\s*\{', block)
        if not hm:
            print("  NO history")
            continue
        h_open = block.find("{", hm.start())
        h_close = find_matching_brace(block, h_open)
        history = block[h_open : h_close + 1]
        keys = re.findall(r'\["([^"]+)"\]\s*=\s*"([^"]*)"', history)
        print(f"  history entries={len(keys)} sublen={len(history)}")
        for want in ("2589:0", "4306:0", "2802:0"):
            vals = [v for k, v in keys if k == want]
            if vals:
                print(f"  {want}: {vals[0][:90]}")
            else:
                print(f"  {want}: MISSING")
        # sample ages: count how many look seeded (day 2077x with many @)
        seeded = sum(1 for _, v in keys if v.startswith("2077") and v.count("@") >= 3)
        scanned = sum(1 for _, v in keys if v.startswith("2077") and "#0#" not in v)
        print(f"  looks_seeded(~3+points)={seeded}")


if __name__ == "__main__":
    main()
