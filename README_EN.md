# gsCombatStats — Combat Statistics & Overkill Balancing

[简体中文](README.md) ｜ English

An EEex plugin for Baldur's Gate II: Enhanced Edition / EET; two components, install either or both:

- **Component 1 · Combat statistics**: what each party member dealt, took and healed, with a live panel
  (**F8**), per-save totals, and damage-per-round (DPR) peaks and graphs.
- **Component 2 · Overkill balancing**: pulls "X% of max HP", "set HP to 1" and "one hit for thousands"
  damage from overpowered mods back to sane numbers, with a whitelist so scripted kills and special
  abilities pass through untouched.

> Version **0.91.1** ｜ requires **BG2EE 2.6.6 / 2.7.3 or EET** + **EEex** (verified against v1.3.1; must launch via `InfinityLoader.exe`)

---

## Installation

1. Copy the whole `gsCombatStats/` folder into your game root (next to `dialog.tlk` and `chitin.key`).
2. Rename any WeiDU executable to `setup-gsCombatStats.exe` and put it in the game root as well.
3. Run it and pick components (component 2 asks you to choose a damage cap).

**Component 2 needs Component 1 first**: the nerf code lives in component 1's `M_GSCS.lua`; component 2
only ships the whitelist `gsdmg_ok.2da` and the cap `gsnerf.2da`. With only component 1 installed there is
no `gsnerf.2da`, so nerfing switches itself off — **component 1 alone is pure statistics**.

