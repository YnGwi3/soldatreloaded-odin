# Gathers, accounts and stats

Soldat Reloaded's competitive side is a **gather**: six signed-in players, two teams
of three, best of three maps, with a team map vote and a full stat sheet saved to the
shared database. While the gather is idle, signed-in players can also play the
**waiting-room deathmatch**, a teamless free-for-all with no kill limit, five minutes
per random map and its own kills-ranked ladder, or **Super Soldat Mates**, a teamless up-to-six-fighter stock free-for-all.
Parties and clan 3v3 gathers decide who queues together, and native **voice chat** works
in game on gather and public servers. This document is the reference for all of these
formats, the post-gather **honour** and **stats** screens, voice chat, and how the server
implements them, the social layer (factions, clans, friends and chat), the parties and
queues.

### Two wire protocols: NMS and Mach

The network has two wire protocols. **NMS** is this tree's current wire (`VERSION`,
currently 55). **Mach** is v0.14.0's wire (`MACH_VERSION` 9): the sixteen v0.14.0
message kinds in four bits, v0.14.0's field tables and word payloads, and v0.14.0's
weapon/loadout numbering. A server chooses one with `-protocol:nms` (the default) or
`-protocol:mach`; it speaks only that protocol. The deployment runs two standalone
gather servers, `gather-server` for Mach (UDP 23074) and `gather-server-2` for NMS
(UDP 23076), each owning its public queue and one gather at a time; a standalone queue
opens the same 20-second accept window before its match starts.

The client supports both. On the Gather page the **PROTOCOL** row offers **NMS**
(the default) and **MACH**; the **NMS address** and **Mach address** settings choose
the server for each. Clicking **JOIN PUBLIC GATHER** connects to the selected protocol's
address and queues there; changing protocol while connected leaves the old queue and
joins the other server's queue. The choice is saved in `network.gather_protocol_mach`.

Mach returns the v0.14.0 wire to the byte for the messages v0.14.0 knows, so a v0.14.0
client can join a Mach server (its Hello has no extension fields). This tree's client
adds fields after the v0.14.0 Hello (`gear`, account `token`, `queue_only`) and uses
**extension packets** for what the old wire cannot carry: a message kind of 0 (which
v0.14.0 reads as Invalid and drops), then a complete current-wire message, used for
the current `Chat` (with sender name), `Map` extras, `Gather_*`, `Pause`, `Text`,
`Voice`, `SSM_*` and `Gather_Redirect`. Old clients never receive extension packets.
Mach servers leave rope, glide roll, shuriken and lightsaber off so both clients play
the same game. A Mach server runs standalone: `-lobby` and `-gather-worker` are NMS
only.

This tree carries the **glide-roll movement** and the **Super Soldat Mates** combat rewrite
(SSM), and uses wire **VERSION 58** (wire 57 and older clients cannot
connect). Wire 58 adds the Run and Rope Run game modes to `Msg_Map` (NMS-only); wire 57 adds `auto_resume_seconds` to `Msg_Pause` for the last five seconds of
a player's 45-second auto-unpause warning; wire 56 adds reliable self-reported voice
mute/deafen status to
the player roster; wire 54 adds each gather roster entry's live voice activity to
`Msg_Gather_State` and the soldat-stats-web rating and counted rounds to
`Msg_Gather_Summary`; wire 53 adds the gather accept phase, accept actions and per-team
map vote counts; wire 52 adds the `!up` resume countdown seconds to `Msg_Pause`; wire 51 adds the queue player names to `Msg_Gather_State`; wire 50 adds the `queue_only` flag to `Msg_Hello`, so JOIN PUBLIC GATHER connects
and queues without entering the lobby deathmatch while a direct public-server join enters
and respawns in it; wire 49 adds the public lobby's gather redirect (`Msg_Gather_Redirect`), so queued
players move automatically from the public deathmatch to a gather match server; wire 48 adds each
Super Soldat Mates roster fighter's selected gostek look so remote players render their own skin; wire 47 restored native 1x Soldat movement, gosteks, hitboxes,
bullets and weapon size in Super Soldat Mates while scaling the fight maps to 2/3× (1.5× smaller); wire 46 added Super Soldat Mates round points, weapon-drop rotation and hit-blood cues; wire 45 added the Super Soldat Mates killer/victim kill cue and raised the frame's sound-cue capacity; wire 44 added the shuriken-deflection cue; wire 43 added the lightsaber-hit and double/triple/multi-kill cues; wire 42 added the lightsaber weapon value; wire 41 added the corpse/death pose data; wire 40 added the Super Soldat Mates sound cues; wire 39 added the respawn parachute flag and the held weapon's ammo to the Super Soldat Mates frame; wire 37 added each
fighter's lives and shield state; wire 36 added the weapon change/reload input bits; wire 35
added the
six-fighter roster, aim input, and weapons/kits/drops/bullets in the Super Soldat Mates frame;
wire 34 added `Msg_SSM_State.map_name`; wire 33 adds
`Msg_Map.downroll` for the server's `sv_downroll` switch (off by default for public
servers, allowed by gathers; the player also opts in with the client's Glide roll keybind
option), and wire 32 added the glide-roll state
(`glide_roll_dir`, `glide_roll_used`) to the owned soldier controls. v0.48.1 fixes the
Super Soldat Mates pose/effect pass: light/heavy and power bodies are back
on Soldat's original animations (`bije.poa`/`kolba.poa`/roll) and only the foot **kick**
uses a new, bounded leg POA animation (`ssm_kick.poa`); the oversized effects are
replaced by the **Brackeys VFX** sprites the user supplied (fire_point, wavy_blue,
electric_ring, big_hit, blood_impact) at the old effect sizes. v0.48.0's custom
primary/secondary power loadout (online, Gather tab and offline training, with
melee/throw damage ratios), kick and 15-map pool remain. This builds on v0.47.0's
concurrent **deathmatch + Super Soldat Mates** and v0.46.0's gostek-pose hitboxes.

**Current Super Soldat Mates rewrite (development tree):** **Super Soldat Mates** (SSM) is the waiting-room **Smash-style stock
free-for-all for up to six fighters** on six real Soldat maps — **Peach's Castle**
(`SMB_PeachsCastle.pms`), **Sector Z** (`SMB_SectorZ.pms`), **Dream Land**
(`SMB_DreamLand.pms`), **Hyrule Castle** (`SMB_HyruleCastle.pms`), **Planet Zebes**
(`SMB_PlanetZebes.pms`) and **Saffron City** (`SMB_SaffronCity.pms`) — picked at random
for every online match and offline practice. Each fighter has **3 stocks**; a round is **1:30**, won by most points (+2 a kill,
+1 top damage on a selfkill, -1 a selfkill; ties to kills, stocks and less damage). The
fight starts with everyone under parachutes and some guns on the floor. A death costs a stock
and waits **5 seconds**, then respawns near the living fighters under a parachute with a
**5-second shield**; the core Soldat ragdoll falls, bleeds and stays until respawn, with
head/limb kills severing and heavy blasts gibbing. The core world steps movement and
combat at **native Soldat 60Hz speed** (one world step per tick) on the map's real polygons
(normal Soldat movement and stock gravity, **0.75% jet fuel**, glide roll), with gosteks, hitboxes,
bullets, trails and loose weapons at **native 1× Soldat size**. The fight maps themselves
(polygons, scenery and spawn points) are scaled to **2/3× (1.5× smaller)**, so the native gosteks read
larger in the smaller map. Each fighter is drawn in their own selected gostek — style, colours,
hair, headgear, chain and eyewear — with team colours and the client's classic-soldier override
disabled in the fight. The menu's **Super Soldat Mates** page explains the rules, holds its own
standard and alternate key/mouse bindings, and starts **offline PRACTICE** against 1–3
simple AI bots on a random map (continuous, no queue/rating). Online there are six roster
slots, weapon drops every 171 ticks (about 2.9 seconds, 2× the previous rate; including AK-74, Ruger 77, Barrett and Desert Eagles),
Berserk/Predator kits every 30
seconds, a 0.5s/2s-cooldown shield, and a separate free-for-all TrueSkill ladder on the website leaderboard
using the same ladder mechanic as deathmatch. The full
current reference is in the **Super Soldat Mates** section below; release notes below it
are history.

v0.45.0 moved the 3v3
gather ladder to **TrueSkill** (stored per-account mean and uncertainty, displayed on the
existing 1000 MMR scale), gives the waiting-room deathmatch a separate free-for-all
TrueSkill MMR with each round's top killer winning the map and rounds won recorded, saves
assists, and expands the leaderboard/profiles to the full end-of-round stat set. Headshots
now count real head hits and show as HS% of hits; accuracy is capped at 100%.

v0.44.0 brought Super Soldat Mates' final tuning: 2x horizontal motion, 6x gravity, jump force
2.88675, 4x side-jump lift and an 18.214 horizontal burst on the normal Soldat
jet/backflip move (Roll_Back); the invented air cannonball burst is gone. Attacks keep the
gostek's current pose and projectiles spawn from its hands; special input is more
forgiving with visible Ken/Blanka special effects; the Super Soldat Mates message log is timed player
chat only; the SELECT FIGHTER heading is removed; offline Super Soldat Mates training is in the main
menu under MINI-GAME below Customize (now named Super Soldat Mates). v0.43.0 tuned
Super Soldat Mates to 3x faster movement and 3x gravity with a stronger jump, made the jet a no-fuel
movement trigger with no fuel bar, let punches and powers combine with
running/rolling/prone/air, spawned projectiles at hand height, lowered the background
ground line halfway between the old deck line and the image bottom, allowed special
characters and spaces in clan tags/names, and showed `<clan tag> <account name>` on
gathers (32-byte wire name). v0.42.0 rebuilt Super Soldat Mates on the **real core Soldat movement**
(the same gravity, running, jumping, crouch/roll, prone, wall collisions and
fuel-limited jetpack as the game) with the melee buttons, hit detection and superpowers
layered on top. The backdrop is fitted whole (contained, never cropped), the overlay is
restyled in arcade neon colours, the movement guide is replaced by just the fighter
picker and superpower inputs, and the superpowers have dedicated sounds. It keeps
v0.41's default layout (LMB light, RMB jet, MMB secondary, M4 heavy, M5 block, X prone)
and v0.40's solo practice, the v0.39 batch
(numbered map picker, 10-second map-start countdown, 45-second player-pause
auto-unpause, rope in gather weapon selection, Super Soldat Mates keybinds/mouse aim, menu order),
effective-damage gather/DM stats (no overkill; M79/LAW still one-shot a 150-health
soldier) and the stats reset.

The in-game version of this guide, with the map notes and competitive advice, is the
website's **How to play** page (`platform/internal/web/templates/tutorial.html`).

## Format

| | |
|---|---|
| Players | 6, each with a Soldat Reloaded account |
| Teams | 3v3, balanced by MMR |
| Maps | up to 3: Alpha's pick, Bravo's pick, then an all-six map-3 vote if needed |
| Map length | 10 minutes |
| Map start | 10-second `MAP STARTS IN N` countdown before each map |
| Capture limit | 10 |
| Health | 150 per soldier |
| Respawns | 3 to 5 seconds after a death |
| Weapons | all guns, WM-v4 numbers, one grenade at spawn; rope gear available (Movement: Jets / Rope) |
| Damage stats | effective damage: each hit counts at most the victim's health before it (no overkill) |
| Series | best of three; 2–0 ends it after two maps |
| Draws | a map ends drawn when both teams have the same captures; a 1–1–1 or 0–0–0 series is a match draw |

### Damage stats and rope

**Damage stats** in gathers and the waiting-room deathmatch count **effective damage**:
each hit is recorded as `min(raw hit, the victim's health before the hit)`, so overkill
never inflates `damage_dealt` / `damage_taken`. A raw M79 hit of 200 on a victim with
130 health left counts 130; the same hit on a full 150-health soldier counts 150; a LAW
hit of 300 counts 150; a normal 20-damage hit counts 20. The post-gather damage totals,
damage ratio and MVP/assists use these effective numbers; damaging hits and kills are
still counted as before.

Weapon damage and gameplay health are unchanged: the M79 and LAW still one-shot a
150-health soldier, and normal public servers are unchanged. (v0.39.0 briefly changed
weapon damage; v0.39.1 restores normal gameplay and keeps only the stats fix.)

The gather and public-server weapon selection also allows the **rope**: the weapons
menu's Movement section selects **Jets** / **Rope** (the rope replaces the jet boots for
a soldier that chooses it), and the shuriken secondary is allowed too. The server's
default config has both `shuriken` and `rope` on.

### Client hub, gather limbo and the queue widget

