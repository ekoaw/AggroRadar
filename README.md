# AggroRadar

Shows your distance to each mob above its nameplate, coloured by how close you
are to its estimated aggro radius. For WoW Forever.

![Nameplates showing yards to each mob's aggro radius](screenshot.png)

| Text | Meaning |
|---|---|
| `30-35 yd` (grey) | more than 5 yd outside the radius |
| `15-20 yd` (yellow) | 5 yd or less outside the radius |
| ⚠ `8-10 yd` (red) | possibly at or inside the radius |

By default only the red ⚠ is shown. Tick **Show number** in the options to
see the distance on every mob, and tick **yards to the aggro radius** to show
`+6 yd` / `-2 yd` (near end of the range minus the radius) instead. `<5 yd` means closer than 5 yd; `45+ yd` means
farther than the last check.

Shown only for hostile, non-player mobs that are not in combat. It also shows
while you are in combat, so you can see which nearby mobs you might pull next;
turn that off with **Show while you are in combat** in the options.

## How it estimates

- **Radius:** `20 + (mob level - your level)` yards, limited to 5–45. Gray
  mobs count as 5 and `??` mobs as 45. Some mobs use their own radius, so treat
  it as a guide.
- **Learning:** when an idle mob attacks you on its own, the addon records the
  distance range you were in, per level gap. After 3 such pulls for a level gap
  it uses their average instead of the formula. A pull is skipped when you were
  in combat, stealthed, targeting that mob, or had cast a spell in the 2
  seconds before (you probably attacked it: AoE, mouseover casts), and
  when another mob engaged in the 3 seconds before (social aggro). Nothing is
  learned inside instances, where most mobs are elite. `/ar test`
  shows the count; **Forget learned radii** in the options clears them. The
  options page lists the radius in use for level gaps -10 to +10 and where
  each comes from (formula, gray, or learned).
- **Distance:** addons cannot read the exact distance to a hostile mob, only
  whether it is within certain ranges (5, 8, 10, 15, 20, 25, 28, 30, 35, 40,
  45 yd), so the text shows the range you are in. The colour uses the near
  end of that range, so grey and yellow are never optimistic.

**Stealth is not counted.** Stealth shrinks the radius by an amount that also
depends on whether the mob is facing you, which addons cannot see. While
stealthed the text uses the normal radius, so it warns earlier than needed.

## Position

Options → AddOns → AggroRadar (or `/ar`) moves the text: `-`/`+` shift it by
1 (Shift-click for 5), and **Reset** restores the default (0, -14).

## Install

Copy this folder to `World of Warcraft/<forever client>/Interface/AddOns/AggroRadar`.

If it shows as out of date, check the client's interface version with
`/dump select(4, GetBuildInfo())` and update `## Interface:` in `AggroRadar.toc`.

## Check that range detection works

Target a hostile mob out of combat and type `/ar test`. It prints each range check
and its result (`true`, `false`, or `nil` when the client does not answer it).
If every check prints `nil`, the addon cannot measure distance on this client.
