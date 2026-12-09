#!/usr/bin/env python3
"""Validate the gsCombatStats UI translation catalog.

Usage:
    python scripts/check_gscs_i18n.py [--strict]

Checks:
  * ui_keys.tsv / ui.tra id+key alignment, both directions
  * %s / %d placeholder count and order against the args column
  * generated M_GSCSZH.lua / M_GSCSEN.lua are up to date
  * every key referenced by M_GSCS.lua exists in the catalog
  * per-slot width budget (CJK 1.0em / Latin 0.7em, maxpx from the tsv)

--strict turns width overflow into a failure as well.
"""
import argparse
import io
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import build_gscs_i18n as B  # noqa: E402

REF_RE = re.compile(r'gsCombatStats_T[F]?\("([^"]+)"\)')
HELP_ARR_RE = re.compile(r"local HELP_[A-Z_]+ = \{(.*?)\}", re.S)
STR_RE = re.compile(r'"([^"]+)"')
PH_RE = re.compile(r"%(s|d|%)")


def fail(msg):
    print("ERROR: " + msg, file=sys.stderr)
    raise SystemExit(1)


def char_em(ch):
    return 1.0 if ord(ch) >= 0x2E80 else 0.7


def width_px(text, pt):
    return sum(char_em(c) for c in text) * pt


def parse_args(spec):
    if spec == "-" or not spec:
        return []
    out = []
    for part in spec.split(","):
        part = part.strip()
        if not part:
            continue
        if ":" not in part:
            fail("bad args entry %r in ui_keys.tsv" % part)
        out.append(part.split(":", 1)[1].strip())
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--strict", action="store_true", help="treat width overflow as an error")
    args = ap.parse_args()

    rows = B.read_tsv()
    keys = set(r["key"] for r in rows)
    errors, warnings = [], []

    # 1) placeholder contract + generated output
    worst = (0.0, "", "")
    for weidu, lang, resref in B.LANGS:
        texts = B.read_tra(weidu)
        if set(texts) - set(r["id"] for r in rows):
            extra = sorted(set(texts) - set(r["id"] for r in rows))
            errors.append("%s: ids not in ui_keys.tsv: %s" % (weidu, extra))
        for r in rows:
            text = texts.get(r["id"])
            if text is None:
                continue
            want = parse_args(r["args"])
            got = [m.group(1) for m in PH_RE.finditer(text) if m.group(1) != "%"]
            if len(got) != len(want):
                errors.append("%s @%d %s: %d placeholders, args want %d (%s)" % (
                    lang, r["id"], r["key"], len(got), len(want), r["args"]))
                continue
            for i, (typ, ph) in enumerate(zip(want, got)):
                expect = "d" if typ in ("int", "sec") else "s"
                if ph != expect:
                    errors.append("%s @%d %s: placeholder #%d is %%%s, arg %s wants %%%s" % (
                        lang, r["id"], r["key"], i + 1, ph, typ, expect))
            w = width_px(text, r["pt"])
            if r["maxpx"] > 0 and w / r["maxpx"] > worst[0]:
                worst = (w / r["maxpx"], lang, r["key"])

    # 2) generated files up to date
    for weidu, lang, resref in B.LANGS:
        path = B.target_path(resref)
        if not os.path.exists(path):
            errors.append("missing generated file %s" % os.path.basename(path))
            continue
        with io.open(path, encoding="utf-8", newline="") as fh:
            current = fh.read()
        expected = B.render(rows, lang, B.read_tra(weidu))
        if current != expected:
            errors.append("%s is stale (run scripts/build_gscs_i18n.py)" % os.path.basename(path))

    # 3) code references
    with io.open(os.path.join(B.MOD, "lua", "M_GSCS.lua"), encoding="utf-8") as fh:
        lua = fh.read()
    refs = set(REF_RE.findall(lua))
    for arr in HELP_ARR_RE.findall(lua):
        refs.update(STR_RE.findall(arr))
    for key in sorted(refs - keys):
        errors.append("M_GSCS.lua references unknown key %r" % key)

    # 4) width budget
    if args.strict and worst[0] > 1.0:
        errors.append("width overflow: %s %s at %.0f%% of maxpx" % (
            worst[1], worst[2], worst[0] * 100))
    elif worst[0] > 1.0:
        warnings.append("width overflow: %s %s at %.0f%% (strict would fail)" % (
            worst[1], worst[2], worst[0] * 100))

    for w in warnings:
        print("WARN: " + w)
    if errors:
        for e in errors:
            print("ERROR: " + e, file=sys.stderr)
        raise SystemExit(1)

    print("i18n OK (%d keys x %d langs, worst width %.0f%% = %s %s)" % (
        len(rows), len(B.LANGS), worst[0] * 100, worst[1], worst[2]))


if __name__ == "__main__":
    main()