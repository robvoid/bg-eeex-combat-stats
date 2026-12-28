[b]gsCombatStats - Combat Statistics & Overkill Balancing[/b]

An EEex plugin for Baldur's Gate II: Enhanced Edition / EET. Two components; install either or both.

[list]
[*][b]Component 1 - Combat statistics[/b]: what each party member dealt, took and healed, with a live panel (F8), per-save totals, and damage-per-round (DPR) peaks and graphs.
[*][b]Component 2 - Overkill balancing[/b]: pulls "X% of max HP", "set HP to 1" and "one hit for thousands" damage from overpowered mods back to sane numbers, with a whitelist so scripted kills and special abilities pass through untouched.
[/list]

[b]Version 0.91.1[/b] - requires BG2EE 2.6.6 / 2.7.3 or EET, plus EEex (verified against v1.3.1; launch the game with InfinityLoader.exe).

[b][u]INSTALLATION[/u][/b]

1. Copy the whole gsCombatStats folder into your game root (next to dialog.tlk and chitin.key).
2. Rename any WeiDU executable to [b]setup-gsCombatStats.exe[/b] and put it in the game root as well.
3. Run it and pick components (component 2 asks you to choose a damage cap).

[b]Component 2 needs Component 1 first.[/b] The nerf code lives in component 1's M_GSCS.lua; component 2 only ships the whitelist (gsdmg_ok.2da) and the cap (gsnerf.2da). With only component 1 installed there is no gsnerf.2da, so nerfing switches itself off - component 1 alone is pure statistics.

To check it worked, look for a successful install line in weidu.log and for M_GSCS.lua / gscsui.menu in your override folder. (WeiDU's exit code alone is not reliable.)

[b][u]COMPONENT 1 - COMBAT STATISTICS[/u][/b]

[b]F8[/b] opens / closes the panel; [b]F9[/b] appends the latest battle's per-event records to gsCombatStats_events.tsv in the game folder (Shift+F9 dumps a text snapshot to the EEex console); F10 and F11 are unused.

[center][img]<<PASTE IMAGE URL: panel screenshot>>[/img][/center]

One row per member: [b]Output[/b] (the member plus their summons; negative values subtract), [b]Taken[/b] (Phys / Magic / Summon), [b]Heal[/b] (Party / Other / Recv). Taken and Heal use a two-row header (group on top, aligned sub-columns below); the - / + icon at the right of each group switches it to compact mode (Taken: Member / Summon; Heal: Given / Recv, third column blank). The choice persists across views and is saved in the save; Detail / Graph hide the switches. Five buttons at the bottom switch views; the question mark at the bottom right opens help.

[list]
[*][b]Total[/b] - history for this save, kept across fights and sessions. The title shows the party's best-ever DPR and best hit.
[*][b]Current[/b] - the fight in progress; title shows duration, DPR peak / average and best hit.
[*][b]Prev[/b] - the last finished fight (memory only; gone when you quit).
[*][b]Detail[/b] - one member's top 12 damage types (two columns of 6) plus "rest"; the bottom arrow buttons switch members.
[*][b]Graph[/b] - all six members in one chart, each column = the last 6-second round, shared scale.
[/list]

[b]Controls:[/b] click a column header to sort (Output, Taken, Heal, name - cycling); click a member row to open Detail; click a legend entry in Graph to show only that member (click again to undo).

In Current / Prev, each member's Out column shows "total / avg DPR" (the member's total divided by rounds); Total shows plain output.

[center][img]<<PASTE IMAGE URL: graph screenshot>>[/img][/center]

[b][u]READING THE NUMBERS[/u][/b]

[list]
[*]Four or more digits switch units: 12345 becomes 12.35K, 1234567 becomes 1.23M, 2.5e9 becomes 2.50B.
[*][b]DPR = damage per round (6 seconds)[/b], not per second. Peak = the best full round (a shorter fight counts as one round, no extrapolation). Avg = total output divided by rounds (minimum 1). Best DPR is kept across fights.
[*][b]Best hit[/b] = the largest damage of a single attack or spell; the type in brackets contributed the most to it. It counts damage dealt (target on 30 HP, hit for 100 - counted as 100).
[*]Duration uses the game clock: pause does not count; walking, waiting for the AI and looting do.
[/list]

