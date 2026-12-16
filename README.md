# AggroRadar

Shows your distance to each mob above its nameplate, colored by how close you
are to its estimated aggro radius. For WoW Forever.

![Nameplates showing yards to each mob's aggro radius](screenshot.png)

| Text (default settings) | Meaning |
|---|---|
| `30-35 yd` (gray) | more than 5 yd outside the radius |
| ⚠️ `15-20 yd` (yellow) | 5 yd or less outside the radius |
| ⚠️ `8-10 yd` (red) | possibly at or inside the radius |

By default only the ⚠️ is shown, from 5 yd before the radius. Tick **Enable
number** in the options to see the distance on every mob, and **Yards to radius,
not distance** to show `+6 yd` / `-2 yd` (near end of the range minus the
radius) instead. `<5 yd` means closer than 5 yd; `45+ yd` means farther than
the last check.

Shown only for hostile, non-player mobs that are not in combat. It also shows
while you are in combat, so you can see which nearby mobs you might pull next;
turn that off with **Show while you are in combat**.

In stealth the text uses the smaller stealth radius. With **Enable number** on,
it also shows the yards to the normal radius in parentheses, in its own color:
`+3 yd (-4)` is safe in stealth, but the mob may attack if you unstealth there.
The ⚠️ follows the stealth radius. Turn the parentheses off with **In stealth,
add normal radius**.

![In stealth: yards to the stealth radius, then to the normal radius in parentheses](screenshot-stealth.png)

With **Yards to radius, not distance** off, the first number is your distance
to the mob; the parentheses still show the yards to the normal radius:

![In stealth, distance mode: distance to the mob, then yards to the normal radius in parentheses](screenshot-stealth-distance.png)

## Options

Options → AddOns → AggroRadar, or `/ar`. Changes show at once in the preview at
the bottom of the page.

![Options page](options.png)

Each warning level has its own start, in yards to the aggro radius (`+`
outside, `-` inside, from -5 to +20; Shift-click moves by 5), and its own color:

| Setting | Default | Meaning |
|---|---|---|
| **Icon at** | +5 | the ⚠️ shows from here (turn it off with **Enable warning icon**) |
| **Danger at** | 0 | red from here |
| **Caution at** | +5 | yellow from here; never below **Danger at** |
| **Far** | | gray beyond caution |

For example, icon at `+3` and danger at `+1` shows the ⚠️ 3 yd before the
radius while the text only turns red 1 yd before it. The distance is rounded
down to the near end of its range, so `-3` gives fewer early warnings. Click a
color square to change a color; the **Reset** beside them restores them.

**Text** sets the font (the game's fonts, plus any font another addon shares
through LibSharedMedia, each shown in its own face), the position above the
nameplate, and the text and icon size. Its **Reset** restores all four.

## How it estimates

![Learning page](options-learning.png)

The **Learning** page under AggroRadar shows the radius in use for level gaps
-10 to +10, normal and in stealth, and where each comes from.

- **Radius:** **Base** + (mob level - your level) yards, limited to 5–45. Base
  is 12, measured from pulls on WoW Forever. Gray mobs count as 5 and `??` mobs
  as 45. Some mobs use their own radius, so treat it as a guide.
- **Stealth:** in Prowl, Stealth or Shadowmeld, **Stealth base** + level gap
  (base 5) is used instead. Talents, racials, gear and the mob facing away all
  make the real radius smaller, so this warns early rather than late.
- **Learning** (beta, off by default; tick **Enable learning** on the Learning
  page):
  when an idle mob attacks you on its own, the addon records the
  distance range you were in, per level gap, separately for stealth. After 3
  such pulls for a level gap it uses their average instead of the formula; in
  stealth it uses the farthest detection, since a mob facing you sees you from
  farther. After 20 pulls each new one weighs 1/20, so old and bad pulls fade.
  A pull is skipped when you were in combat, targeting that mob, or had cast a
  spell in the 2 seconds before (you probably attacked it: AoE, mouseover
  casts), and when another mob engaged in the 3 seconds before (social aggro).
  Out of stealth, a mob that only attacked within 5 yd is skipped too: it walked
  into you or respawned on you.
  Nothing is learned inside instances, where most mobs are elite. Stealth pulls
  are kept per character; normal pulls are shared by your characters. Each
  table has its own **Reset**. The client only hears of an attack one round trip
  after the server decided it, and by then you and the mob have closed in, most
  of all when the mob walks toward you. The addon corrects for your latency, but
  learned radii can still come out a little short and the warning late, so
  learning is a beta and off by default. With it off only the formula is used
  and nothing is recorded, while what was learned before is kept.
- **Distance:** addons cannot read the exact distance to a hostile mob, only
  whether it is within certain ranges (5, 8, 10, 15, 20, 25, 28, 30, 35, 40,
  45 yd), so the text shows the range you are in. The color uses the near end
  of that range, so gray and yellow are never optimistic.

## Install

Copy this folder to `World of Warcraft/<forever client>/Interface/AddOns/AggroRadar`.

If it shows as out of date, check the client's interface version with
`/dump select(4, GetBuildInfo())` and update `## Interface:` in `AggroRadar.toc`.

## Check that range detection works

Target a hostile mob out of combat and type `/ar test`. It prints whether you
are stealthed, the radius in use, each range check and its result (`true`,
`false`, or `nil` when the client does not answer it). If every check prints
`nil`, the addon cannot measure distance on this client.
