#!/usr/bin/env python3
"""Sanity-check gsCombatStats/gscsui.menu for click-stealing overlaps.

EE .menu 的声明顺序就是 z 序，也决定谁先吃到鼠标。一个元素哪怕 text lua 返回空串、
什么都不画，它仍然占着自己的 area 并把点击吃掉。所以「队员名 / 列头 / 图例 / 视图按钮
点不动」这类问题几乎都是某个后声明的元素压在可点区域上。

用法：
    python scripts/check_gscs_menu.py            # 只报告
    python scripts/check_gscs_menu.py --strict   # 有严重遮挡就退出码 1

判定：一个带 action 的元素，若其 area 被后面声明的元素覆盖超过 50%，判为严重；
有覆盖但不到 50% 只提示（正常布局里相邻元素的边角重叠是允许的）。
"""
import argparse
import io
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MENU = os.path.join(ROOT, "gsCombatStats", "menu", "gscsui.menu")

TYPES = {"label", "text", "button", "image", "frame", "progressbar", "slider",
         "scrollbar", "edit", "list", "worldmap", "actionbar"}


def parse(path):
    lines = io.open(path, encoding="utf-8-sig").read().splitlines()
    els, cur = [], None
    for lineno, raw in enumerate(lines, 1):
        stripped = raw.strip()
        if raw.startswith("\t") and not raw.startswith("\t\t") and stripped in TYPES:
            cur = {"type": stripped, "line": lineno, "area": None,
                   "action": "", "actionAlt": "", "name": ""}
            els.append(cur)
            continue
        if cur is not None and raw.startswith("\t\t"):
            key, _, rest = stripped.partition(" ")
            if key == "area":
                vals = rest.split()
                if len(vals) >= 4:
                    try:
                        cur["area"] = tuple(int(v) for v in vals[:4])
                    except ValueError:
                        pass
            elif key in ("name", "action", "actionAlt"):
                cur[key] = rest.strip().strip('"')
        elif cur is not None and raw.startswith("\t}") and stripped == "}":
            cur = None
    return lines, els


def area_of(rect):
    return max(0, rect[2]) * max(0, rect[3])


def inter(a, b):
    x1, y1 = max(a[0], b[0]), max(a[1], b[1])
    x2, y2 = min(a[0] + a[2], b[0] + b[2]), min(a[1] + a[3], b[1] + b[3])
    if x2 <= x1 or y2 <= y1:
        return 0
    return (x2 - x1) * (y2 - y1)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--strict", action="store_true", help="fail when an action element is mostly covered")
    args = ap.parse_args()

    lines, els = parse(MENU)
    text = "\n".join(lines)
    problems = 0

    if text.count("{") != text.count("}"):
        print("ERROR: 大括号不配平 {=%d }=%d" % (text.count("{"), text.count("}")))
        problems += 1

    actions = [e for e in els if (e["action"] or e["actionAlt"]) and e["area"]]
    worst = 0
    for idx, e in enumerate(els):
        if e not in actions:
            continue
        total = area_of(e["area"])
        if not total:
            continue
        cover, who = 0, []
        for j in range(idx + 1, len(els)):
            o = els[j]
            if not o["area"]:
                continue
            a = inter(e["area"], o["area"])
            if a:
                cover += a
                who.append("L%d %s %s" % (o["line"], o["type"], o["area"]))
        pct = min(100, round(100.0 * cover / total))
        worst = max(worst, pct)
        if pct >= 50:
            problems += 1
            print("BLOCKED %3d%%  L%-4d %-6s %-22s %s  (action %s)" % (
                pct, e["line"], e["type"], str(e["area"]),
                e["name"] or "-", (e["action"] or e["actionAlt"])[:40]))
            for w in who:
                print("        covered by " + w)
        elif pct > 0:
            print("note    %3d%%  L%-4d %s %s" % (pct, e["line"], e["type"], e["area"]))

    print("menu OK (%d elements, %d clickable, worst overlap %d%%)" % (len(els), len(actions), worst))
    if problems and args.strict:
        raise SystemExit(1)


if __name__ == "__main__":
    main()