# gsCombatStats — Combat Statistics & Overkill Balancing

[简体中文](README.md) ｜ English

An EEex plugin for Baldur's Gate II: Enhanced Edition / EET. Two components; install either or both:

- **Component 1 · Combat statistics**: a live panel (**F8**) showing what each party member dealt,
  took and healed, plus per-save totals and damage-per-round (DPR) peaks and graphs.
- **Component 2 · Overkill balancing**: pulls "X% of max HP", "set HP to 1", "one hit for thousands"
  type damage from overpowered mods back to sane numbers, with a whitelist so scripted kills and
  special abilities pass through untouched.

> Version **0.90.3** ｜ requires **EEex** (launch the game with `InfinityLoader.exe`) ｜ UI in Simplified Chinese or English (follows the game language)

---

## Installation

1. Copy the whole `gsCombatStats/` folder into your game root (next to `dialog.tlk` and `chitin.key`).
2. Rename any WeiDU executable to **`setup-gsCombatStats.exe`** and put it in the game root as well.
3. Run `setup-gsCombatStats.exe` and pick components (component 2 asks you to choose a damage cap).

Nothing else to configure. **Component 2 requires Component 1**: component 2 only ships two data
files (the `gsdmg_ok.2da` whitelist and the `gsnerf.2da` cap); the nerf code lives in component 1's
`M_GSCS.lua`, and the installer checks that `M_GSCS.lua` is in `override/`. Conversely, with only
component 1 installed there is no `gsnerf.2da`, so the script turns nerfing off —
**component 1 alone is pure statistics**.

> To check it worked, look for a successful install line in `weidu.log` and for
> `M_GSCS.lua`, `gscsui.menu` and `gsnerf.2da` in `override/`. WeiDU's exit code alone is not reliable.

### Requirements

| Item | Requirement |
|---|---|
| Game | BG2EE 2.6.6 or 2.7.3 (both verified), EET |
| EEex | verified against v1.3.1; earlier versions untested. Must launch via `InfinityLoader.exe` |
| Other mods | none required. The component 2 whitelist can be extended by other mods via `APPEND` |

Make sure the game starts normally through `InfinityLoader.exe` first — without EEex running,
this mod installs but does nothing.

---

## Component 1: Combat statistics

### Hotkeys

| Key | Action |
|---|---|
| **F8** | open / close the stats panel |
| **F9** | dump a text snapshot of Total / Current / Prev to the EEex console |

F10 and F11 are left alone by this mod.

### What the panel shows

One row per member, four columns:

<img src="docs/screenshot_panel.png" width="760" alt="Stats panel, Total view">