To check it worked, look for a successful install line in `weidu.log` and for `M_GSCS.lua` / `gscsui.menu`
in `override/` (WeiDU's exit code alone is not reliable). Make sure the game starts through
`InfinityLoader.exe` first — without EEex running, this mod does nothing.

---

## Component 1: Combat statistics

**F8** opens / closes the panel; **F9** appends the latest battle's per-event records to
`gsCombatStats_events.tsv` in the game folder (Shift+F9 dumps a text snapshot to the EEex console;
F10 / F11 are unused).

**F9 event export**: TSV with English headers
`seq battle round t tick kind member target dtype value raw hp_before hp_after res wall`.
Every effect yields a `dmg` row (plus a `taken` row when the target is on your side); healing is
merged into one row per member per 6-second round; summons are credited to their owner with
`summon` as the type; resources are recorded as resref only. Pressing F9 again appends only new
events; loading a save or returning to the main menu clears the in-memory export cursor.

**Main panel**

<img src="docs/main_panel.png" alt="Stats panel, Total view">

One row per member: **Output** (the member plus their summons; negative values subtract), **Taken**
(Phys / Magic / Summon), **Heal** (Party / Other / Recv). Taken and Heal have a **two-row header**
(group on top, aligned sub-columns below); the `-` / `+` icon at the right of each group switches it to
**compact mode** (Taken: Member / Summon; Heal: Given / Recv, third column blank). The choice persists
across views and is saved in the save; Detail / Graph hide the switches. Five buttons at the bottom
switch views; `?` opens help:

| View | What you see |
|---|---|
| Total | history for this save, kept across fights and sessions. Title shows the party's best-ever DPR and best hit |
| Current | the fight in progress; title shows duration, DPR peak / average, best hit |
| Prev | the last finished fight (memory only — gone when you quit) |
| Detail | one member's top 12 damage types (two columns of 6) plus "rest"; bottom `◀` / `▶` switch members |
| Graph | all six members in one chart, each column = the last 6-second round, shared scale |

Controls: click a column header to sort (Output → Taken → Heal → name, cycling); click a member row to
open Detail; bottom `◀ ▶` switch members there; click a legend entry in Graph to show only that member
(click again to undo).

In Current / Prev, each member's **Out** column shows `total / avg DPR` (e.g. `8.03K / 455`; avg DPR =
the member's total ÷ rounds, summons included). Total shows plain output (no average), Detail shows the
type values.

**Detail view, sorted by damage type (high to low)**

<img src="docs/details.png" alt="Detail view for one member">

**Graph (whole party)**

<img src="docs/graph_all.png" alt="DPR graph, all members">

**Click a legend entry to show one member**

<img src="docs/graph_one.png" alt="DPR graph, one member only">

**Click two legend entries to compare**

<img src="docs/graph_two.png" alt="DPR graph, two members compared">

**Reading the numbers**

- Four or more digits switch units: `12345` → `12.35K`, `1234567` → `1.23M`, `2.5e9` → `2.50B`.
- **DPR = damage per round (6 seconds)**. Peak = the best full round (a shorter fight counts as one round,
  no extrapolation); Avg = total output ÷ rounds (minimum 1); best DPR is kept across fights.
- **Best hit** = the largest damage of a single attack or spell; the type in parentheses contributed most.
  It counts damage *dealt* (target on 30 HP, hit for 100 → 100).
- Duration uses the game clock: pause does not count; walking, waiting for the AI and looting do.

**What is counted**

- Only **party members** and **their summons**; enemies, neutral bystanders and other people's summons are ignored.
- **Total ≠ Current + Prev**: Total is history stored in the save.
- Members who leave keep their totals; damage is counted as HP actually lost (after resistances / reduction).
- Healing counts only healing with a source; per-tick regeneration is ignored.
- The Total view has no graph (no shared time axis across fights).

---

## Component 2: Overkill balancing

It only nerfs damage **your side deals to targets outside your side** (enemies and neutral NPCs alike).
It never touches damage enemies deal to you, nor friendly fire. **Base weapon damage and backstabs are
never nerfed**, and whitelisted abilities are left completely alone.

Three rules:

1. **Percentage normalisation**: "15% of max HP" becomes a flat 15 points, so resistances, saves and
   difficulty apply again.
2. **Set-value becomes fixed damage**: "set HP to X" becomes **200 points of damage** (otherwise "set to 1"
   would count as 1 point and not be nerfed at all).
3. **Per-entry cap**: anything above the cap is cut off (dice first, then the value). Pick **300 / 400 / 500**
   at install time (400 is the default feel), or edit `override/gsnerf.2da` and restart. The cap applies to
   each damage entry: an AoE on five targets is five entries, each missile of a multi-hit spell counts separately.

**Whitelist `override/gsdmg_ok.2da`** (installed automatically; restart after editing), 5 columns:

```
2DA V1.0
*
        RESREF   DTYPE    AMOUNT   NDICE    DSIZE
0       GSDUMMY0 *        *        *        *
1       SPPR707  *        *        *        *
2       *        64       1000     14       6
```

- **By name**: put the resref in `RESREF` (spell `SPPR707`, item `SW1H31`) and `*` elsewhere. Most reliable.
- **By damage signature**: `RESREF` is `*` and the other four columns describe the damage itself
  (`DTYPE` type / `AMOUNT` fixed value / `NDICE` dice count / `DSIZE` dice size); use `*` for anything you
  are unsure about. The last row, `* 64 1000 14 6`, is Sunray's 1000 + 14d6 against undead — it lives in a
  game effect file rather than the spell, so **do not delete it**. Signatures match numbers, so a mod that
  changes 1000 to 1200 breaks the row — prefer name rules when you can.

`DTYPE` uses `DAMAGES.IDS` bit values: `0` crushing, `1` acid, `2` cold, `4` electricity, `8` fire,
`16` piercing, `32` poison, `64` magic, `128` missile, `256` slashing, `512` magic fire, `1024` magic cold,
`2048` stunning. Rows with all four signature columns set to `*` are ignored; if a row has both a name and
a signature, only the name is used.

To observe without changing anything, set `NERF_DRYRUN = true` at the top of `override/M_GSCS.lua`
(restart afterwards) — the log then prints `NERF …` lines. `NERF_ENABLED = false` disables component 2.

---

## FAQ

**F8 does nothing**: make sure the game was launched via `InfinityLoader.exe`, and that `weidu.log` and
`override/` contain this mod's files.

**An ability gets nerfed too hard**: add it to `gsdmg_ok.2da` (name rule is easiest) and restart; search the
log for its `srcRes=`.

**Total is larger than Current + Prev**: expected — Total is history stored in the save.

**Does uninstalling lose data?** No. The `gsdmg_*` variables stay in the save, they just stop updating;
they resume if you reinstall.

---

## Compatibility

Component 1 only reads; component 2 only rewrites "your side → not your side" damage. Both need EEex.
The panel is drawn by EEex and its font sizes are calibrated for the default UI font — if you use a custom
font, the block characters in graphs may not line up (everything else is unaffected).

## Licence

MIT, see `LICENSE`.

Developer notes: `docs/开发说明.md`; design research: `docs/EEex_伤害统计_可行性调研.md`
(not needed for playing).