The client's menus live in the **client hub window**, a **game window** follows the
Graphics settings (windowed at the chosen resolution, or fullscreen on the chosen
display), and the **queue widget** is the third purpose of the same window. The hub opens
on **Gather** (the first page on the rail; `-page:<name>` still picks another), and the
launcher starts the client there. Its window is **100% of the display it is on** by default
(`interface.hub_size`, 30–100%), fitted to the menu's 16:9 design layout — the menu lays
out at 960×540 (853 units across at a view 480 tall), and the window scales that layout as
a whole so it is never squeezed on a 16:10, 4:3 or ultrawide display (100% of 1280×720 is
1280×720; of 1920×1080, 1920×1080; of 1920×1200, 1920×1080). It is centred in the
display's **usable area** — below a top bar when the compositor can say where it is
(sway's workspace rect, Hyprland's reserved area), the whole display otherwise — and is
**opaque** by default (`interface.hub_opacity`, 20–100%). Both are under **Settings →
Graphics → CLIENT HUB** and apply at once in the hub (a size change waits for the mouse
button to come up, so the slider doesn't chase the window under the pointer). The Monitor
setting also picks the display
the hub is centred on (0, the primary, by default); Window, Resolution and Keep window on
top shape the game window, which is always opaque, and the queue widget is always on top.
Window opacity comes from GLFW's X11/Windows support: X11 window managers and Hyprland's
XWayland honour `_NET_WM_WINDOW_OPACITY`; sway doesn't read it, so the client sets sway's
own `opacity` command through `swaymsg`; Windows gets GLFW's layered-window opacity. A
native Wayland raylib backend has no window-opacity API, so there the window stays opaque.

Joining the public gather from the hub keeps the client in the hub while the queue fills.
The line connects to the lobby with `queue_only`, and the player is in **limbo**: queued,
the gather idle, and in neither waiting-room mini-game. The **limbo popup** appears over
the hub (or over the in-match waiting room when the player joined from a match) and
offers:

- **WAIT & MINIMIZE TO WIDGET** — the window becomes the queue widget;
- **PLAY DEATHMATCH**, **PLAY RUN** and **PLAY ROPE RUN** — join the dedicated waiting-room
  server for that mode. Each is an ordinary public server, capped at five players and also
  listed in the server browser. The gather queue's line stays connected, so the player's
  queue place is kept while they play there; when six are ready, ACCEPT brings them back
  to the gather;
- **PLAY SUPER SOLDAT MATES** — the game window opens on the queue's match and joins the
  gather server's fighting mini-game (any later queue-side mini-game added to
  `queue/limbo.odin`'s table is offered here too);
- **NOT NOW** — stay where you are; the queue keeps filling. **QUEUE OPTIONS** on the
  Gather page (out of game, or in game where it closes the settings first) reopens the
  popup, and the minimize key (Ctrl+F7 by default) also goes to the widget while in
  limbo.

The **queue widget** is a compact always-on-top borderless **horizontal bar**: 440×64 at
100%, a queue status line across the top (**GATHER QUEUE**, the count and the queued
players, truncated with `+N` when they don't fit) and the options below it — the wait's
status with a quiet "drag to move" hint, then **LEAVE QUEUE** (only a party's leader can
unqueue) and **OPEN** on the right. It scales as a whole with `interface.widget_size`
(70–150%; text, padding and buttons together) and takes `interface.widget_opacity`
(20–100%), both under **Settings → Graphics → QUEUE WIDGET**; the default is 100%. It is
dragged by its body (buttons excepted) and can be moved between displays. It stays on the
desktop's usable monitor areas: a place covered by the monitors is kept, so it follows
the pointer across the seam between side-by-side displays, while a place that would hang
off the desktop or fall into the empty space left by displays of different shapes clamps
to the nearest monitor's usable area. Its remembered place is clamped the same way when
it returns.

- **Hyprland**: its XWayland window manager ignores `SetWindowPosition`, EWMH
  `_NET_WM_MOVERESIZE` and `_NET_WM_STATE_ABOVE`. When `HYPRLAND_INSTANCE_SIGNATURE` names
  its IPC socket, the client floats the window (`setfloating`) and moves/resizes it with
  `movewindowpixel exact` / `resizewindowpixel exact`; the hub and a windowed game are
  placed the same way, inside the monitor's reserved area from `j/monitors`. The widget is
  pinned (`pin`) while it is up — a floating window on every workspace and above normal
  windows, Hyprland's nearest always-on-top (it has no plain always-on-top state) — and is
  unpinned, then focused and raised (`focuswindow`, `alterzorder top`), when it leaves for
  **OPEN** or ACCEPT. The drag follows the pointer through the IPC, and a half-second poll
  adopts a move made in Hyprland itself so the bar is remembered there; a move outside the
  monitors is clamped back to the nearest usable area;
- **sway/XWayland**: sway ignores `SetWindowPosition`, ignores `_NET_WM_WINDOW_OPACITY`,
  and its plain `move position` is **relative to the workspace** (the output's x plus the
  bar), so all sway placement is done over its IPC socket (`$SWAYSOCK`) with
  `move absolute position` — the coordinates raylib reports are desktop coordinates, and
  `move position` used to put a window on a right-hand monitor one output too far right
  (where the widget then disappeared off-screen). The client floats the window, resizes it
  (`resize set`), moves it, makes the widget **sticky** (on every workspace) and focuses
  it; a top bar's height comes from sway's visible workspace rect, so the hub is centred
  below it and the widget starts at the top right of the usable area. The widget's drag is
  the client's own (X pointer via `XQueryPointer` + `move absolute position` per motion)
  rather than an EWMH grab, so the release can't be swallowed by the compositor and the
  bar isn't left stuck. sway's `opacity` command sets the window opacity, and fullscreen
  uses sway's `fullscreen enable/disable` (synchronously);
- **Windows and other X11 window managers**: the client's own `SetWindowPosition` drag,
  with X11 window opacity through GLFW, and the Win32 restore/raise calls on Windows.
  Windows' borderless window is given `WS_EX_APPWINDOW` (plus a minimize box and system
  menu) so it is a real taskbar and Alt+Tab window with its icon, stays on the taskbar when
  minimized and can be restored from it. Its drag reads the absolute pointer with
  `GetCursorPos` and the window with `GetWindowRect` (physical screen pixels), so moving
  the window never feeds raylib's window-relative mouse back into the drag and makes the
  bar race toward the corners; each monitor's work area comes from `GetMonitorInfoW`,
  excluding the taskbar. On X11 the drag is the client's own everywhere: EWMH
  `_NET_WM_MOVERESIZE` was meant to hand it to the window manager, but a manager can list
  it in `_NET_SUPPORTED` and still do nothing with the message (Cinnamon's muffin starts
  neither a move nor a pointer grab for one), and with the bar not following, the pointer
  leaves it and the release lands on another window. Other Wayland compositors have
  no common window-positioning protocol for XWayland clients: the client asks through
  EWMH/`SetWindowPosition` and the compositor may keep its own placement, drag or
  top-most choice.

It returns where it was last put; **OPEN** brings the hub or the waiting room back. The
queue widget replaces minimize-to-tray and its system-tray icon, which are gone: the
minimize key turns the window into the widget while queued in limbo, and otherwise
minimizes to the taskbar (on Windows the borderless window is a normal taskbar/Alt+Tab
window, so it stays on the taskbar when minimized; on sway X11 iconify is a no-op, so the
window stays where it is). A widget
that loses its queue, or whose line is lost, returns to the screen under it.

Every gather requires all six players to accept before it starts, whatever the queue: the
public/standalone queue (solo, friend party or a mix) or a clan 3v3 challenge. When six
players are queued, the 20-second **ACCEPT** window starts.
The game window comes back at the Graphics settings even if the player was in the widget
(the match opens on the hub's line; while a map is still coming the hub shows the same
ACCEPT panel), focused and kept on top for the window, with any open settings or HUD
menus closed. On Linux, fullscreen is EWMH `_NET_WM_STATE_FULLSCREEN` (sway's `fullscreen
enable` under sway) rather than raylib's borderless toggle, which briefly turned
decorations back on when leaving fullscreen and let sway restore the hub 4×27 px too
small and off-centre. ACCEPT is modal: Escape closes an open menu but never opens one
over it, and only the six queued players see the popup.

Teams are not shown while the six decide: the public split is computed only after the
sixth accept, and a clan challenge's accept panel lists the six names without team order
so it does not reveal which party is Alpha and which is Bravo. The panel shows the
countdown, the six players with their accepted marks, and **ACCEPT** / **DECLINE**.

If someone declines, they leave the queue (a friend or clan party is unqueued whole and
kept formed); the other public-queue players wait for replacements, and in a clan
challenge the other party stays waiting for a new challenger. If the window runs out,
players who did not accept are removed and put on the 30-second queue cooldown; a party
with a non-accepter is unqueued whole, while fully accepting queued players stay in the
queue (a fully accepting clan party stays waiting). A still-queued player is back in
limbo (the widget if it was left there, or the waiting room). A gather redirect from the
lobby to its worker keeps the game window while the worker is joined; a player already
in a mini-game has the match open, so ACCEPT appears over the game there as before.

Starting Offline Play or offline Super Soldat Mates practice, or connecting the main line
to another server, leaves the public queue first (the gather line closes). Picking a
dedicated waiting-room server does not: it uses a second connection while the queue line
stays open. A hub still connected
after leaving the queue shows **DISCONNECT** on the Gather page, and the last server
warning or chat line (a refusal, the accept cooldown, "Gather ready!") is shown there too.

### Queue, parties and teams

The gather server owns **one queue** and runs the 3v3 when six are ready; the deployment
runs two standalone gather servers (NMS and Mach), each with its own queue. A finished
gather returns its players to its queue. The three dedicated waiting-room servers run
beside them for the queue's waiting games. The out-of-game Gather page (account, server
addresses and queue) and the in-game **Gather** tab under **Esc → Settings** — a
clean, dark, semi-transparent page over the game like the other Settings pages, with
**RETURN TO GAME** — put **JOIN PUBLIC GATHER** first/top on its own, with **JOIN
FRIEND QUEUE** and **JOIN CLAN QUEUE** below it; the main page's account and
server-address settings sit below those. **JOIN PUBLIC GATHER** joins
the public queue, as a solo player or as the leader of a Friends party queueing the whole
party. Outside a connection it connects to the gather server with `queue_only` and, for a
signed-in player, automatically queues the public gather; the player stays in the hub's
limbo where the popup offers the widget, the dedicated Deathmatch/Run/Rope Run waiting
servers, Super Soldat Mates or staying in the client (the page notes "Joining the public gather
queue..." while the connection and queue state come up; a full queue or a wait for a free
gather server is waited out, and CANCEL or sign-out clears the pending join). Once
connected, **JOIN PUBLIC GATHER** joins the queue directly; a queued solo player or party
leader sees **LEAVE QUEUE**, and a non-leader party member sees **IN QUEUE**. The first
six players in the public queue form the next gather (solos, friend parties, or a mix of
both; at most two friend parties can be in the public queue at once). When six are queued
and a gather server is free, the accept window opens for them. Once all six accept, the
gather starts on that server (a standalone server starts it itself; the older lobby
handoff redirects the six to a worker). A queued player on a dedicated waiting-room
server is pulled back to the gather; that waiting server stays up for everyone else. When
the gather's 45-second honour and 30-second stats screens end, its players return to its
queue. All six ready on the honour screen ends that wait early.
**JOIN CLAN QUEUE** opens the clan party menu for the clan 3v3 below. The old exclusive
Open, Clan and Friend queue modes are gone: only one waiting queue exists at a time, and
parties are how players group up.

Waiting-room **games** are secondary to the queue: the dedicated **Deathmatch**,
**Run** and **Rope Run** servers (five players each) and the gather server's
**Super Soldat Mates** (up-to-six-fighter free-for-all). They run while the public
gather queue fills, and the queue keeps filling while they run; when the sixth player
arrives the accept window opens, and when all six accept the gather starts. A queued
player on a dedicated server leaves it and returns to the gather, while that server stays
up for everyone else. Super Soldat Mates ends with the gather. The dedicated waiting
servers are also ordinary public servers, so players may join them directly from the
server browser. Playing a waiting game never takes away a queue place. The queue's
limbo popup and the in-game Gather tab choose them; Super Soldat Mates fighters are
picked inside the Super Soldat Mates overlay. The gather server's older in-match
deathmatch (`/dm`) still exists, but the client's queue choices use the dedicated
Deathmatch server.

The server splits the six into teams of three by choosing the split whose two MMR sums
are closest, **keeping every friend party whole on one team**. The highest-MMR player on
each team is that team's captain. One team is Alpha, the other Bravo.

### Parties and the clan 3v3

Waiting-room parties are separate from the queue: a party can be formed while the other
queue waits, and it is only queued when its leader sends the queue action. Every player
is in at most one party, a party has at most three members (leader plus two), and a
player can hold one pending invite. The party state travels in `Msg_Gather_Party`:
party kind, leader and members, whether the party is queued, the eligible invite
candidates (up to 8), any incoming invite, and whether a clan party is waiting and which
clan it is.

The Gather page (out of game and the in-game **Gather** tab) opens the same friend and
clan invite subviews; each has a **BACK** button, the party's members and leader, any
invitation with **ACCEPT** / **DECLINE**, invite candidates with **INVITE**, and **LEAVE
PARTY**. The old transparent in-match queue panel and its inline Super Soldat Mates picker are gone:
the compact mini-game bar shows the queue state and mini-game controls, and the Gather
tab (or **GATHER MENU** on the bar, the same as Esc → Settings → Gather) handles parties
and the full queue. There is no Super Soldat Mates picker or deathmatch toggle on the Gather pages;
Super Soldat Mates fighters are picked only inside the Super Soldat Mates overlay.

**JOIN FRIEND QUEUE — friend parties.** **JOIN FRIEND QUEUE** opens the **FRIEND
QUEUE** subview and starts a Friends party for a signed-in solo player (or shows the
existing party; **START FRIEND PARTY** starts it if needed); the player becomes its
leader. A Friends party holds up to three players (you + two friends). The leader can
invite online friends who are not already in a party, queued, in a gather, or holding a
pending invite; the candidate list (`INVITE FRIENDS · x/3`) holds up to eight. Accepting
adds the invitee to the party, and a full party clears the leader's other pending
invites. The leader can only invite while the party is not queued:

- **JOIN PUBLIC GATHER** with a Friends party queues the whole party into the public
  queue. It needs room for every member up to six, no clan party waiting, and fewer than
  two friend parties already in the public queue. Solos or another friend party fill the
  remaining places; the MMR split keeps each friend party whole.
- **LEAVE QUEUE** by the leader unqueues the whole party but keeps it formed. A party
  member cannot leave the queue alone; they use **LEAVE PARTY**. Leaving the party (or
  disconnecting) removes the member from the party and, if it was queued, from the public
  queue. If the leader leaves, the party is disbanded and everyone is unqueued. Invites
  are cleared when the party queues.
- A non-leader member cannot start the public queue, and a player who is already queued
  must leave the queue before starting or joining a party.

**JOIN CLAN QUEUE — clan 3v3.** **JOIN CLAN QUEUE** opens the **CLAN QUEUE** subview and
starts a clan party; the player must be in a clan. The leader invites online members of
the same clan (candidates `INVITE CLAN MEMBERS · x/3`, not already in a party, queued or
in a gather), and the party needs all three members from the same clan before its
leader's **CLAN GATHER** enters the clan queue. Only one clan party waits at a time;
while it waits, its clan name and size are shown. A full clan party from a **different**
clan that enters CLAN GATHER opens the 20-second accept window for all six:

- The waiting party will be **Alpha** and the newcomer **Bravo**; there is no MMR
  balancing because the two clans' parties are the teams. During the accept window the
  names are listed without team order and no teams are shown; once all six accept, the
  highest-MMR player on each team is its captain. The rest of the gather is normal: map
  votes, best of three, stats, honour and MMR.
- A decline unqueues the declining player's party (it stays formed) and leaves the other
  clan waiting for a new challenger. When the window times out, a party with a
  non-accepter is unqueued (its non-accepters go on the 30-second cooldown), while a
  fully accepting party stays waiting in the clan queue.
- A challenge from the same clan is refused. A clan party also cannot enter while the
  public queue has players, and the public queue is closed while a clan party waits. The
  two waiting queues therefore never coexist, though parties can still be formed and
  invitations sent.
- As with friend parties, only the leader can enter the clan queue. A non-leader member
  leaving or disconnecting cancels the clan wait (the party stays formed with the
  remaining members); the leader leaving disbands the party and cancels the wait.
- If the waiting party's members are no longer all present when a second clan party
  arrives, the stale wait is dropped and the newcomer waits instead.

When a gather starts or the server returns to idle after the stats screen, every party is
dissolved and the queue resets.

### Map vote

Each gather map — map 1, map 2 and map 3 — starts with a **10-second ready-up
countdown** once it has loaded. The round is held paused with `GET READY` and
`MAP STARTS IN N` in the centre of the screen (not the normal pause banner); `!p` and
`!up` are refused during it, and a player joining mid-countdown sees the remaining
seconds. After 10 seconds the countdown clears and the map plays; an admin `/unpause`
can end the hold early.

Each gather draws a 15-map vote pool: the ten fixed classic maps (Guardian, Rotten,
IceBeam, Wretch, newLava, Mint, Pod, Spark, Campeche and Blade) plus five randomly chosen
from the rest of the competitive CTF map pool (45 maps in total, including Chispas and
redshep). The maps' `.pms` files live under `assets/data/maps`; a map's own textures and
scenery live in a folder of its name beside them (`assets/data/maps/<map>/...`). Mint uses
its original map and the classic mod's textures; its description carries a mental health
reminder.

1. **Map 1 — Alpha's turn.** All fifteen maps in this gather's pool are candidates. Only
   Alpha's three players can vote. They have 60 seconds and can change their vote while
   the timer runs; a unanimous team vote starts the map immediately.
2. **Map 2 — Bravo's turn.** Bravo votes on the fourteen maps that are not map 1, again
   for 60 seconds; a unanimous team vote starts the map immediately.
Unanimous votes start at once: if every eligible voter (the three on the voting team, or
all six on map 3) picks the same candidate, the vote resolves immediately instead of
waiting for the minute.

3. **Map 3 — all six vote.** If one team has won both opening maps, the gather ends.
   Otherwise — at 1–1, 1–0, 0–1 or 0–0 — **all six players** vote on the thirteen maps
   that are neither map 1 nor map 2, for 60 seconds. The map with the most votes loads
   with the same map-start countdown as any map. If maps are tied on votes, the server
   chooses at random among the tied maps.

The map picker is a modal, dark settings-like overlay: the map
is dimmed behind a strong dark panel, and the in-game pointer is shown so clicks are
visible. Its title says whose pick it is (`MAP 1 OF 3 - ALPHA'S PICK`, `MAP 2 OF 3 -
BRAVO'S PICK`, or `MAP 3 OF 3 - ALL SIX PLAYERS VOTE`) and the line under it says who
may vote and how. Every candidate map is a compact button with a key badge as its
hotkey hint (1..9, 0, Q, W, E, R, T in pool order; the list is compacted for later maps,
keeping badges and keys equal), the map's name, and a plain count to the right of the name:
`No votes yet`, `1 vote` or `2 votes` on a
team's pick, or `Alpha 2 · Bravo 1` on the all-six vote. A summary above the list names
the voted maps rather than showing
code-like numbers (`Alpha: Guardian (2 votes), Mint (1 vote)`). The
selected map has a bright accent border, so the choice remains clear without a text tag.
eligible players vote by clicking a map or pressing **1–9**, **0** or
**Q/W/E/R/T** (keypad digits count too); the vote goes to the displayed map and can be
changed until the timer runs out. On map 3 the hint says the two played maps are out. The
other players follow the count. The last five seconds of map voting play the map
countdown signal. The old top-centre
`GATHER #… · MAP #… · ALPHA x - y BRAVO` score box is gone; the series score is on the
scoreboard (`F1`) and the gather screens. The footer reads "Most votes wins. A tied team
vote goes to its captain's pick; an all-six tie is random."

The highest vote wins. On maps 1 and 2, if two or more maps are tied, the voting team's
captain's vote decides when it is for one of the tied maps; otherwise the server chooses
at random among the tied maps. On map 3 all six votes count and a tie is drawn at random
among the tied maps. A ballot with no votes leaves every candidate tied, so the map is
random.

After map 3, the team with more map wins takes the gather. Equal map wins is a draw.
Only completed gathers count toward profiles and MMR.

### Leaving, reconnecting and cancelling

If a player disconnects while a gather is running (map vote, a map, the map-3 vote, or
the honour/results screens), the match **continues** with the players who
are still there — 3v3 becomes 2v3, 1v3, and so on. The server holds the disconnected
player's seat, team and recorded stats for that account; no other account can take the
seat or join the running gather. The same account can click **JOIN PUBLIC GATHER** and
reconnect: it is placed back on its team and continues the same series. The client
remembers the gather worker it was last on and tries it first, reclaiming the reserved
seat; if it reaches the public lobby instead, the lobby redirects an account that is
still in an active assignment back to that worker. The
players still connected can use `!p` to pause while they wait for the returner, and the
normal 45-second pause limit applies.

A running gather is cancelled only by **`!cancel`**: a majority of **each** team — two of
the three players on Alpha and two of the three on Bravo — must type it. Votes are per
player and stay counted if a voter disconnects; one vote per team only announces the
running count. Once both teams have two votes the gather is aborted (no stats and no MMR
change) and the queue opens again. Disconnects alone no longer void a gather. A player
who disconnects before the six are locked in is removed from the queue as described
under parties. Disconnecting after the series is decided does not cancel it; honour
picks made before leaving still count.

A team can also concede, but only when **all three** of its players agree:

- **`!ff`** surrenders the gather. The opponent wins the match; the completed maps and
  their stats are kept, the unfinished map (if one is being played) is not recorded, and
  the result updates MMR. It works during a vote, a map or the map-3 vote, but not after
  the series is decided. Its votes last for the whole gather.
- **`!ffr`** surrenders the current map to the opponent and the series continues. It is
  available only after **one minute of actual round play** (the round clock must have run
  for 60 seconds, so pauses and the ready-up hold do not count), and only while the round
  is playing. The three votes reset for each map. The opponent gets that map win; the
  other map results and the series continue normally.

Both concessions count a voter's vote across a disconnect and announce the running team
counts. A player must be one of the six in the active gather to use them.

### Honour and the stats screen

When the series is decided, the server opens a 15-second **honour** screen instead of
returning to the queue. Each player sees the other five players as gosteks with the
weapons they finished with, and can give one **honour** and one **dishonour** to any of
them, teammate or opponent. Both picks are optional; a player cannot give both to the
same person. Clicking another player in the Honour or Dishonour mode selects them, and
clicking them again clears the pick. **Continue** locks the picks. The screen moves on
as soon as every player still in the gather has continued, as soon as every remaining player has given both an honour and a dishonour, or when the 15 seconds run
out.

The picks are written to `gather_honours`, one row per honour or dishonour given. The
website's gather leaderboard shows a separate **Honour** score: honours received minus
dishonours received. Player profiles show the received counts and the score, and
`/api/me`, `/api/players/{username}` and the leaderboard API include `honour`,
`dishonour` and `honour_score` on the account. Honour does not affect MMR or the
player-score order.

The **stats screen** follows for 15 seconds. It shows the series result and maps, each
team's per-player and team averages per map, the 1–10 soldat-stats-web player rating,
and the honour and dishonour each player received. The numbers sent in `Gather_Summary`
are the series totals plus each player's counted maps (`rounds`) and rating; the client
divides the totals by the rounds for the per-map averages and shows the rating. When the
stats screen ends the queue reopens, and the waiting room returns to a paused
deathmatch map.

**Assists and MVP.** An assist is credited to the most recent teammate (other than the
killer) who dealt at least 25% of a full life (37.5 damage) to a victim in the five
seconds before that victim was killed; one assist per kill, and self-damage, bots and
suicides never count. The series MVP is the player with the highest soldat-stats-web
score in the gather, the mean of their counted maps' 1–10 ratings (the two lanes and
their calibration are described under Stats below). Ties break by more kills, more
assists, more captures, more damage dealt, fewer deaths, then lower slot. The stats
screen marks the MVP with a banner and highlights the row. Assists are also saved in
`player_map_stats`, so the profile and leaderboard show career assists alongside kills
and deaths; they do not themselves move MMR.

### Dedicated waiting-room servers

The deployment runs three separate public servers for the queue's waiting games. They
are ordinary game servers — the same ones players join directly from the server browser
— and each is capped at five players (`max_players` in `server.config.mjson`, or
`-maxplayers:5` on the command line):

| Server | Default address | Mode |
|---|---|---|
| Deathmatch | `soldat.c0ns.gripe:23075` | `-deathmatch -time:10 -maps:Arena,Arena2,Arena3,Rok,Jungle -maxplayers:5 -stats` |
| Run | `soldat.c0ns.gripe:23077` | `-run -maxplayers:5 -gather-db:<path>` |
| Rope Run | `soldat.c0ns.gripe:23078` | `-rope -maxplayers:5 -gather-db:<path>` |

The Run and Rope Run servers use the ten default CTF maps with their routes. A
signed-in player's finished run is recorded on the global Run or Rope Run leaderboard;
offline Run/Rope practice stays local and unranked. The Deathmatch server records its
rounds in the same `deathmatch_rounds`, `deathmatch_stats` and `deathmatch_ratings`
tables as the gather server's older deathmatch.

A queued player chooses one of the three from the limbo popup. The client connects a
second line to that server and leaves its gather queue line open, so the queue place is
kept. When six are ready and the gather starts, the client drops the waiting server and
opens the gather match (or its ACCEPT panel). Leaving the waiting server normally also
keeps the queue. The three servers are independent: a player on one never blocks
another, and the server continues for everyone else when one player returns to a gather.

### Gather-server deathmatch (`/dm`)

The gather server still has its older in-match waiting-room deathmatch. While the gather
is idle (the queue is open), any signed-in player connected to the
gather server who is not in Super Soldat Mates can opt into the waiting-room **deathmatch** from the
in-match mini-game bar or the in-game Gather tab under **Esc → Settings → Gather**.
Opting in does **not** leave the gather queue. The deathmatch runs alongside Super Soldat Mates: Super Soldat Mates
activity never cancels it, and deathmatch players keep playing while others fight. A
player entering Super Soldat Mates leaves their own deathmatch place; the deathmatch pauses only if
the room drops below two players and resumes when two are in again. Joining the
deathmatch while you are in Super Soldat Mates is refused with "Leave Super Soldat Mates before joining the
deathmatch."

| | |
|---|---|
| Players | 2 or more signed-in players (no player cap); the clock waits below 2 |
| Teams | none: every soldier is on its own, with friendly fire |
| Maps | random from **Rok**, **Jungle**, **Arena**, **Arena2** and **Arena3**; no immediate repeat; CTF maps are never used for deathmatch |
| Map length | 5 minutes |
| Kill limit | none: the map always runs the full five minutes |
| Respawns | the gather server's 3 to 5 second waves |
| Weapons | all guns, WM-v4 numbers, one grenade at spawn |
| Winner | the player with the most kills at the five-minute end; ties share the map win (`won` on each `deathmatch_stats` row) |
| Rating | a separate free-for-all TrueSkill MMR (`deathmatch_ratings`), never the 3v3 gather MMR |
| Saved as | one `deathmatch_rounds` row and one `deathmatch_stats` row per participant |

The deathmatch is a waiting-room mini-game, secondary to the public gather queue: the
queue keeps filling during a round, and when the sixth player queues the accept window
opens; the deathmatch runs on while the six decide and ends once all six accept and the
gather starts. There is no player cap: any number of signed-in players can
join an active deathmatch, and the clock runs from two players up. The round starts
paused with nobody opted in and resumes when two players are in. It pauses again if the
room drops below two. At five minutes the clock's end freezes the score, the map is
saved, and the next random deathmatch map starts after the scoreboard countdown. If a
gather's sixth player queues while a deathmatch is running and all six then accept, the
deathmatch map is saved with reason `gather`, the free-for-all ends, and the six go to
the gather's team map vote. After the gather the waiting room resets to a paused deathmatch map and players
opt in again. Entering Super Soldat Mates is not a reason to cancel the deathmatch: the round keeps
its map, clock and pause state and can finish and rotate while Super Soldat Mates runs.

While the player is queued in limbo the limbo popup sits over the waiting room (and over
the Super Soldat Mates screen while spectating it); **NOT NOW** puts it away and the
mini-game bar below takes over, with **QUEUE OPTIONS** in the in-game Gather tab
reopening it.

The in-match waiting room and the mini-games share a compact **mini-game bar** at the
top of the screen (while the gather is idle): it always shows the public gather queue
state — `PUBLIC GATHER QUEUE X/6 · N left`, `... · you're in`, `... · gather under
way`, `... · closed while a clan party waits`, or `PUBLIC GATHER QUEUE 0/6 · 6 left` —
and the current mini-game and its controls. Above the buttons it shows the players in
the queue separated by ` - `. The buttons are solid-coloured: **LEAVE DEATHMATCH** /
**JOIN DEATHMATCH** (Alt+1), **LEAVE QUEUE** / **JOIN PUBLIC GATHER** (Alt+2),
**JOIN MATES** (Alt+3) and **GATHER MENU** (Alt+4), and the waiting room has **JOIN
DEATHMATCH**, **JOIN MATES** and **GATHER MENU**. **GATHER MENU** opens the in-game Gather
tab directly (the same as Esc → Settings → Gather). A pending party invitation still appears below the bar,
and chat stays available (the bar does not cover the chat console or prompt). The
Escape menu offers **Leave deathmatch** for players in it. The old transparent queue
panel is gone; the Gather tab handles parties, invitations and clan queues in game.

The in-match mini-game bar (waiting room and active deathmatch) and the in-game Gather
tab have the JOIN/LEAVE DEATHMATCH toggle; from chat, `/dm` (or `/deathmatch`) toggles
it too, including while spectating; the toggle is refused while you are in Super Soldat Mates (leave
Super Soldat Mates first).

Each deathmatch round is a map: at the end (the five-minute clock, or one ending for a
gather or server stop) the player with the most kills wins it; equal top kills share the
win. The win is stored on the players' `deathmatch_stats.won` rows. The separate
**deathmatch ranking** is ordered by the free-for-all TrueSkill MMR, then rounds won,
kills and fewer deaths; `DEATHMATCH` MMR is recalculated for all participants from the
round's kill order, pairwise against every other participant (ties are draws), and never
moves gather MMR. Deathmatch kills and deaths do **not** affect gather MMR. The website's
**`dm`** leaderboard tab (`/leaderboard/dm`) shows the Deathmatch ranking, `/api/deathmatch` exposes the same
list, and `/api/me` and player profiles include a `deathmatch` career block with its
MMR, rounds, wins, win rate and headshot rate. The DM map pool lives under
`assets/data/maps` and is separate from the 15-map gather pool.

### Gather servers and the old lobby handoff

The deployment's two gather servers are **standalone** (`-gather`): each owns its public,
friends and clan queue and runs one gather at a time. The NMS server speaks the current
wire at `soldat.c0ns.gripe:23076`; the Mach server speaks v0.14.0's wire at
`soldat.c0ns.gripe:23074`. They share the SQLite database with the platform and the three
dedicated waiting-room servers. Only signed-in players can queue; guests may still join
the public servers. A signed-in player's token identifies their account and their
deathmatch and run results are saved in the shared tables. Only registered participants
are recorded in `deathmatch_stats` and `deathmatch_weapon_stats`; a round with no
registered players writes nothing. A registered player who joins mid-round is recorded
from that point. Weapon rows are written for every weapon with a shot, hit, damage or
kill during the map/round in `gather_weapon_stats` and `deathmatch_weapon_stats`.

The older **lobby** mode (`-lobby`) and **worker** assignment handoff are still supported
for other deployments. A lobby owns the queue; when six players are ready it writes their
accounts to `gather_assignments` and sends each a redirect (`Msg_Gather_Redirect`) to an
idle worker (`-gather-worker:<public host:port> -gather-lobby:<lobby address>`). The six
reconnect to the worker and it starts the gather with the lobby's teams and captains.
Workers advertise themselves in `gather_workers`, heartbeat every second, and a lobby
only assigns a recent, idle worker. When the match ends, or is aborted, or its assignment
expires, the worker sends its six players back to the lobby and becomes idle. The
coordination rows are transient and are not part of the competitive stats reset.

### Super Soldat Mates: waiting-room fighting minigame

**Super Soldat Mates** (SSM) is the waiting room's
free-for-all fighting mini-game for signed-in players, and the main menu's offline
practice mode. The name is **Super Soldat Mates**; SSM is the internal identifier in source, wire
messages and API/DB names. Its leaderboard is the **`ssm`** tab of the website's
Leaderboards page at `/leaderboard/ssm` (the `/ssm` and `/super-soldat-mates` URLs
redirect there).

**Format and stage.** Up to **six fighters** share one round on one of six real Soldat
maps, chosen at random: **Peach's Castle**, **Sector Z**, **Dream Land**, **Hyrule
Castle**, **Planet Zebes** and **Saffron City**. Each has **3 stocks**. A round lasts **1:30**;
the winner is the fighter with the most **points**: **+2** for a kill, **+1** for the player
who dealt the most damage to a fighter who then selfkills, and **−1** for a selfkill.
Points ties go to more kills, then more stocks, then less damage taken. The fight begins
with every active fighter dropping in under a **parachute** above its stage start while
some weapons already lie on the floor; the bell starts the fall. A death costs one
stock, then waits **5 seconds** and respawns near the average position of the living
fighters, high above the stage under a parachute with a **5-second spawn shield**. A
fighter with no stocks is out for the rest of the round. The ordinary world renderer
draws the chosen map's real polygons, texture and scenery full-screen; `Doesnt` polygons
are backdrop and `Bloody_Deadly`/`Deadly` floors kill instantly. The client's forced
sky and polygon-colour settings do not apply to the fight maps. Movement is real Soldat
movement at **native Soldat 60Hz speed**: running, jump, crouch/roll, prone, glide roll
and a jet tank at **0.75% of the map's real jet fuel**. Soldier gravity is stock Soldat
1:1 with no map-scale compensation. The fight map's polygons, texture,
scenery and spawn points are scaled to **2/3× (1.5× smaller)**; gosteks, hitboxes, bullets, trails and
loose weapons stay at native Soldat size. The camera auto-zooms over all active fighters,
including a Predator-hidden one, exactly as before.
Only the round timer at the top and each fighter's profile — points, weapon and charges
above the name, stocks and life percentage below — clutter the fight; lobby buttons
appear only outside a live round of your own.

**Weapons and kits.** There are no starting guns, grenades, powers or map pickups. Some
weapons (up to four) are already lying on the floor when the fight starts, and another
falls every **171 ticks (about 2.9 seconds, 2× the previous rate)**: **USSOCOM** (12
bullets, no reload), **Desert Eagles** (3 trigger pulls; each fires a pair of 4.9%
bullets; no reload), **AK-74** (10 bullets, no reload; three times USSOCOM's per-bullet
damage), **Ruger 77** (2 bullets, no
reload), **Barrett** (uncharged — R loads its one round, the gun disappears after that
shot), **LAW** (uncharged — R loads it, fire crouched or prone), **M79** (uncharged — R
loads its one grenade; it disappears after the shot), **Spas-12** (3 shells, no reload;
it disappears after its last shell), **Chainsaw** (50 charges, no recharge), **Knife**,
**Shuriken**, or the **Jedi/Sith Lightsaber**. The Lightsaber uses a tenth of a life (one
fifth of the knife's stock 50%) and has **triple effective melee reach**; its blade and
hitbox follow your aim, and it swings at knife/punch speed but a damaging hit starts a
**one-second cooldown**. It has a Star Wars-style hum while held and swing/hit sounds; it
**cannot be thrown as a damaging knife** — F throws/drops it like a normal gun, harmless,
and it can be picked up again. Pickups fill the primary and secondary slots; Q switches
between them. Loose weapons are core Verlet things that tumble and spin as they fall with
**1.2× gravity**; their rotation is sent in the frame so the client draws the gun at its
real angle. They vanish after 10 seconds on the ground (knives stay), and a weapon whose
last charge/bullet is spent disappears from the hand. F throws/drops the held weapon like
Soldat. Every **30 seconds** a kit drops, cycling **Berserk** (4× damage for 7s, with the
gostek pouring blood) and **Predator** (invisible to enemies for 14s, hiding only the
body — its profile and the camera's framing still include it).

**Damage and shield.** Hit locations apply to all gun and melee damage: **1.5× head, 1× torso, 0.5× legs/feet**;
knife and thrown-knife headshots are **3×**. Punch takes 7% of a life, Knife and Lightsaber
10%, Chainsaw 2.7% per hit; USSOCOM is a further fifth of normal (1/25 before hit
locations), AK-74 three times that (3/25), Spas-12 keeps its normal pellet damage at the
one-fifth scale; Desert Eagles are 4.9% per bullet, Ruger 77 25%, Barrett 50% (before hit
locations). M79 blasts hit for a flat **full life (100 HP)** per hit and are capped there,
including after Berserk; LAW blasts stay at a flat **50% of a life (50 HP)** and capped;
neither uses hit locations. The
rebindable **Block** key raises a shield for **0.5 seconds** with a **2-second cooldown**:
it blocks attack damage (not deadly map floors), uses the electric_ring effect and is
drawn at 0.25× its previous rendered size. Shielded hits play a quiet shield tick, not the loud hit
samples.

**Deaths and sounds.** Every damaging hit sends a blood cue and draws a blood burst at the
point struck, on all body parts. Deaths use the core Soldat ragdoll corpse simulation: the gostek
falls, tumbles and collides with the map, sprays and drips blood, and stays on the field
until the fighter respawns; head/limb kills sever or decapitate and heavy blasts can gib.
The game plays Soldat samples for gunfire, hits, deaths, explosions, wall knocks,
pickups, respawns, jet loops and a managed chainsaw loop; the Lightsaber has its own hum,
swing and hit samples (and a lightsaber hit does not play the generic hit sample).
Footsteps, jumps and landings are kept at **5% volume**. Quick kills show
**DOUBLE KILL**, **TRIPLE KILL** and **MULTI KILL** banners with a multi-kill sound to
the killer; every kill also shows **You killed <player>** or **Killed by <player>** like the
normal Soldat feed (the frame's kill cue carries the killer and victim slots).

**Controls.** The main menu's **Super Soldat Mates** page lists and rebinds its own
standard actions — move left/right, jump, crouch, prone, jet, fire, switch weapon, reload/
charge and throw/drop — and its alternate fighting actions: fight left/right, jump,
crouch/roll, jet, prone/glide, shield, two alternate fire buttons and alternate throw/
drop. Defaults follow Soldat (WASD/arrows, LMB fire, RMB jet, Q change, R reload, F
throw/drop, mouse 5/L shield). Either the standard or alternate binding works in Super
Soldat Mates, and Escape still opens the menu.

**Online queue and roles.** Super Soldat Mates is secondary to the public gather queue:
the queue keeps filling while a fight runs, and a strip above the fight shows gather
progress. When the sixth queued player joins, the gather starts and the mini-game ends.
The first roster slot is the waiting champion; further joiners fill up to six roster
slots, and a joiner during a live round enters that round. Every finished non-practice
match records all participants' kills, deaths, damage and shots and updates their
separate free-for-all TrueSkill rating from their kills — the same ladder mechanic as
deathmatch. A match with no kills still records its stats, but moves no rating; draws
record stats without a win. The wait-region **PRACTICE** button lets the waiting
champion (or an idle mode) fight the idle **Training Dummy** alone: continuous, unrated,
with KO/stock resets, and a real join ends practice and starts a match. Practice writes
no rating or stats. The separate **Super Soldat Mates MMR** starts at 1000 and never
changes gather MMR. The overlay supports player chat (`T` public, `Y` team, `/`
commands) and works alongside the waiting-room deathmatch; joining one leaves that
player's place in the other, and a gather start cancels the mini-game.

**Offline practice (main menu).** **Super Soldat Mates** has its own main-menu page
(under **MINI-GAME**, below Customize). Pick **1, 2 or 3 simple AI bots** and press
**PRACTICE**: a random one of the six maps, real Soldat movement, the full core combat
and all the same weapons, kits, ragdolls, sounds and rules above; no server, account,
queue or rating. Practice is continuous: a stock loss respawns after 5 seconds, and a
fighter who loses all stocks starts another three. **BACK TO MENU** or Escape leaves.

**Rating and website.** The **`ssm`** leaderboard tab (`/leaderboard/ssm`) ranks Super Soldat Mates accounts by
Super Soldat Mates TrueSkill MMR, then wins, then kills, then fewer deaths, then username —
the same ordering and columns as the deathmatch ladder; only accounts with at least one
finished match appear. `GET /api/ssm` returns the same ladder; player pages and
`/api/me` carry the `ssm` career block (rounds, wins, kills, deaths, damage, shots,
ratios and MMR), shaped like the deathmatch block. The rating is separate from gather
and deathmatch MMR.


## Voice chat

Native voice chat works in the game on both gather and public servers. It is live only:
frames are relayed as they are captured and nothing is recorded or stored. Normal game
sound still plays on the system's default output; voice chat has its own output device
(raylib gives the rest of the game no output-device picker).

### Settings and defaults

The client's **Settings → Voice** tab controls it. The config fields and defaults in
`client.config.mjson` (`core/resources/client_config.odin`) are:

| Field | Meaning | Default |
|---|---|---|
| `voice.mode` | `Off` (microphone and voice output disabled), `Listen_Only`, `Push_To_Talk` or `Open` | `Push_To_Talk` |
| `voice.input_device` | Microphone device name; `""` is the system default | `""` |
| `voice.output_device` | Voice output device name; `""` is the system default | `""` |
| `voice.input_gain` | Microphone gain, 0–200% | `100` |
| `voice.input_sensitivity` | Microphone sensitivity gate, 0–100%: 100 sends everything, 0 only the loudest speech (75 lets normal speech through while cutting quiet background) | `75` |
| `voice.output_volume` | Other players' voices, 0–100% | `80` |

The tab lists the current input and output devices, lets you refresh them, and says
plainly where the push-to-talk key lives. **Test microphone** starts/stops a local
monitor that plays your microphone through the voice output (gain applied, sensitivity
gate bypassed) so you can check it; it works even with voice chat `Off`, sends nothing to
the server, and stops when you leave the Voice tab or the menu or change devices.
Changes take effect at once. `Off` sends
nothing and plays nothing (received frames are dropped); `Listen_Only` plays received
voices without opening the microphone; `Push_To_Talk` sends while the key bound to the
**Push to talk** action (`+voice`) is held; `Open` sends continuously while joined to a
server.

**Push-to-talk key.** `+voice` is bindable on the Controls page under **TALK** and
defaults to **`n`**. It is read as a key, so pause, an open menu and the chat prompt do
not block it, and it does not take a key from chat. It also keeps working while Super Soldat Mates owns
this player's screen. Voice is not sent offline, in demos, or before the server's `Welcome`.

**Mute keys.** The same **TALK** group has five voice commands: `Shift+F1` toggles your
own microphone (silence sending, keep hearing), `Shift+F2` and `Shift+F3` toggle the
first and second companion in your voice channel (teammates in a team game or gather, the
other players in the lobby and deathmatch), `Shift+F4` mutes every companion or, pressed
again, unmutes them all, and `Shift+F5` deafens or restores both your microphone and
received voices. They are local to your client and print what changed in the console.
The F1 scoreboard shows a mic/deafen icon for a player's self-reported status in gray;
your own local mute of someone is red on your screen only. The gather vote screen shows each player's team and captain: Alpha uses red,
Bravo uses blue, and only a captain's `(C)` marker uses that team's color. A green microphone
beside anyone whose voice frames are arriving; activity fades after half a second
without frames.

### Channels and the server relay

Each frame is 16 kHz mono signed 16-bit PCM, 20 ms long (320 samples, 640 bytes, 50
frames per second), carried in the unreliable `Msg_Voice` (`slot`, `seq`, `data`). The
server (`apps/server/voice.odin`) reads each frame, overwrites its slot with the sender's
real slot, and relays it to every joined player allowed to hear it; malformed frames,
frames from unjoined players and frames from a spectator in a team game are dropped. It
keeps nothing.

- **Lobby, waiting room and deathmatch / Super Soldat Mates:** every joined player except the sender
  hears you, spectators included. On the gather server this is the idle phase (the
  waiting room, and the deathmatch and Super Soldat Mates, whether one or both are running). On a public server it is anything that is not a
  CTF round in progress: the pre-round/waiting lobby, the end of a round and deathmatch
  mode.
- **Team games and active gathers:** only your teammates hear you, and you only hear your
  teammates. A gather is team-only from its vote through its playing maps, honour and
  results screens. A public CTF round is team-only while it is playing. Spectators are
  not on a team, so in team voice they neither hear nor speak; other spectators cannot
  be heard either.
- A player only ever receives frames from other joined players; the sender never hears
  their own voice back.

The client tracks that same rule: when the gather becomes active (moving from the
waiting room into the team-only channel) it shows a **TEAM VOICE CHANNEL** banner and a
console line ("Only your teammates can hear you now."), and when the gather ends and
the room is all-chat again it shows **WAITING ROOM VOICE** ("Everyone in the lobby can
hear you again."). The same notice appears on a public CTF round's start and end.

The wire is **VERSION 58** (this tree): wire 57 and older clients are incompatible and
must update. Wire 58 adds the Run and Rope Run game modes to `Msg_Map` (NMS-only);
wire 57 adds `auto_resume_seconds` to `Msg_Pause` for the last five seconds
of a player's 45-second auto-unpause warning; wire 56 adds reliable self-reported voice
mute/deafen status to the roster;
wire 54 adds each gather roster entry's live voice activity to
`Msg_Gather_State` and the rating/counted rounds to `Msg_Gather_Summary`; wire 53 adds
the gather accept phase and per-team vote counts; wire 52 adds the `!up` resume countdown
seconds; wire 51 adds the queue player names to `Msg_Gather_State`; wire 50 adds the `queue_only` flag to `Msg_Hello`, so JOIN PUBLIC GATHER
connects and queues without entering the lobby deathmatch while a direct public-server
join enters and respawns in it; wire 49 adds the public lobby's gather redirect (`Msg_Gather_Redirect`), so
queued players move automatically from the public deathmatch to a gather match server; wire 48 adds each Super Soldat Mates roster fighter's selected gostek look so remote
players render their own skin; wire 47 restored native 1x Soldat movement, gosteks, hitboxes,
bullets and weapon size in Super Soldat Mates while scaling the fight maps to 2/3× (1.5× smaller); wire 46 added Super Soldat Mates round points, weapon-drop rotation and hit-blood cues; wire 45 added the Super Soldat Mates killer/victim kill cue and raised the frame's sound-cue capacity; wire 44 added the shuriken-deflection cue; wire 43 added the lightsaber-hit and double/triple/multi-kill cues; wire 42 added the lightsaber weapon value; wire 41 added the corpse/death pose data; wire 40 added the Super Soldat Mates sound cues; wire 39 added the respawn parachute flag and the held weapon's ammo to the Super Soldat Mates frame; wire 37 added
each fighter's lives and shield state; wire 36 added the weapon change/reload input bits;
wire 35 added the
six-fighter roster, aim input, and weapons/kits/drops/bullets to the Super Soldat Mates
state/frame; wire 34 added `map_name` to `Msg_SSM_State`; wire 33
added `downroll` to `Msg_Map`; wire 32 added `glide_roll_dir` and `glide_roll_used` to
the owned soldier controls for the core glide roll. Wire 31 changed no message layout; it requires the
fixed Super Soldat Mates client assets and pose/effect code (wire 30 added
`primary_power`/`secondary_power` to `SSM_Player`
and `Msg_SSM_Action`; `fighter` remains the legacy gostek archetype derived from the
primary power). Wire 29 required the concurrent-mini-game client routing; wire 28 added
the 15-map gather pool, the Super Soldat Mates Kick attack/input bit and frame power ids; wire 27
widened the player name to 32 bytes; wire 26 added the Super Soldat Mates frame `fuel` reading and the
Soldat `legs`/`legs_frame`/`body`/`body_frame` animation fields.

## Accounts

Accounts live in the platform's SQLite database. They are optional for public servers
and required for gathers.

- **Registration and login** happen over HTTPS at the website/API:
  `POST /api/auth/register`, `POST /api/auth/login`, `POST /api/auth/logout`.
- Passwords are hashed with PBKDF2-HMAC-SHA256 (600,000 iterations, a fresh 16-byte salt).
- A login returns a 256-bit random session token. Only its SHA-256 is stored in
  `sessions`; the raw token is what the client keeps in `client.config.mjson`.
- The gather server authenticates a joining client by hashing the token it sends in the
  Game Hello and looking for a live row in `sessions`. It never sees a password.
- The website keeps the same token in an HttpOnly, SameSite=Lax cookie. API clients use
  `Authorization: Bearer <token>`.

The client's **Gather** page signs in (or creates an account) and stores the token and
username. Signing out deletes the server session and clears the stored token.

### Profile, factions, clans and friends

Profile customization and social management live on the website:

- **Profile settings** — `soldat.c0ns.gripe/settings/profile`: choose a **faction**
  (Communists or Fascists), write your **gender** and **hobbies**, and upload a
  **profile picture** (PNG, JPEG or WebP, up to 512 KiB) or remove it. Gender and
  hobbies are free text, and Soldat Reloaded is LGBTQIA+ friendly. A player's avatar
  is served at `/avatars/{username}` and shown on their profile page.
- **Factions and clans** — `soldat.c0ns.gripe/social`: a player with a faction can
  create a clan (name 3–32 characters, tag 2–6 printable characters including symbols
  and spaces; the tag is upper-cased), or join an
  existing clan by tag or name. A clan belongs to its owner's faction; only players of
  the same faction may join it. A clan holds at most 12 members. One clan per account;
  the owner can disband, members can leave, and a player in a clan must leave before
  changing faction.
- **Friends** — also on `/social`: send a friend request by username, accept or
  decline incoming requests, cancel outgoing ones and remove friends. Friendship is
  mutual and stored in both directions; friends may be in different factions. A
  request sent to someone who already has a pending request to you accepts it
  automatically.
- **In-game Social page** — in the game client, above the Customize group, the
  **Social** page has three tabs: **Faction** (your side and faction chat), **Clan**
  (your clan's roster and clan chat) and **Friends** (your friend list; select a
  friend for direct messages). It needs a signed-in account but not a game-server
  connection: it reads `/api/social` and polls `/api/social/chat`.
- **In-game chat commands** — on the gather server, `/f <message>` (or `/friends`)
  broadcasts to your online friends, `/w <username> <message>` (also `/pm`, `/msg`)
  sends a direct message to one friend, `/c <message>` (or `/clan`) talks to your
  clan, and `/faction <message>` (or `/fa`) talks to your faction. `/dm` (and
  `/deathmatch`) remains the waiting-room deathmatch toggle. Guests and public
  servers without the account database cannot use the gather-server commands.
- **One shared chat** — faction, clan and direct messages are rows in
  `social_messages`. The menu Social page reads them through the platform API; the
  gather server polls the same table and delivers new rows to the matching online
  players (and the sender's echo) as `.Chat` lines. If the sender is online they
  appear player-coloured with a `[faction]`, `[clan]` or `[DM]` prefix; a menu-only
  sender appears as an `[faction] Name: ...` server line. A direct message to an
  offline friend stays in the table for their Social page. `/f` is a direct
  broadcast to online friends and is not stored.

The website API exposes the same data: `/api/me` and `/api/players/{username}` include
the player's faction, gender, hobbies, avatar URL and clan; `GET /api/social` returns
the signed-in player's profile, clan, friends and incoming/outgoing requests.
`GET /api/social/chat?after=<id>&limit=<n>` returns the visible chat messages and
`POST /api/social/chat` sends one (`channel` is `faction`, `clan` or `dm`; `to` names
the friend for a DM); both require the session or bearer token. Profile and social
management remain on the website, and the Social page and queue controls are in the
client.

The public stats pages use the same social data:

- **Clans** — `/clans` ranks every clan; `/clans/{tag}` shows one clan and its roster.
  Only completed gathers count. "Gathers" counts completed-match appearances by
  current members (two members in the same gather count twice); W–L counts won and
  lost appearances (a draw is an appearance, not a win or loss); kills, deaths and
  captures sum members' completed map stats; average MMR is over current members; a
  player who leaves takes their record with them.
- **Factions** — `/clans#factions` compares Communists and Fascists: members, clans,
  average MMR, gather appearances, W–L, kills, deaths, K/D and captures, plus each
  faction's clans and top members. Both factions are always shown.

Both pages are linked from the header nav, footer, Social page and leaderboard.

## Stats

The server collects each map's events and rulings and writes one row per player per map
to `player_map_stats`:

| Column | What it is |
|---|---|
| `kills`, `deaths` | kills (suicides don't count as kills) and deaths |
| `assists` | kills credited to the most recent teammate who dealt at least 25% of a full life (37.5 damage) to the victim within five seconds |
| `damage_dealt`, `damage_taken` | effective damage exchanged with another player: each hit counts at most the victim's health before it (no overkill), rounded; self-damage is ignored |
| `captures` | flags captured |
| `flag_grabs`, `flag_returns`, `flag_drops`, `flag_throws` | flag plays |
| `headshots` | damaging hits that struck the head; shown as HS% = headshots ÷ shots_hit |
| `shots_fired`, `shots_hit` | trigger pulls/projectiles fired, and damaging hits |
| `clean_caps` | captures whose enemy flag was grabbed at its stand and never dropped, thrown or touched by another player |
| `flag_carry_seconds` | seconds spent carrying the enemy flag |
| `carrier_kills` | kills of the enemy flag carrier |
| `covering_kills` | kills by another teammate while one carried the enemy flag; credited only when the run ended in a capture |
| `return_value` | a return's worth in cap-equivalents: how much of the base-to-base distance the flag came home, 0–1 |

From those rows and the completed `match_players` / `match_maps` rows, the website
derives:

- **K/D** = kills ÷ deaths.
- **Win rate** = completed gathers won ÷ completed gathers played.
- **Damage ratio** = damage dealt ÷ damage taken.
- **Caps per map** = captures ÷ maps played.
- **Headshot rate (HS%)** = headshot hits ÷ all damaging hits.
- **Accuracy** = damaging hits ÷ shots fired, capped at 100%; the stored value is kept
  for the API but is no longer shown, because shots-fired tracking was unreliable.

Zero denominators show the numerator for kills and captures and 0 for the others, so a
profile never divides by zero. The profile and pages show **averages per counted map**
(round) rather than career totals, plus the player's score below, gather and map records
and the last eight gathers with per-map lines.

### Player score (adapted soldat-stats-web)

The gather leaderboard is ordered by the two-lane player score adapted from
tin0ob/soldat-stats-web, and the same score appears on profiles, gather pages and the
in-game post-gather screen. Every counted map is one round; a player's score for a span
is the mean of their rounds' 1–10 scores, never the rating of merged totals.

- **Damage lane:** the player's share of the round's damage and kills (half each) × 25 ×
  √(effective damage dealt ÷ taken); with nothing taken, damage itself is the ratio.
- **Objective lane:** weights captures 0.23, clean caps 0.035, flag carry time 0.055,
  grabs 0.16, throws 0.115, covering kills 0.13, carrier kills 0.09, flag returns 0.16
  and return value 0.025. Unlike the reference's within-round share, each action is
  measured as absolute per-round impact relative to the league's per-player mean
  (shrunk by k = 0.25 so small samples do not dominate). Availability still scales an
  action by the round's total ÷ its median round total, so a round that never offered
  an action gives it no credit; the weights re-normalise on available actions.
- **Calibration and blend:** across every counted player-round, the objective lane is
  equalised to the damage lane's mean and spread; the lanes are blended 70% objective
  and 30% damage, re-centred and shown on the 1–10 scale (mean 5.5, one sample standard
  deviation 1.8 points, soft tanh ends).

The calibration runs over all completed maps (Go's `platform/internal/store/rating.go`
for the website/API, and the same algorithm in `apps/server/gather_rating.odin` for the
in-game stats screen and MVP). Older rows saved before the extra columns existed read
as zero for them; availability keeps those missing actions from distorting the score.
`scripts/backfill-gather-scoring.py` derives the historical flag inputs from
`match_map_events` (see the deploy notes for its estimate rules).
The website's **`ctf-gather`** leaderboard tab (`/leaderboard` and
`/leaderboard/ctf-gather`) is ordered by **MMR** and compact: `#`, player, gathers, MMR,
profile, score, honour, W–D–L, damage score and objective score. `/leaderboard/expanded`
shows every stat per counted map (K/D/A, damage ratio, flag numbers, MVP and profile),
and the profile carries the same full per-round breakdown. The leaderboard API includes
`stats.rating` and `stats.per_round` on each player.

### Player profiles (capture-the-flag roles)

Each rated player has a profile derived from the same rating inputs, using z-scores
across players with counted rounds:

- **all-round** — strong on both the damage and objective lanes.
- **flag runner** — weighted strength in captures, clean caps, flag carry time, grabs
  and throws.
- **defender** — weighted strength in flag returns and carrier kills.
- **support** — strength in covering kills (70%) and assists (30%).
- **damage** — the damage lane is the player's strongest contribution.
- **objective** — the objective lane is strongest without one role dominating.
- **balanced** — no role is far enough above average.

The compact `ctf-gather` tab shows the profile next to each player; profiles also appear
on `/leaderboard/expanded` and player pages. The API returns it as `stats.rating.profile`
with `stats.rating.style` kept as a compatibility alias.

The waiting-room deathmatch records its own round and player rows:
`deathmatch_rounds` (map, start, end, duration, reason: `time`, `gather` or `server`) and
`deathmatch_stats` (kills, deaths, `won`, damage dealt/taken, headshot hits, shots
fired/hit per account and round), plus the separate free-for-all TrueSkill rows in
`deathmatch_ratings`. The DM ranking and profile block sum the saved rounds and show
their MMR; no gather query or gather/Super Soldat Mates MMR touches them. DM damage dealt/taken is
effective damage too (no overkill). A deathmatch round is saved when its clock runs
out, when a gather starts, or when the server stops; joining Super Soldat Mates never cancels it (the
round simply pauses if the room drops below two players).

Super Soldat Mates records its own free-for-all rating and career stats in `ssm_ratings`, one
row per account that has played: TrueSkill `mu`/`sigma`, displayed MMR and the summed
matches (`games`), wins (`wins`), kills, deaths, damage dealt/taken, headshots and shots
fired/hit. One transaction per finished non-practice match updates all participants'
stats and TrueSkill ratings from their kills (the deathmatch mechanic); a match with no
kills records stats without moving ratings, and draws record no win. The old
`ssm_matches` table remains for history but new matches are not written there. No Super
Soldat Mates query or rating touches gather MMR.

The honour screen writes `gather_honours` (the match, voter, target, `honour` or
`dishonour`, and when it was given). The gather leaderboard's Honour column and the
profile's honour counts aggregate those rows; they never change MMR.

Assists are written to `player_map_stats` and count in the post-gather stats screen and
MVP; they do not affect MMR. The MVP is the highest soldat-stats-web gather rating
(equal activity absent gives no MVP) and is not stored on the profile.

### MMR

Every account starts at **1000 MMR** and is rated with **TrueSkill** for the 3v3
gather. Each account stores its
TrueSkill mean `mu` and uncertainty `sigma` in `accounts.mmr_mu` and
`accounts.mmr_sigma`; the displayed `accounts.mmr` is `round(1000 + (mu - 25) × 8)`.
New accounts start at `mu = 25`, `sigma = 25/3` (1000 MMR). Existing MMRs are preserved
when the columns are first added: `mmr_mu = 25 + (mmr - 1000) / 8`.

After a completed gather the two teams are updated together from their six individual
means and uncertainties. TrueSkill's team-performance noise, per-player `beta = 25/6`,
per-match dynamics `tau = 25/300` and truncated-Gaussian update move each player by
their own `sigma²`; a draw uses a standardized draw margin. The updated `mmr_mu`,
`mmr_sigma`, new displayed MMR and one extra rated game are written to `accounts`, and
the new MMR is recorded on the match row. The match is one transaction, so a failed
write leaves both the ratings and the match untouched.

The lobby and workers read the session's account at Hello. The queue is stored in the
public lobby's memory; the handoff assignment is written to the shared SQLite database
(`gather_assignments`), and the two workers share the account and match database. A
disconnect no longer voids the series. The client remembers the gather server it was last
on, so a reconnect during a gather goes back to that match server.

Super Soldat Mates uses its own separate free-for-all TrueSkill rating in `ssm_ratings`
(initial `mu = 25`, `sigma = 25/3`, 1000 MMR), updated from all participants' kills with
the same pairwise TrueSkill averaging as deathmatch. It never changes gather or
deathmatch MMR and has its own leaderboard; see Super Soldat Mates above.

Deathmatch uses its own separate free-for-all TrueSkill rating in `deathmatch_ratings`
(initial `mu = 25`, `sigma = 25/3`, 1000 MMR). Each saved round with at least one kill
compares every participant's kills with every other participant's (ties are draws) and
averages the pairwise TrueSkill updates; a round win over stronger players moves a
player more. Deathmatch MMR never appears on the gather ladder and never changes gather
or Super Soldat Mates MMR.

## The schema

`platform/internal/store/schema.sql` is the single source of truth and the Go platform
creates it on startup. `apps/server/gather_schema.odin` is a copy the Odin server runs
with `CREATE TABLE IF NOT EXISTS` so it can also start alone. Keep the two in step.

- `accounts` — username, password hash, displayed MMR, rated games, TrueSkill `mu` and
  `sigma`, timestamps.
- `sessions` — token hash, account, expiry.
- `matches` — start/end, status (`live`, `completed`, `aborted`), map picks, score and
  winner.
- `match_players` — the six players, team, captain, MMR before and after.
- `match_maps` — each map played, who picked it, caps, winner and duration.
- `player_map_stats` — one row per player per map, including kills, deaths, assists, the
  other per-map counters, and the score inputs (`clean_caps`, `flag_carry_seconds`,
  `carrier_kills`, `covering_kills`, `return_value`).
- `gather_weapon_stats` — one row per player, gather map and weapon: shots fired/hit,
  effective damage, kills and headshot hits.
- `match_map_events` — heatmap points for each gather map and player: kills, deaths,
  captures, flag grabs and flag returns with their world x/y position, shown on the
  website's `/gather/ID` pages.
- `deathmatch_rounds` — one row per waiting-room or public deathmatch map, with its map,
  start/end, duration and why it ended.
- `deathmatch_stats` — one row per player per deathmatch round, with kills, deaths,
  `won`, damage, headshot hits and shots.
- `deathmatch_weapon_stats` — one row per player, deathmatch round and weapon: shots
  fired/hit, effective damage, kills and headshot hits.
- `gather_workers` — each gather match worker's advertised address, state (`idle`,
  `reserved`, `playing`), current assignment and last heartbeat.
- `gather_assignments` — one public-lobby handoff: the worker, its six accounts in roster
  order, the captains bit mask, expiry and state (`offered`, `claimed`, `active`, `done`,
  `cancelled`, `expired`).
- `deathmatch_ratings` — the separate free-for-all TrueSkill MMR (`mmr`, `mu`, `sigma`,
  update time) for accounts that have played a rated deathmatch round.
- `ssm_ratings` — one row per account that has played Super Soldat Mates: free-for-all
  TrueSkill `mmr`, `mu`, `sigma`, matches (`games`), wins, losses, kills, deaths, damage
  dealt/taken, headshots, shots fired/hit and update time. Separate from `accounts.mmr`.
- `ssm_matches` — the old 1v1 match history table, retained for existing databases;
  new Super Soldat Mates matches are not written here.
- `gather_honours` — one row per honour or dishonour given after a gather, with the
  match, voter, target, category and time. At most one honour and one dishonour per
  voter per match; picks are optional.
- `account_profiles` — faction (`communists` or `fascists`), gender, hobbies and update
  time, one row per account that has set something.
- `account_avatars` — the profile picture's bytes, MIME type and update time.
- `clans` — clan name, tag, owner, faction and creation time.
- `clan_members` — one row per clan member, with role (`owner` or `member`); an account
  can be in at most one clan.
- `friends` — two rows per friendship, one in each direction.
- `friend_requests` — pending outgoing requests from one account to another.
- `social_messages` — the unified faction, clan and direct-message chat: channel,
  faction or clan scope, sender, optional DM target, text and time. The menu Social
  page reads it through `/api/social/chat`; the gather server polls it and delivers new
  rows to online recipients.

Only `completed` matches count in profile queries. A cancelled, aborted or stopped
gather is marked `aborted`; live rows are excluded from profiles and ladders. A new
gather server starting does not abort another running server's live match.

## Running it

### Locally

Build the server and platform, start the platform once to make the database, then start
the gather server against that file:

```bash
odin build apps/server -out:build/soldatreloaded-server
cd platform && go run ./cmd/platform   # DATABASE_PATH, LISTEN_ADDR, PUBLIC_URL as needed
```

```bash
cd assets
../build/soldatreloaded-server -gather -protocol:mach -gather-db:../build/gather.db -port:23074
```

The current NMS gather server is the same binary with the default protocol:

```bash
../build/soldatreloaded-server -gather -protocol:nms -gather-db:../build/gather.db -port:23076
```

The dedicated waiting-room servers are the same binary without `-gather`:

```bash
../build/soldatreloaded-server -public -stats -gather-db:../build/gather.db \
  -deathmatch -time:10 -maps:Arena,Arena2,Arena3,Rok,Jungle -maxplayers:5 -port:23075
../build/soldatreloaded-server -public -gather-db:../build/gather.db \
  -run -maxplayers:5 -port:23077
../build/soldatreloaded-server -public -gather-db:../build/gather.db \
  -rope -maxplayers:5 -port:23078
```

That is a local five-server setup: one Mach gather server (23074), one NMS gather
server (23076) and the dedicated Deathmatch (23075), Run (23077) and Rope Run (23078)
waiting servers. Each is capped at five players. Each gather server owns its public
queue and runs one gather at a time. `-protocol:nms` is the default;
`-protocol:mach` speaks v0.14.0's wire. `-stats` opens the shared account database.
Signed-in players are identified by their session token, guests may
still join the public servers, and registered players' deathmatch rounds and run times
are saved. The waiting servers' config defaults remain capture-the-flag unless the flags or
`server.config.mjson` say otherwise. The site's overall `/stats` page and `/api/stats`
sum these rows for gathers and deathmatch separately, and player profiles carry the
same map and weapon breakdowns; historical rounds before these tables existed have no
weapon rows.

The client's Gather page defaults to `https://soldat.c0ns.gripe` for accounts,
`soldat.c0ns.gripe:23076` for the NMS gather server and `soldat.c0ns.gripe:23074` for
the Mach gather server; the **WAITING-ROOM SERVERS** section holds Deathmatch
(`soldat.c0ns.gripe:23075`), Run (`soldat.c0ns.gripe:23077`) and Rope Run
(`soldat.c0ns.gripe:23078`). All are editable on that page for local testing. The old official
defaults are migrated by the client config loader; custom addresses are left alone.

### Docker

See [deploy.md](deploy.md). The compose stack starts the platform, the Mach and NMS
standalone gather servers, the three dedicated waiting-room servers (Deathmatch, Run and
Rope Run) and Caddy, with SQLite in the shared `sr-data` volume.

### Compatibility

This tree uses wire **VERSION 58** (`core/network/message.odin`); wire 57 and older clients
cannot join and must update; the launcher fetches the matching release. Wire 58 adds the
Run and Rope Run game modes to `Msg_Map` (NMS-only); wire 57 adds
`auto_resume_seconds` to `Msg_Pause` for the last five seconds of a player's 45-second
auto-unpause warning; wire 56 adds
reliable self-reported voice mute/deafen status to the roster. Wire 54 adds each gather
roster entry's live voice activity to `Msg_Gather_State` and the soldat-stats-web
rating and counted rounds to `Msg_Gather_Summary`; wire 53 adds the accept phase and
per-team map vote counts; wire 52 adds the `!up` resume countdown seconds; wire 51 adds the
queue player names to `Msg_Gather_State`; wire 50 adds the
`queue_only` flag to `Msg_Hello`, so JOIN PUBLIC GATHER connects and queues without
entering the lobby deathmatch while a direct public-server join enters and respawns in it;
wire 49 adds the public lobby's gather redirect (`Msg_Gather_Redirect`), so queued players move
automatically from the public deathmatch to a gather match server; wire 48 adds each
Super Soldat Mates roster fighter's selected gostek look so remote players render their own
skin; wire 47 restored native 1x Soldat movement, gosteks, hitboxes, bullets and weapon size in
Super Soldat Mates while scaling the fight maps to 2/3× (1.5× smaller); wire 46 added Super Soldat Mates round points,
weapon-drop rotation and hit-blood cues; wire 45 added the Super Soldat Mates killer/victim kill cue and raised the frame's sound-cue capacity; wire 44 added the shuriken-deflection cue; wire 43 added the lightsaber-hit and double/triple/multi-kill cues; wire 42 added the lightsaber weapon value; wire 41 added the corpse/death pose data; wire 40 added the Super Soldat Mates sound cues; wire 39 added the respawn parachute flag and the held weapon's ammo to the Super Soldat Mates frame; wire 37 added each
fighter's lives and shield state; wire 36 added the weapon change/reload input bits; wire 35
added the
six-fighter roster, aim input, and Super Soldat Mates frame weapon/kit/drop/bullet fields; wire 34 added `Msg_SSM_State.map_name`; wire 33 added
`Msg_Map.downroll`; wire 32 added the owned
soldier controls fields `glide_roll_dir` and `glide_roll_used` for the core glide roll.
Wire 31 had no new fields; it requires the
corrected POA/VFX client. Wire 30's custom power loadout fields, the frame powers, 15-map gather pool,
Kick attack and 32-byte `network.Name` remain. Wire 26's Super Soldat Mates frame `fuel` and Soldat
animation fields stay, as do wire 25's `SSM_Fighter_State.Prone`, the
`extra` byte in `Msg_SSM_Input` with `SSM_INPUT_JET` and `SSM_INPUT_PRONE`, and
`Msg_SSM_Frame.jetting` for jet flames stay; the earlier wire fields
(`PAUSE_MAP_START` in `Pause.by_slot`, the Super Soldat Mates aim bits in `Msg_SSM_Input.dir`, and the
v0.40 `Practice` action and `practice` state flag) are unchanged.

### Resetting gather stats

`scripts/reset-gather-stats.sh` resets the shared database's competitive history for a
new season (the v0.39.0 batch's release ran it after the test gather; v0.39.1, v0.40.0
and v0.41.0 change no stored ratings and add no new reset step — practice writes no
rows — so no new reset is needed unless real data has accumulated). It is dry-run by default;
`--apply` makes a timestamped backup beside the database, resets in one transaction and
verifies the result. Stop the gather server first so no result is written while it
runs. It clears the gather history and ratings — `matches`,
`match_players`, `match_maps`, `match_map_events`, `player_map_stats`, `gather_honours`,
`deathmatch_rounds`, `deathmatch_stats`, `deathmatch_ratings`, `ssm_ratings` and `ssm_matches` — and resets
every account's gather fields (MMR back to 1000, rated games to 0 and TrueSkill back to
`mu = 25` / `sigma = 25/3`; wins/draws/losses and career totals derive from the cleared
history and return to zero). Accounts,
sessions, profiles, avatars, clans, friends and social chat are kept unchanged, and
existing logins keep working. It refuses to run until the current schema exists (start
the current platform once first); see `scripts/reset-gather-stats.sh --help`.

## Player commands and controls

The gather server still accepts normal chat, team chat, radio, the scoreboard and admin
commands. In a gather:

- `/team` is refused; teams are set by the gather.
- The ordinary team menu is closed on a gather server; the gather panel is the
  queue, vote, honour and stats interface.
- Super Soldat Mates runs in the idle waiting room; while it is active, its fighting controls replace
  the ordinary gameplay input (see Super Soldat Mates above).

On any game server:

- The pause commands are chat lines **`!p`** and **`!up`**. `!p` pauses the game and
  `!up` resumes it. Each player may pause **once per map**; only the player who paused
  may unpause with `!up`, which shows a 4-second countdown before resuming, and other
  players are told who can resume. A player pause
  **auto-unpauses after 45 seconds** (the pause overlay says so, and the server
  announces why it resumed). A pauser's `!up` starts a **4-second resume countdown**
  (the overlay shows `RESUMING IN N` and the server announces it); admin unpause is
  immediate. The last five seconds of this resume countdown and the last five seconds of
  a player's 45-second !p auto-unpause window play the map countdown signal.
  Spectators and bots cannot pause. Admin `/pause` and
  `/unpause` still work and override a player pause; admin pauses and the
  waiting-room deathmatch's automatic pause have no 45-second limit. While paused, the
  server freezes the round and shows a pause overlay to everyone, including a player
  who joins mid-pause. During the 10-second map-start hold, `!p` and `!up` are refused
  and the screen shows `GET READY` / `MAP STARTS IN N` instead of the pause banner; an
  admin `/unpause` ends the hold early.
- **Voice chat** works on public and gather servers: set the mode and devices in
  Settings → Voice, and hold the key bound to **Push to talk** (`+voice`, `n` by
  default) to speak in push-to-talk mode (see Voice chat above).
- On a **run-mode** or **rope-mode** server, `!maps` lists the maps available, `!vote
  <map>` starts a map vote (the starter's yes is counted; a newly joined player may start
  one at once, then the usual two-minute vote cooldown applies), and `!top` shows the five
  fastest signed-in times on the map being played. A passed map vote changes the map
  after the round countdown; the admin `/map` command still works. These servers have no
  automatic map clock of their own.

On the gather server, signed-in players also have social chat:

- `/f <message>` or `/friends <message>` — a broadcast to your online friends; it is
  not stored in the shared chat.
- `/w <username> <message>`, `/pm ...` or `/msg ...` — a direct message to one
  friend. It is stored, reaches them in game if online and stays for their Social
  page if not.
- `/c <message>` or `/clan <message>` — to your clan (online clan members receive it;
  it is stored in the shared chat).
- `/faction <message>` or `/fa <message>` — to your faction (online same-faction
  players receive it; it is stored in the shared chat).

The shared messages are delivered to the matching online players and echoed to the
sender; unrelated players receive nothing. The in-game **Social** page above Customize
shows the same conversations and lets you DM a friend from the menu even when you are
not connected to a server. `/dm` is still the deathmatch waiting-room toggle (refused
while Super Soldat Mates is active).

In Super Soldat Mates, normal gameplay input is replaced by the fighting controls from the **Settings
→ Keybinds → Super Soldat Mates** section: by default Left/Right on `A`/`D` (or Left/Right arrows),
Jump on `W`/Up arrow, Crouch/roll on `S`/Down arrow, Light on LMB/`J`, Heavy on
Mouse4/`K`, Block on Mouse5/`L`, Secondary on MMB/`U`, Jet on RMB/`Shift` and Prone on
`X`; the mouse aims your fighter (see Super Soldat Mates above). Voice push-to-talk and the Escape menu keep working. Text chat also stays
available in the waiting-room mini-games: `T` opens public chat, `Y` team chat and `/`
commands, including over the Super Soldat Mates overlay (typing does not move or attack there) and
during the deathmatch.

The **Escape menu** works in every mini-game and adds a dynamic button for the one you
are in: **Leave deathmatch** when you are in the waiting-room deathmatch (it opts you
out of the deathmatch), or **Leave Super Soldat Mates** when you are the champion, challenger or in
the challenger queue — shown as **Leave Super Soldat Mates (forfeit)** during a countdown, a fighting
round or the round end, where leaving counts as a forfeit. It sends the same leave
action as the mini-game's own leave control.

The in-game **Gather** tab is under **Esc → Settings → Gather**, and **GATHER MENU** on
the mini-game bar opens it directly. Like the other in-game Settings pages it is dark
and semi-transparent over the running game, with **RETURN TO GAME**. It shows
`PUBLIC GATHER QUEUE X/6 · N left` (or
`you're in`, `gather under way`, `closed while a clan party waits`), **JOIN PUBLIC
GATHER** / **LEAVE QUEUE**, **JOIN FRIEND QUEUE** / **JOIN CLAN QUEUE**, and in its
MINI-GAMES section **JOIN/LEAVE DEATHMATCH** and **JOIN/LEAVE Super Soldat Mates**, plus **RETURN TO
GAME**. While queued in limbo it also offers **WAIT IN WIDGET** and **QUEUE OPTIONS**;
the latter closes the settings and shows the limbo popup again over the match (the plain
out-of-game Gather page has **WAIT IN WIDGET**, **QUEUE OPTIONS** and, when connected
but not queued, **DISCONNECT**). Super Soldat Mates fighters are picked only in the
Super Soldat Mates overlay.

Use `T` for public chat, `Y` for team chat, `/` for commands, `V` for radio, `n` (by
default) for push-to-talk, `F1` for the scoreboard and `Tab` for the weapons menu. See
the website's tutorial for the full default key list.

## Files

| File | Role |
|---|---|
| `core/network/message.odin` | wire messages and `VERSION` 54 (including each gather roster entry's `voice` flag and the summary's `rating`/`rounds`): `Gather_Pool`, `Gather_State`, `Gather_Action`, `Gather_Party`, `Gather_Summary`, `Pause` (with `PAUSE_MAP_START`), `Voice`, `SSM_Action` (with `Practice`), `SSM_State` (with `practice`), `SSM_Frame` (with `jetting`), `SSM_Input` (with the aim bits and the `extra` jet/prone bits), `SSM_Fighter_State.Prone`, and the account token in `Hello` |
| `core/resources/client_config.odin` | client config, including `Voice_Settings` defaults, the `+voice` key bind, the `Shift+F1`–`Shift+F5` voice mute/deafen commands and Super Soldat Mates keybinds (`ssm_binds` / `SSM_DEFAULT_BINDS`: left/right/jump/crouch, jet, prone, light, heavy, block, secondary) |
| `platform/internal/store/schema.sql` | shared database schema (including `clips` and `clip_reports`), kept identical to `apps/server/gather_schema.odin` |
| `platform/internal/store/clips.go` | community clips: upload/list/download, the 1-clip-per-account limit, reports with auto-removal at 3 distinct reporters, owner delete, stored MP4 video plus original AVI source and game-audio WAV, and the deterministic weekly clip of the week |
| `platform/internal/web/clips.go` | `/api/clips` (list, featured, upload of a JSON request up to 128 MiB carrying the client's H.264/AAC MP4 as `mp4_base64` (at most 32 MiB) and the MJPEG AVI source (at most 64 MiB), or an older client's AVI alone; demo/voice/video/source/game-audio download, report, delete) and the website `/clips` page and its forms |
| `platform/internal/web/transcode.go` | fallback ffmpeg transcoding for an older client's AVI-only upload into H.264/AAC MP4 (both audio tracks mixed and trimmed by `video_start_ms`; 120 s timeout; best-effort); uploads carrying `mp4_base64` skip it |
| `platform/internal/store/news.go` | community news rows: create, list (newest first), owner-aware delete |
| `platform/internal/web/news.go` | the eight official news items, community news merge and newest-first ordering by exact publication time, `/api/news` create/delete and the website `/news` page and form |
| `platform/internal/store/social.go` | profile, avatar, clan and friend data and queries |
| `platform/internal/store/chat.go` | social chat messages and validation |
| `platform/internal/store/clanstats.go` | clan and faction stats aggregates |
| `platform/internal/store/gather.go` | gather list and detail reads: players, maps, per-map stats, heatmap events |
| `platform/internal/store/rating.go` | the soldat-stats-web two-lane player score, per-round averages, rating leaderboard and score calibration |
| `platform/internal/store/ssm.go` | Super Soldat Mates rating reads and the Super Soldat Mates leaderboard query |
| `platform/internal/web/settings.go` | profile settings and avatar serving |
| `platform/internal/web/social.go` | social page actions (clans and friends) |
| `platform/internal/web/chat.go` | `/api/social/chat` |
| `platform/internal/web/clans.go` | `/clans`, `/clans/{tag}` and the merged clans and factions page (`/factions` redirects) |
| `platform/internal/web/gather.go` | `/gathers` selectable gather list and `/gather/{id}` detail page with per-map stats and selectable-player heatmaps |
| `platform/internal/web/map_assets.go` | embeds the map SVG bounds metadata for heatmap overlays |
| `platform/internal/web/ssm_test.go` | Super Soldat Mates API, leaderboard section and profile tests |
| `apps/server/gather.odin` | gather queue and party orchestration, team balancing, team map votes (with immediate unanimous starts) and the all-six map-3 vote, 10-second map-start hold, effective-damage stats (no overkill) and rope tuning, Bo3, 25%-damage assists, MVP, 15-second honour/stats screens, map heatmap events, MMR, database writes, idle deathmatch (five deathmatch maps) |
| `apps/server/gather_rating.odin` | the same soldat-stats-web rating computed at gather finish for the stats screen and MVP |
| `apps/server/party.odin` | friend and clan parties, invites, candidates, the public queue and the clan 3v3 |
| `apps/server/voice.odin` | voice relay and channel rules (`voice_team_only`, `voice_allowed`) |
| `scripts/db-report.py` | host-only database growth report (sizes, per-table bytes, bytes per gather map/deathmatch round/chat message), optional WAL checkpoint/VACUUM and old heatmap-point pruning |
| `scripts/backfill-gather-scoring.py` | host-only backfill of clean caps, flag carry time (event-index estimate), carrier kills and covering kills from the saved map events for older gathers |
| `apps/server/ssm.odin` | Super Soldat Mates lobby and up-to-six-fighter roster, 3-stock/1:30 rounds, five-second parachute respawns, native 60Hz simulation stepping, weapons and kit drops, shield, ragdoll death data, sound cues, double/triple/multi-kill detection, practice, forfeits and separate MMR writes |
| `apps/server/ssm_arena.odin` | the core Soldat arena Super Soldat Mates steps its fighters in: one of six real Soldat maps at 2/3× (1.5× smaller) map scale, native 60Hz core soldier stepping and stock gravity, 0.75% jet fuel, weapon and kit drops, deadly floors and real animation state |
| `apps/server/pause.odin` | `!p`/`!up`, 4-second resume countdown, 45-second player-pause auto-unpause, map-start hold, admin pause ownership and pause broadcasts |
| `apps/server/social.odin` | social chat poll/delivery, `/f`, `/c`, `/faction` and `/w` |
| `apps/server/gather_db.odin` | direct SQLite helpers and session authentication |
| `apps/server/lobby.odin` | public gather queue handoff: worker heartbeat, assignment offer/claim/expiry, the six-player redirect and return to the lobby |
| `apps/server/gather_schema.odin` | Odin copy of the schema (including `ssm_ratings` and `ssm_matches`) |
| `apps/server/gather_test.odin` | real-socket gather integration tests, including the map-start hold |
| `apps/server/gather_social_test.odin` | assists (25% damage threshold)/MVP, pause, 4-second resume countdown, 45-second auto-unpause, and social chat tests |
| `apps/server/gather_v039_test.odin` | v0.39.1 tests: effective-damage stats and rope, 45-second player pause limit, 10-second map-start hold, 4-second resume countdown |
| `apps/server/gather_party_test.odin` | friend party, public queue, clan 3v3 and party leave-rule tests |
| `apps/server/voice_test.odin` | real-socket voice relay and channel tests |
| `apps/client/match/ssm_offline.odin` | offline Super Soldat Mates practice: local simulation of the same six maps, movement, weapons, kits, shields, ragdolls, sounds and respawn rules against 1–3 simple AI bots, used by the menu's Super Soldat Mates page |
| `apps/client/menu/ssm.odin` | main-menu Super Soldat Mates page: current rules, standard and alternate key/mouse bindings, 1–3 bot selector and offline PRACTICE button |
| `apps/server/ssm_test.odin` | Super Soldat Mates tests: six maps scaled 1.5× smaller, native 60Hz core movement, jet fuel, stock damage, shield, respawns, weapon/kit drops, lightsaber reach/sound, multi-kill cues, practice, lobby, concurrent deathmatch, MMR and wire |
| `apps/client/menu/menu.odin` | menu pages and rail, with the Gather tab available in game under Esc → Settings → Gather |
| `apps/client/menu/account.odin` | account, Gather page and in-game Gather tab: JOIN PUBLIC GATHER first/top, JOIN FRIEND/CLAN QUEUE, invite subviews, mini-game toggles and RETURN TO GAME; the hub's gather-queue connection, limbo popup state, QUEUE OPTIONS / WAIT IN WIDGET / DISCONNECT and the last server line |
| `apps/client/menu/social.odin` | social API data and the menu Social page state |
| `apps/client/menu/social_page.odin` | Faction, Clan and Friends tabs, chat and DM |
| `apps/client/menu/voice.odin` | Settings Voice tab: mode, devices, gain, sensitivity, test microphone, volume and help |
| `apps/client/online/party.odin` | client party/queue rules, public queue line and UI state shared by the Gather pages and the in-match bar |
| `apps/client/online/limbo.odin` | who is in the public queue's limbo and when the hub opens the match: queued, idle, in neither mini-game; ACCEPT; the enter-now rule; queued names |
| `apps/client/queue/` | the limbo popup (layout, drawing, clicks: widget / deathmatch / Super Soldat Mates / NOT NOW and the hub's ACCEPT fallback) and the compact draggable always-on-top queue bar (440×64 at 100%, scaled by `interface.widget_size`: status line, options below, layout, drawing, clicks, drag area) |
| `apps/client/main.odin` | the client loop, the screen switch, the window's three purposes (hub sized as `interface.hub_size` of its display with `hub_opacity`, game per Graphics settings, queue bar scaled by `widget_size` with `widget_opacity`), the bar's drag and auto-restore to ACCEPT, the gather redirect's game-window hold |
| `apps/client/hypr/` | Hyprland's IPC socket: `j/clients` and `j/monitors` parsed into the client's address/place/size/float/pin state and the monitors' reserved areas, and the dispatchers the window code sends (`movewindowpixel`, `resizewindowpixel`, `setfloating`, `pin`, `focuswindow`, `alterzorder`); unit-tested in `tests/client/hypr_test.odin` |
| `apps/client/sway/` | sway's i3-ipc socket: `RUN_COMMAND` (placement, opacity, sticky, fullscreen, drag moves) and simple queries, with command-reply parsing; unit-tested in `tests/client/sway_test.odin` |
| `apps/client/window_x11.odin`, `window_windows.odin`, `window_other.odin` | window-manager helpers raylib doesn't wrap: the Hyprland path (float/move/resize/pin/focus/raise, reserved area, pointer drag), the sway path (`move absolute position`, resize, sticky, opacity, fullscreen, usable workspace area, pointer drag over sway IPC), the client's own `SetWindowPosition` drag on other X11 window managers, the client's own X window found by `_NET_WM_PID` (a title match would return a file manager's window over a like-named folder and feed the drag a nonsense offset), restore-and-raise for ACCEPT/OPEN, Linux fullscreen via EWMH/sway, platform drag/opacity/work-area hooks, and the Windows taskbar style (`WS_EX_APPWINDOW`) |
| `apps/client/online/ssm.odin` | client Super Soldat Mates state (including `practice`), fighter data (including secondary powers), roles, status, fighter-picker rules and button state |
| `apps/client/match/gather.odin` | in-match mini-game bar (public queue state, waiting-room and deathmatch controls with hover labels, F7 hide/show), dark modal map picker with readable map names, full team-name vote counts, key badges and 1-9-0/Q-W-E-R-T hotkeys, voice-channel notice, honour grid and post-gather stats/MVP overlays (full-screen overlays fade in capped at 90% opacity) |
| `apps/client/match/voice_channel.odin` | detects the waiting-room ↔ team voice channel change and shows the transient banner and console line |
| `apps/client/match/clips.odin` | the clip key's demo segments and the clip's voice timeline (16 kHz mono s16: microphone sent + voice heard), WAV writing and reading; F5 saves the demo, voice WAV and a `.clip` hint only (no live video or game-audio capture) |
| `apps/client/match/clip_video.odin` | the on-demand video quality presets (Low 480 px/15 fps, Medium 720 px/20 fps, High 960 px/30 fps, Very high 1280 px/30 fps and Ultra 1920 px/30 fps; 1920 wide is 1080p at 16:9), frame sizing/JPEG/AVI helpers and resampler used by the offline renderer; the old rolling capture helpers stay for tests but no match calls them |
| `apps/client/match/clip_video_resize.odin` | the fast RGBA resampler the renderer uses: 2x2 box halvings while both sides are at least twice the target, then a fixed-point bilinear step |
| `apps/client/sound/clip_audio.odin` | mixes the sound engine's sounding voices into a 48 kHz stereo game-audio timeline while a clip is rendered (saved as `.game.wav` for its video window), also without an audio device |
| `apps/client/menu/demos.odin` | the Demos tab: "Record every game" and the demo list/playback; clip recording, quality and editing are on the Clips tab |
| `apps/client/match/clip_playback.odin` | plays a clip's WAV in step with its demo (start, pause, resume, seek, end) |
| `apps/client/menu/news.odin` | the News page (Gather is the default page now), community author bylines, the in-game Write News composer and the clip-of-the-week boot popup, which plays the clip in a windowed video with CLOSE / DON'T SHOW AGAIN THIS WEEK / TURN OFF POPUPS |
| `apps/client/menu/clips.odin` | the Clips tab: Clip length and Video quality settings, local clip list (with edited length/marker, RENDER VIDEO, EDIT), title + UPLOAD (renders missing/stale video first; sends `mp4_base64` and the AVI source; one clip per player), community clips, featured clip, play/report/delete and downloads; windowed video overlay for clips with video, full-screen demo fallback |
| `apps/client/menu/clip_edit.odin` | the Clips tab's multi-segment clip editor: preview player, timeline drag bar (add, trim, move, right-click/Delete remove, ALL/CLEAR), save + overwrite confirmation, atomic `.avi`/`.wav`/`.game.wav`/`.edit` writes (and removes the stale `.mp4`), reload and status |
| `apps/client/clipvideo/edit.odin` | pure clip-edit helpers: normalize/merge selected frame ranges, join selected AVI frames in order, cut voice/game WAVs to the same spans (tail-aligned like playback) |
| `apps/client/clipvideo/` | in-game windowed clip player and clip media tools: MJPEG AVI parser/writer, WAV decode/cut, mono and stereo voice+game mixes, raylib texture/audio playback, letterboxed draw |
| `apps/client/clipvideo/mp4.odin` | the offline MP4 encoder's Odin side: reads the AVI and WAVs, mixes the 48 kHz stereo soundtrack, feeds RGBA frames and PCM to the static `clipmp4` C library, and steps one frame at a time for progress/cancel; tested in `tests/client/clip_mp4_test.odin` |
| `apps/client/clip_render.odin` | the Clips page's offline render: replays the demo in its own line/match, seeks the video window, captures JPEG frames into an AVI, re-simulates game audio to `.game.wav`, runs the MP4 pass, shows progress/cancel, and carries out EDIT/UPLOAD follow-ups |
| `third_party/clipmp4/` | vendored minih264 (CC0), minimp4 (CC0) and vo-aacenc (Apache 2.0), plus the `clipmp4` wrapper/CMake static library: H.264 Constrained Baseline + AAC-LC MP4 with `moov` before `mdat` (faststart); built by the CI setup action and linked into the client and tests |
| `apps/client/menu/clip_playback.odin` | community clip media cache and downloads (`demos/community_<id>.avi/.game.wav/.wav/.srdm`, reused once fetched) and the modal player used by the popup and Clips tab |
| `apps/client/menu/ladder.odin` | the Leaderboards page (Gather sortable by MMR/Score/Honour, Deathmatch, Super Soldat Mates) and player profile statistics, also in game |
| `apps/client/menu/web_client.odin` | threaded website requests and JSON shapes for news, clips, ladders and profiles |
| `apps/client/match/ssm.odin` | Super Soldat Mates overlay (fighter labels, shield ring, Soldat kit sprites, multi-kill banners, lobby controls, gather-queue strip and chat over the fight) |
| `apps/client/draw/ssm_art.odin` | Super Soldat Mates VFX sheet loader (`data/ssm/sparks/*.png`) and Soldat kit sprite loader (`data/ssm/kits/berserkerkit.png`, `vestkit.png`, `predatorkit.png`) |
| `scripts/map_svg.py` | Generates the website's static map SVGs and heatmap bounds from the .pms files (`platform/internal/web/static/maps/`) |
| `scripts/ssm_poa.py` | Generator for the bounded leg-kick POA (`ssm_kick.poa`) |
| `scripts/ssm_sparks.py` | Converts the user-supplied Brackeys VFX predrawn sheets into small transparent Super Soldat Mates sheets (`assets/data/ssm/sparks/`) |
| `apps/client/menu/controls.odin` | Keybinds page; Super Soldat Mates key/mouse bindings are on the main menu Super Soldat Mates page |
| `apps/client/hud/menus.odin` | Escape, team, weapons (including the Movement Jets/Rope rows), kick and map menus, including the dynamic Leave deathmatch / Leave Super Soldat Mates row |
| `apps/client/draw/preview.odin` | gostek preview poses, including Super Soldat Mates' real Soldat animation frames and its fighting poses |
| `apps/client/match/voice.odin` | per-tick voice capture send and received-frame playback |
| `apps/client/sound/voice.odin` | miniaudio capture/playback engine, device list and mixing, the sensitivity gate and the local microphone-test monitor ring |
| `apps/client/online/line.odin` | line state: gather, party, Super Soldat Mates and voice frames |
| `apps/client/hud/draw_pause.odin` | the shared pause overlay with the 4-second `RESUMING IN N` countdown, 45-second auto-unpause note and the gather `MAP STARTS IN N` countdown |
| `assets/mods/classic/sfx/ssm_*.wav` | dedicated arcade sounds for Super Soldat Mates superpowers, hits/blocks and KO |
| `assets/data/ssm/README.md` | notes the Super Soldat Mates kit and VFX assets and the six real fight maps |