[b][u]WHAT IS COUNTED[/u][/b]

[list]
[*]Only [b]party members[/b] and [b]their summons[/b]; enemies, neutral bystanders and other people's summons are ignored.
[*][b]Total is not Current + Prev.[/b] Total is history stored in the save; the two are equal only if this save has never finished a fight before.
[*]Members who leave keep their totals; damage is counted as HP actually lost, after resistances and damage reduction.
[*]Healing counts only healing with a source; per-tick regeneration is ignored.
[*]The Total view has no graph (no shared time axis across fights).
[/list]

[b][u]COMPONENT 2 - OVERKILL BALANCING[/u][/b]

It only nerfs damage [b]your side deals to targets outside your side[/b] (enemies and neutral NPCs alike). It never touches damage enemies deal to you, nor friendly fire. [b]Base weapon damage and backstabs are never nerfed[/b], and whitelisted abilities are left completely alone.

Three rules:

1) [b]Percentage normalisation[/b]: "15% of max HP" becomes a flat 15 points, so resistances, saves and difficulty apply again.
2) [b]Set-value becomes fixed damage[/b]: "set HP to X" becomes 200 points of damage once (otherwise "set to 1" would count as 1 point and not be nerfed at all).
3) [b]Per-entry cap[/b]: anything above the cap is cut off (dice first, then the value). Pick [b]300 / 400 / 500[/b] at install time (400 is the default). You can also edit override/gsnerf.2da and restart. The cap applies to each damage entry: an AoE on five targets is five entries, and each missile of a multi-hit spell counts separately.

[b]Whitelist[/b] (override/gsdmg_ok.2da, installed automatically; restart after editing), 5 columns:

[code]
2DA V1.0
*
        RESREF   DTYPE    AMOUNT   NDICE    DSIZE
0       GSDUMMY0 *        *        *        *
1       SPPR707  *        *        *        *
2       *        64       1000     14       6
[/code]

[list]
[*][b]By name[/b]: put the resref in RESREF (spell SPPR707, item SW1H31) and * elsewhere. Most reliable.
[*][b]By damage signature[/b]: RESREF is *, and DTYPE / AMOUNT / NDICE / DSIZE describe the damage itself; use * for anything you are unsure about. The last row above is Sunray's 1000 + 14d6 against undead - it lives in a game effect file rather than the spell, so do not delete it. Signatures match numbers, so a mod that changes 1000 to 1200 breaks the row; prefer name rules when you can.
[/list]

DTYPE uses DAMAGES.IDS bit values: 0 crushing, 1 acid, 2 cold, 4 electricity, 8 fire, 16 piercing, 32 poison, 64 magic, 128 missile, 256 slashing, 512 magic fire, 1024 magic cold, 2048 stunning. Rows with all four signature columns set to * are ignored; if a row has both a name and a signature, only the name is used.

To observe without changing anything, set NERF_DRYRUN = true at the top of override/M_GSCS.lua (restart afterwards). NERF_ENABLED = false disables component 2.

[b][u]FAQ[/u][/b]

[b]F8 does nothing[/b] - make sure the game was launched via InfinityLoader.exe, and that weidu.log and your override folder contain this mod's files.

[b]An ability gets nerfed too hard[/b] - add it to gsdmg_ok.2da (the name rule is easiest) and restart; search the log for its srcRes= value to get the resref.

[b]Total is larger than Current + Prev[/b] - expected; Total is history stored in the save.

[b]Does uninstalling lose data?[/b] - No. The gsdmg_* variables stay in the save, they just stop updating, and they resume if you reinstall.

[b][u]COMPATIBILITY[/u][/b]

Component 1 only reads; component 2 only rewrites "your side to not your side" damage. Both need EEex. The panel is drawn by EEex and its font sizes are calibrated for the default UI font - with a custom font the block characters in graphs may not line up (everything else is unaffected).

[b][u]LICENCE[/u][/b]

MIT.

[url=<<PASTE DOWNLOAD / GITHUB URL>>]Download and full documentation[/url]