| Column | Content |
|---|---|
| **Member** | name (click anywhere on the row → that member's damage detail) |
| **Output** | total damage dealt by this member, **including their summons**; negative values subtract |
| **Taken** | three cells: `Phys` / `Mag` / `Summ` — damage taken by their summons is shown separately in the owner's row |
| **Heal** | three cells: `Party` (healed the party) / `Oth` (healed anyone else) / `Recv` (actually received) |

Five buttons at the bottom switch views: **Total / Current / Prev / Detail / Graph**; `?` at the
bottom right opens the help page.

| View | What you see |
|---|---|
| **Total** | history for this save, kept across fights and sessions (written into the save). The title shows the party's best-ever DPR and best hit |
| **Current** | the fight in progress; the title shows duration, DPR peak, average and best hit |
| **Prev** | the last finished fight (memory only — gone when you quit) |
| **Detail** | damage type breakdown for one member: top 6 types plus "rest"; `◀ Prev` / `Next ▶` switch members |
| **Graph** | all six members in one chart, each column = the last 6-second round, shared scale |

### Controls

- **Click a column header** to sort (Output → Taken → Heal → name, cycling). Names ascending, numbers descending.
- **Click a member row** to jump to **Detail** for that member.
- **In Detail, click `◀` / `▶`** to switch members without going back to the list.
- **In Graph, click a legend entry** to show only that member; click again to undo. Columns are stacked
  from tallest to shortest, shortest on top, so everyone is visible somewhere in each column.

<img src="docs/screenshot_graph.png" width="760" alt="DPR graph view">

- **`?`** opens help: four sections on the left (Views / Controls / Definitions / Notes), click one to read it.

### Reading the numbers

- **Four or more digits switch units**: `12345` → `12.35K`, `1234567` → `1.23M`, `2.5e9` → `2.50B`.
- **DPR means damage per round (6 seconds)**, not per second.
  - **Peak**: the best single full round of the fight; a fight shorter than one round counts as one round
    (no extrapolation).
  - **Avg**: party output (summons included) ÷ rounds, minimum one round.
  - **Best DPR**: folded into the record when a fight ends and kept across fights; the panel shows the record.
- **Best hit**: the largest damage of a single attack or spell; the type in parentheses is the type that
  contributed most to that hit. Unlike totals, it counts damage *dealt* (target on 30 HP, hit for 100 → 100).
- **Duration uses the game clock**: pause does not count; walking, waiting for the AI and looting do.

### What is counted

- Only **party members** and **their summons**; enemies, neutral bystanders and other people's summons are ignored.
- **Total ≠ Current + Prev.** Total is history stored in the save; the two are equal only if this save has
  never finished a fight before.
- Members who leave keep their totals and continue from there when they rejoin.
- Damage is counted as **HP actually lost**, after resistances and damage reduction.
- Healing counts only healing with a source; per-tick regeneration is ignored (it would skew the numbers).
- **The Total view has no graph**: there is no shared time axis across fights, so graphs only apply to
  Current / Prev.

---

## Component 2: Overkill balancing

### What it touches

It only nerfs damage dealt **by your side, to whatever is not on your side**. The goal is to contain "install an overpowered mod,
hit for tens of thousands", not to protect you from being killed. So:

| Case | Handling |
|---|---|
| party member / party summon → enemy | **nerfed** |
| party member / party summon → neutral NPC | **nerfed** (the rule is "target is not on your side", not "target is hostile") |
| enemy → your side | untouched |
| your side → your side (friendly fire) | untouched |
| **base weapon damage and backstabs** | **never touched** — a backstab hits for whatever it hits for |
| anything on the whitelist | untouched |

### The three rules

1. **Percentage damage is normalised**
   "Set to X% of max HP", "drain X% of current HP" and friends are converted into the same number of
   **points**: `15%` → 15 damage. Percentages used to bypass resistances and saves; after normalisation,
   resistances, saves and difficulty apply again.
2. **Set-value damage becomes a fixed hit**
   "Set HP to X" effects (executes that "set to 1", HP-setting tricks, the odd healing hack) become a
   single **200-damage** hit. Leaving them as-is would either be no nerf at all (set to 1 HP counted as
   1 damage) or risk breaking effects that were meant as healing.
3. **Per-hit cap**
   Anything above the cap is trimmed (dice first, then the flat amount). The cap is **chosen at install time**:

   | Cap | Suits |
   |---|---|
   | 300 | tighter control, smaller damage numbers overall |
   | 400 | default feel |
   | 500 | keep more of the original big hits, only trim the truly absurd |

   To change it: reinstall component 2 and pick another cap, or edit the number in `override/gsnerf.2da`
   (restart the game afterwards).

   The cap applies **per damage entry**, not per attack and not per fight. An AoE hitting five targets
   is five entries, each capped separately; each missile of a multi-projectile spell likewise.

### Whitelist

The whitelist is **`override/gsdmg_ok.2da`**, installed automatically. Anything listed there is never
touched — use it for scripted kills, special abilities, or anything you don't want nerfed. Edit it freely;
changes apply after a **restart**.

The table has five columns:

```
2DA V1.0
*
        RESREF   DTYPE    AMOUNT   NDICE    DSIZE
0       GSDUMMY0 *        *        *        *
1       SPPR707  *        *        *        *
2       *        64       1000     14       6
```

A row is one of two kinds:

- **By name (recommended)**: put a resource name in `RESREF` (e.g. spell `SPPR707`, item `SW1H31`) and `*`
  in the rest. This is the stable option: it hits whenever the source resource of the ability is known.
- **By damage fingerprint**: put `*` in `RESREF` and describe the damage itself; use `*` for any column
  you are unsure about.

  | Column | Meaning | Example: Sunray vs. undead |
  |---|---|---|
  | `DTYPE` | damage type (see below) | `64` (magic) |
  | `AMOUNT` | flat damage | `1000` |
  | `NDICE` | number of dice | `14` |
  | `DSIZE` | dice size | `6` |

  The last row above (`* 64 1000 14 6`) is exactly the 1000 + 14d6 that Sunray deals to undead.
  **Do not delete it**: that damage is not defined on the spell but inside a shipped game effect file,
  and without this row only the cap applies to it.

`DTYPE` values (bit values from `DAMAGES.IDS`, not indices):

| Value | Type | Value | Type | Value | Type |
|---|---|---|---|---|---|
| `0` | Crushing | `16` | Piercing | `128` | Missile |
| `1` | Acid | `32` | Poison | `256` | Slashing |
| `2` | Cold | `64` | Magic | `512` | Magic Fire |
| `4` | Electricity | | | `1024` | Magic Cold |
| `8` | Fire | | | `2048` | Stunning |

Notes:

- A row with `*` in **all** fingerprint columns is ignored (otherwise it would allow everything).
- If a row has both a name and fingerprint values, it is treated as a name row.
- Fingerprints match **numbers**: if a mod update changes 1000 to 1200, the row stops matching.
  Prefer names whenever a name is available.

### Watching without changing anything

Open `override/M_GSCS.lua`; the top two lines:

```lua
gscs.NERF_ENABLED = true    -- false = disable component 2 entirely (statistics keep working)
gscs.NERF_DRYRUN  = false   -- true  = only log what would be changed, do not modify values
```

Restart the game afterwards. In dry-run mode the log prints lines like `NERF pct/setval/cap …`
(the first 50 per session), so you can see which hits would have been changed.

---

## FAQ

**The panel does not open / F8 does nothing**
Check that the game was started through `InfinityLoader.exe` (the panel is not registered when EEex is
inactive), then check `weidu.log` and `override/` for this mod's files.

**The panel shows no numbers**
Component 1 only counts party members and their summons. If nobody has acted yet, or only a summon
took damage, the cells stay at 0.

**One ability got nerfed too hard**
Add it to `gsdmg_ok.2da` (a by-name row is easiest) and restart. Search the log for that ability's damage
line to find its `srcRes=`, then put those 8 characters in the `RESREF` column.

**The cap feels too low / too high against bosses**
Reinstall component 2 with another cap (300 / 400 / 500), or edit `override/gsnerf.2da` directly.

**Total looks larger than Current + Prev**
That is expected. Total is the history stored in the save, kept across fights, sessions and reloads.

**Do I lose data if I uninstall mid-game?**
The save will contain some `gsdmg_*` global variables. After uninstalling they simply stay there and stop
updating; they do not affect the game, and reinstalling picks them up again.

---

## Compatibility & notes

- Component 1 only reads damage and healing results; it changes no numbers.
- Component 2 only rewrites damage from your side to targets not on your side; it never touches damage
  you take, base weapon damage or backstabs.
- Both components require EEex and only work when EEex is active (launch via `InfinityLoader.exe`).
- The panel is a self-drawn EEex menu, so it does not rely on the stock UI layout, but its font sizes were
  calibrated against the default game font. If you replaced the UI fonts, the block characters in the graph
  may look misaligned (everything else still works).

## License

MIT. See `LICENSE`.

Implementation notes, engine details, field definitions and the test suite live in
`docs/开发说明.md` (Chinese); the design research is in `docs/EEex_伤害统计_可行性调研.md` (Chinese).
Both are for people changing the code — you don't need them to play.