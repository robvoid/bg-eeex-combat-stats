#!/usr/bin/env python3
"""Validate that every file copied into override by gsCombatStats has an
8-character-or-shorter resref (basename without extension).

Usage:
    python scripts/check_gscs_resrefs.py

Why: the engine addresses override resources by CResRef, which is a fixed
8-byte field. A longer basename is silently unreachable through resref APIs
(EEex_Resource_Load2DA, Infinity_DoFile, ...), and only works if the mod
falls back to reading the file from disk with io. 0.18.1 hit this with
M_GSCS_I18N_zh_CN.lua; the balance whitelist hit it again with
gsdmg_allow.2da.
"""
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MOD = os.path.join(ROOT, "gsCombatStats")

COPY_RE = re.compile(r"^\s*(COPY|COPY_LARGE)\s+~([^~]+)~\s+~([^~]+)~", re.I)


def main():
    errors = []
    checked = 0
    for dirpath, _, files in os.walk(MOD):
        for name in files:
            if not name.lower().endswith((".tpa", ".tp2")):
                continue
            path = os.path.join(dirpath, name)
            with open(path, encoding="utf-8-sig") as fh:
                for lineno, line in enumerate(fh, 1):
                    m = COPY_RE.match(line)
                    if not m:
                        continue
                    src_rel, dst = m.group(2), m.group(3)
                    src = os.path.join(ROOT, src_rel.replace("/", os.sep))
                    if not os.path.isfile(src):
                        errors.append("%s:%d: source not found: %s" % (name, lineno, src_rel))
                        continue
                    if dst.replace("\\", "/").rstrip("/").lower() == "override":
                        resref = os.path.splitext(os.path.basename(src_rel))[0]
                    else:
                        resref = os.path.splitext(os.path.basename(dst))[0]
                    checked += 1
                    if len(resref) > 8:
                        errors.append("%s:%d: resref %r is %d chars (max 8): %s" % (
                            name, lineno, resref, len(resref), src_rel))

    if errors:
        for e in errors:
            print("ERROR: " + e, file=sys.stderr)
        raise SystemExit(1)
    print("resref OK (%d override copies, all <= 8 chars)" % checked)


if __name__ == "__main__":
    main()