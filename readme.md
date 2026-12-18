# Soldat Reloaded

A work in progress rewrite of Soldat Reloaded in Odin.
Once completed, all future development will take place in this repo and the old C codebase will be archived.

Soldat is a fast 2D multiplayer shooter: soldiers with jet boots, a dozen weapons and
capture the flag. [Soldat Reloaded](https://github.com/soldatreloaded/old-soldatreloaded) is
its C port, played and tested by the community; this is that game rewritten, playing
exactly as it does.

## Why?

The Soldat Reloaded C codebase was used for rapid prototyping to add features/fix bugs while the community play tested it.
Now that the game is in a decent state, with most issues fixed, a refactor is due. Odin is my favorite language and has nice QOL features that C doesn't have. This lends itself to a cleaner, modular, readable codebase.

## Where it stands

- **The simulation** is ported and plays capture the flag exactly as the C game does,
  checked tick by tick against it (`tests/compare`).
- **The dedicated server** hosts games over the network, with bots, votes, admin
  commands, bans and mutes, a listing in the server browser and Lua scripts. Its
  **gather mode** (`-gather`) hosts one account-only 3v3 best-of-three at a time, with
  MMR-balanced teams (TrueSkill for 3v3), one-minute team map votes, a random decider and full per-map
  stats in SQLite. While the queue is open, signed-in players can also opt into the
  waiting-room deathmatch: random five-minute maps (Rok, Jungle, Arena, Arena2, Arena3,
  Ash), no kill limit, teamless, with the top killer winning each map, rounds won, and a
  separate deathmatch TrueSkill MMR; each gather
  map starts with a 10-second `MAP STARTS IN N` countdown; weapon damage is unchanged
  (M79/LAW still one-shot a 150-health soldier), and gather and waiting-room deathmatch
  damage stats count effective damage (each hit counts at most the victim's health before
  it, so overkill is not recorded). The rope boots are available in the gather weapon
  selection. After a gather
  the six players give honour and dishonour on a gostek grid, then see a team and player
  stats screen with assists and an MVP; a separate Honour score appears on the
  leaderboard. Players can pause once per map with `!p` and only the pauser can `!up`; a
  player pause auto-unpauses after 45 seconds (admin and waiting-room pauses unchanged).
  The waiting room puts **JOIN PUBLIC GATHER** first/top (solo, or a Friends party kept
  on one team in the MMR split), followed by **JOIN FRIEND QUEUE** (a party of up to
  three, with friend invites) and **JOIN CLAN QUEUE** (a clan party of three, fighting
  another clan's three in a 3v3); social chat covers friends, clan and faction, with
  `/f`, `/c`, `/faction`, `/w` in game and a shared Social page. It also relays native
  voice chat and hosts
  the waiting-room mini-games that run while the public gather queue fills: SSF3, a 1v1
  fighting minigame built on the game's real Soldat movement (2x horizontal motion, 6x
  gravity, 4x side-jump lift, running, rolling, prone and the no-fuel Soldat jet/backflip
  with its speed burst), with melee buttons,
  hit detection and super powers layered on top (punches/powers combine with movement,
  rolls and air and stay on the gostek's pose; projectiles leave from the hands), mouse
  aim, dedicated keybinds and its own MMR (including solo practice against an idle
  Training Dummy, unrated and
  writing no rows), and the
  deathmatch (2 or more players, free-for-all, no player cap).
- **The client** has its main menu (including an **SSF3** offline-training entry below
  **Customize**), Offline Play against bots, and online play: the
  server browser, joining by address or by a link
  (`soldatreloaded://join/host:port[/password]`, which a release's game makes its own as
  it starts, on Windows and Linux), the chat, votes, the radio and spectating, with
  the HUD, sound and the full look of the game. Its **Gather** page creates or signs in
  to an account, shows the player's record and puts **JOIN PUBLIC GATHER** first/top, with
  **JOIN FRIEND QUEUE** and **JOIN CLAN QUEUE** below it; JOIN PUBLIC GATHER connects when
  needed and, for a signed-in player, automatically queues the public gather and enters
  the waiting room, while the other two open friend and clan invite subviews (parties of
  up to three, kept on one team; clan wars 3v3). The same three buttons and invite
  subviews live in the in-game **Gather** tab under **Esc → Settings →
  Gather** — a clean, dark settings-style page over the game with **RETURN TO GAME**,
  also opened by **GATHER MENU** on the mini-game bar; there is no SSF3 picker or
  deathmatch toggle on the Gather pages. The gather panel over a match runs the dark
  modal map picker (numbered maps, `1`–`9`/`0` hotkeys, visible pointer), the 10-second
  `MAP STARTS IN N` countdown before each map, the honour grid and the post-gather stats
  screen; the old top-centre gather score box is gone. The waiting-room **mini-games** are
  secondary to the queue: **SSF3** (1v1) and the **deathmatch** (2 or more players,
  free-for-all, no player cap) stay playable while the public gather queue fills — at six
  the gather starts and the mini-game ends. In game an always-visible mini-game bar shows
  `PUBLIC GATHER QUEUE X/6 · N left` (or `you're in`) with JOIN DEATHMATCH, JOIN SSF3 and
  GATHER MENU in the waiting room, and during an active deathmatch the map/player count
  plus LEAVE/JOIN DEATHMATCH, LEAVE/JOIN PUBLIC GATHER, JOIN SSF3 and GATHER MENU; a
  pending invite shows below it. The Escape menu offers Leave deathmatch / Leave SSF3
  (forfeit during a rated fight). SSF3 has no named characters: customize a **primary
  special** and **secondary power** in the overlay's two chip rows or in the in-game
  Gather tab (offline training uses the same builder); gather-queue strip and chat
  (`T`/`Y`/`/`); the custom fighter plays on a 2x bigger arena over the supplied Soldat map
  background (`assets/data/ssf3/background.png`, 1926×686: beach huts, tree, people and
  wooden deck), shown **whole** (contained, never cropped) bottom-aligned in arcade neon
  colours with the fighter floor halfway between the old deck line and the picture bottom; always this
  image, independent of the waiting-room map. Movement is the real Soldat simulation
  (core `game.soldier_update` on a flat arena) with 2x horizontal motion, 6x gravity
  (jump force tuned to 2.88675) and 4x side-jump vertical force; the jet has **no fuel**
  (no bar, no flying) and the normal Soldat jet/backflip move gets its horizontal speed
  burst (18.214), with the SSF3 melee buttons and collisions on top. There is no separate custom air cannonball. Punches
  (light/heavy) and powers are not cancelled by running, rolling, prone or being
  airborne, so movement and attacks combine; the attack keeps the gostek's current pose
  and projectiles leave from its hands (higher while airborne, lower while crouched,
  rolling or prone). The overlay guide shows the primary/secondary power chips and how to
  do the selected powers; movement is not explained because it is Soldat's own.
  Superpowers have dedicated arcade sounds and compact Brackeys VFX sprite effects
  (`fire_point`/`fire_blue`, `wavy_blue`, `electric_ring`, `big_hit`, `blood_impact`), with
  a dedicated bounded leg POA kick and Soldat's original punch/melee poses.
  The overlay's message log shows player chat only. It is timed and fades after five
  seconds instead of holding connection/server lines. The main menu's **SSF3** page
  (under **TRAINING**, below Customize) starts the same practice locally against the
  Training Dummy with no server, account, gather queue or rating: pick a fighter, press
  **PLAY**, and use **BACK TO MENU** or Escape to leave. Defaults: WASD/arrows move, LMB
  light/`J`, RMB jet/`Shift`, MMB secondary/`U`, Mouse4 heavy/`K`, Mouse5 block/`L`, X
  prone; all rebindable in **Settings → Keybinds → SSF3** (v0.40 configs migrate the old
  mouse defaults). The mouse aims your fighter, and WASD motions + Light/Heavy trigger
  the primary specials; the secondary power has a 3-second cooldown.
  The waiting champion
  can press **PRACTICE** to fight an idle **Training Dummy** (**STOP PRACTICE** returns;
  the timer reads **PRACTICE**; no round timer or match end, KO resets and practice
  continues; unrated, no stats; a real challenger ends practice and starts a rated
  match). Rounds are best of three at 60 seconds, with combos; the
  winner stays champion and challengers queue. SSF3 and deathmatch can run concurrently; joining one leaves the other for that player. Native **voice chat** is configured in the Settings **Voice**
  tab (off, push-to-talk or open mic, microphone and voice output devices, mic gain and
  voice volume; push-to-talk is `n` by default): in the lobby, waiting room and
  deathmatch everyone joined hears you, while in team games and active gathers only your
  teammates do, and the game's own sound stays on the system default output. The shared
  pause overlay notes the 45-second auto-unpause. A **Social** page above Customize shows friends
  (with direct messages), your clan and roster, and faction chat. Games are recorded as
  demos and played back.
- **The platform** (`platform/`) is the website and account API: registration and login
  with salted password hashes and bearer sessions, MMR profiles and ratios, the
  tutorial, the roadmap, the leaderboard (gather MMR with an Honour column, plus a
  separate deathmatch ladder ordered by its own TrueSkill MMR and rounds won, and the
  separate SSF3 MMR ladder at `/ssf3`),
  downloads and the server-list lobby. It also has profile settings (faction, gender,
  hobbies and a picture), a `/social` page for clans and friends, public clan and faction
  stats at `/clans` and `/factions`, and the unified social chat API. Profiles carry the
  deathmatch and SSF3 blocks and `/api/ssf3` exposes the SSF3 ladder. It shares one SQLite
  database with the gather server.
- **Releases** are built and published by tagging (docs/git.md), each package with a
  manifest of its files. **The launcher** keeps a player's install at the newest
  release by them, then opens the game on the Gather page (or Online play, Offline play
  or the Gostek editor, chosen from its console menu).

The game has capture the flag and a teamless deathmatch waiting room; the C game's
other modes, the bonus kits, the flamer and the bows are left out. The **shuriken**
secondary and the **rope** boots are in the game and enabled in gathers: the weapons
menu's boots row switches **Boots: Jet** / **Boots: Rope**, and the shuriken secondary
is allowed. The waiting room also has **SSF3**: a 1v1 Street Fighter 3 style fighting
minigame with a custom primary special + secondary power loadout (no named characters),
best-of-three 60-second rounds, combos, mouse aim and its own **SSF3** section in
Settings → Keybinds (WASD/arrows move, LMB light/`J`, RMB jet/`Shift`, MMB secondary/`U`,
Mouse4 heavy/`K`, Mouse5 block/`L`, X prone). Its movement is the real Soldat movement
on a flat arena, with 2x horizontal motion, 6x gravity and 4x side-jump lift; the jet
has no fuel (no bar, no flying) and the normal jet/backflip gets its speed burst, while
light/heavy punches and powers combine with running, rolling, prone and air and
keep the gostek's pose; projectiles leave from the hands. It plays on a 2x bigger arena over the
supplied Soldat map background (`assets/data/ssf3/background.png`, 1926×686: beach huts,
tree, people and wooden deck), fitted **whole** (contained, never cropped) and
bottom-aligned with the fighter floor halfway between the old deck line and the picture bottom, in an arcade-neon UI whose guide
shows only the fighter picker and each fighter's superpower inputs; the superpowers have
dedicated sounds. It is always this image, independent of the waiting-room map. The
waiting champion can
also run solo **PRACTICE** against an idle **Training Dummy** (unrated, no stats, no
round timer; the picker stays open for the champion, **STOP PRACTICE** returns, a KO
resets and continues, and a real join ends practice and starts a rated match). The winner
stays champion and challengers queue. It has its own MMR and `/ssf3` leaderboard and
can run concurrently with the deathmatch (joining one leaves the other for that player);
a gather starting cancels SSF3 and ends the deathmatch. The waiting-room mini-games are secondary to the gather queue:
**JOIN PUBLIC GATHER** connects and queues you in the public gather automatically, at six
the gather starts and the mini-game ends, the deathmatch takes 2 or more players with an
always-visible mini-game bar (public queue strip, JOIN/LEAVE DEATHMATCH, JOIN PUBLIC
GATHER/LEAVE QUEUE, JOIN SSF3, GATHER MENU), SSF3 keeps its own power-chips picker, queue
strip and chat over the overlay, the in-game **Gather** tab (Esc → Settings → Gather)
holds the queue, friend/clan invites and mini-game toggles, and the Escape menu can
leave either mini-game. **Voice chat** is native in the game on public and gather servers:
configure off, push-to-talk or open mic, devices, mic gain and voice volume in the
Settings **Voice** tab; push-to-talk holds `n` by default. Everyone joined hears you in
the lobby, waiting room and deathmatch, while in team games and active gathers only your
teammates do. Normal game sound still uses the system default output, and voice is live
only. Gathers use the **WM-v4** weapon mod (`docs/wm-v4.weapons.ini`; the active numbers
are `res.GATHER_WEAPONS` and `assets/weapons.ini`).

In v0.48.1 (wire **VERSION 31**, so v0.48.0 and older clients must update), the SSF3
pose/effect pass is corrected: light/heavy and all power bodies are back on Soldat's
original animations (`bije.poa`/`kolba.poa`/roll), and only the foot **kick** uses a
separate bounded leg POA (`ssf3_kick.poa`, generated by `scripts/ssf3_poa.py`; the earlier
generated body poses had a height-sign bug and were dropped). The oversized effects are
replaced by the **Brackeys VFX** sprites supplied in the `sparks` folder (`fire_point`,
`fire_blue`, `wavy_blue`, `electric_ring`, `electric_green`, `big_hit`, `blood_impact`),
converted to small transparent sheets by `scripts/ssf3_sparks.py` and drawn at the old
footprints (~22-unit fireballs, ~18-24-unit power bursts, ~50-unit electric rings,
~30-unit hit impacts).

In v0.48.0 (wire **VERSION 30**, so v0.47.0 and older clients must update), SSF3 drops
the named fighters: every player picks a **primary special** and a **secondary power**
(Hadouken/Shoryuken/Electric Thunder/Yoga Fire and Shoryuken/Hadouken/Rolling
Attack/Yoga Flame), configured in the SSF3 overlay and the in-game Gather tab as well as
offline training, with the melee/throw ratios (x1.0/x0.8) applied online too. The custom
loadout drives the server simulation, damage, projectiles, sounds and the result screen;
the old named characters are gone from the UI, queue and results.

In v0.47.0 (wire **VERSION 29**, so v0.46.0 and older clients must update), the
waiting-room **deathmatch and SSF3 can run at the same time**: the deathmatch keeps its
own map, clock and players while SSF3 has its own arena and fighters, and a deathmatch
map can finish and rotate during an SSF3 fight. Joining SSF3 leaves only that player's
deathmatch place (the round continues for the others and pauses below two players);
joining the deathmatch is allowed while SSF3 runs, except for players currently in
SSF3, who are asked to leave it first. Each client shows the screen for its player:
SSF3 participants/challengers keep the fighting overlay, deathmatch players and
spectators keep the normal HUD and mini-game bar (with **JOIN SSF3**), and a gather
starting still ends both.

In v0.46.0 (wire **VERSION 28**, so v0.45.0 and older clients must update), SSF3 attacks
collide with the gostek's pose box: jumping and crouching dodge strikes, projectiles are
tested at their hand height and a new low foot **kick** (F/C by default) hits crouchers
and rolls but is cleared by jumping. Offline SSF3 training replaces the fighter picker
with a custom-character builder: mix a primary special and secondary power, see each
power's melee/throw damage ratio and the combined damage. Each gather draws a 15-map
pool: the nine fixed maps (Guardian, Rotten, IceBeam, Wretch, newLava, Mint, Pod, Spark,
Campeche) plus six random maps from every other installed CTF map; votes use
1-9/0/Q/W/E/R/T or the mouse.

In v0.45.0 (wire **VERSION 27**, unchanged since v0.44.0/v0.43.0 so those clients remain
compatible), the 3v3 gather ladder uses **TrueSkill** (per-account mean and uncertainty,
displayed on the existing 1000 MMR scale). The waiting-room deathmatch gets a separate
free-for-all **TrueSkill MMR**, with the top killer winning each map and rounds won
recorded. The leaderboard and profiles show the full end-of-round stats: K/D/A, effective
damage dealt/taken, captures, flag grabs/returns/drops/throws, headshot % (head hits over
all hits), accuracy (capped at 100%), win rate and honours. Assists are now persisted.
Headshots use real head hits, fixing the old blast-part check.

In v0.44.0 (wire **VERSION 27**, unchanged since v0.43.0 so v0.43.0 clients remain
compatible), SSF3 uses its final tuning: 2x horizontal motion, 6x gravity, jump force
2.88675, 4x side-jump lift and an 18.214 horizontal burst on the normal Soldat
jet/backflip move (Roll_Back); the invented air cannonball burst is gone.
Punches and powers keep the gostek's running/jumping/rolling pose instead of snapping to
a standing animation; projectiles spawn from the fighter's hand position (including
airborne/crouched/rolling height). Special inputs accept the directions in either order
or held together (and Blanka's held Down counts), and Ken/Blanka specials have visible
effects. The SSF3 message log is player chat only, timed and fading after five seconds;
the SELECT FIGHTER heading is gone. Offline SSF3 training is in the main menu under
TRAINING, below Customize.

In v0.43.0 (wire **VERSION 27**), SSF3 movement is 3x faster with 3x gravity and a
stronger jump so diagonal jumps still work; the jet has no fuel and no bar (it only
triggers movement moves, no flying); punches and powers combine with running, rolling,
prone and air; projectiles spawn from hand/chest height; the background is bottom-aligned with the fighter floor halfway between the old deck line and the image
bottom. Clan tags and names accept
special characters and internal spaces (e.g. `NT \` or `> K <`), and gather players are
shown as `<clan tag> <account name>` (the wire player name grew to 32 bytes). v0.42.0 and
older clients cannot join and must update.

In v0.42.0, SSF3 is rebuilt on the **real core Soldat movement**: both fighters are
core soldiers stepped on a flat enclosed core map, so gravity, running, jumping,
crouch/roll, prone, wall collisions and the fuel-limited jetpack, backflips and prone
glide are the game's own simulation; SSF3 adds its melee buttons, hit detection,
health, rounds and powers on top. The client draws the server's real Soldat legs/body
animations, jet flames and a fuel bar. The backdrop is fitted whole (contained, never
cropped) and the overlay is restyled in arcade neon colours; the movement guide is gone
(only the fighter picker and the selected fighter's superpower inputs remain), and the
superpowers and hits/KOs have dedicated sounds (`assets/mods/classic/sfx/ssf3_*.wav`).
The wire moves to **VERSION 26** (frame fuel and Soldat animation ids/frames): v0.41.0
and older clients cannot join and must update.

In v0.41.0, SSF3 movement is reworked to Soldat's guide-style **jet movement with no jet
fuel**: the jet button is a movement trigger for full/half/aborted/side/back jumps,
rolls/jet rolls/hard rolls/glide rolls/inverse rolls, backflips (mini/late/reverse),
cannonballs (inverse/semi/reverse/backjump/chained) and the prone superman glide; the
flat stage cannot reproduce terrain-dependent guide tricks (kickjump on slopes, incline
roll, polycatch, ice slides, wall climbing). The default layout is now LMB light, RMB
jet, MMB secondary, M4 heavy, M5 block and X prone (all rebindable; v0.40 configs
migrate the old mouse defaults). The Ash-centre playfield is replaced by the supplied
Soldat map image `assets/data/ssf3/background.png` (1926×686), drawn full-height,
cover-cropped and horizontally centred with the deck/feet line on the fighter floor; the
old Ash render, source map and generator were removed. The wire moves to **VERSION 25**
(the `Prone` state, jet/prone input bits and frame `jetting` flag): v0.40.0 and older
clients cannot join and must update. Solo practice, the gather queue, chat,
effective-damage stats and the rest of v0.40 are unchanged.

In v0.40.0, SSF3 adds solo **practice** — the waiting champion presses **PRACTICE** to
fight an idle **Training Dummy** (**STOP PRACTICE** returns; no rating, no stats, no
round timer, KO resets and practice continues; a real join ends practice and starts a
rated match) — and the **Ash-centre real-map playfield** (a 1600×1200 centre-of-Ash
render with the ground around 79% height, always Ash centre and independent of the
waiting-room map; replaced in v0.41.0 by the supplied map image). The wire moved to
**VERSION 24** (the practice action and state flag): v0.39.1 and older clients could
not join and had to update.

In v0.39.0, each gather map starts with a 10-second `MAP STARTS IN N` countdown, the map
picker is a dark modal with numbered maps and `1`–`9`/`0` hotkeys, a player's `!p`
auto-unpauses after 45 seconds, rope is available in the gather weapon selection, the old
top-centre gather score box is gone, and SSF3 got its own keybinds and mouse aim (its
map backdrop was later replaced by the Ash-centre render and then the supplied map
image; Ash joined the deathmatch pool). v0.39.1 is a server-side
hotfix: weapon damage and gameplay are back to pre-v0.39 behaviour (the M79 and LAW
one-shot a 150-health soldier again), and gather and waiting-room deathmatch damage
stats now count effective damage — each hit counts at most the victim's health before it
— so overkill is not recorded. The v0.39.0 release also reset the gather ladder after
the test gather: gather MMR returns to 1000 and rated games to 0, and all
gather/deathmatch/SSF3 history and ratings are cleared while accounts, sessions,
profiles, clans, friends and chat are kept; v0.39.1, v0.40.0, v0.41.0, v0.42.0, v0.43.0, v0.44.0 and v0.45.0 need
no new reset unless real data has accumulated.

## Running it

You need a recent nightly of [Odin](https://odin-lang.org/). Everything else (raylib,
ENet, Lua, curl, stb) comes with Odin's `vendor` collection, but SQLite, which the
server's scripts keep their databases in. It is developed on Windows; on Linux, a build
from the source links X11 and the system's ENet, curl, mbedTLS and SQLite (on Debian and
Ubuntu: `libx11-dev libenet-dev libcurl4-openssl-dev libmbedtls-dev libsqlite3-dev`). On
Windows the server links `sqlite3.lib`, built once from SQLite's
[amalgamation](https://www.sqlite.org/download.html) in a Visual Studio developer prompt
(`cl /c /O2 /MD sqlite3.c` and `lib sqlite3.obj`), its folder given to the linker:
`odin run ../apps/server -extra-linker-flags:/LIBPATH:C:\path\to\it`. A release links its
libraries in, so players install nothing (docs/git.md).

The client's voice chat links miniaudio (`vendor:miniaudio`, `-lminiaudio`). Raylib 6.0
also carries miniaudio v0.11.24 in `raudio`, so a static build has both copies; CI
builds miniaudio from Odin's own vendor source and lets the linker keep one copy
(Linux `--allow-multiple-definition`, Windows `/FORCE:MULTIPLE`), so releases carry
miniaudio inside the client. For a local Linux build, install a system libminiaudio if
your distribution has one, or build Odin's vendor source statically
(`cc -c -O2 -fPIC "$(odin root)/vendor/miniaudio/src/miniaudio.c"` then
`ar rcs libminiaudio.a miniaudio.o`) and give the folder to the linker with
`-extra-linker-flags:-L<folder>`; add the duplicate-definition flag above when linking
a static raylib.

Every program runs from the install's root, which is `assets/` in this repository:

```bash
cd assets && odin run ../apps/client
```

```bash
cd assets && odin run ../apps/server
```

The client and the server each make their config beside them the first time they run,
with every setting at its default: `client.config.mjson` and `server.config.mjson`, each
setting with a comment saying what it does. The server's weapons are `weapons.ini`, as
Soldat's are. `assets/` holds the server's two at their defaults. The server takes
`-map:<name>`, `-port:<port>`, `-ip:<address>`, `-hostname:<name>`, `-lobby-ip:<IPv4>` and
`-rcon-ip:<address>` over its config, plus `-gather` and `-gather-db:<path>` for gather
mode, and `-public` and `-lobby-port:<port>` for a public server whose advertised port
differs from its listen port, and commands typed at its console
(`apps/server/console.odin` lists them).

### Gathers and the website

The platform runs a website, account API, player profiles and server-list lobby:

```bash
cd platform && go run ./cmd/platform
```

The gather server shares its SQLite database:

```bash
odin build apps/server -out:build/soldatreloaded-server
cd assets && ../build/soldatreloaded-server -gather -gather-db:../build/gather.db
```

The client's **Gather** page defaults to `https://soldat.c0ns.gripe` and
`soldat.c0ns.gripe:23074`; both addresses can be changed there for a local run. Accounts
are required for gathers and optional for public servers. The launcher chooses the page
the game opens on: Gather (the default), Online play, Offline play or the player editor.
On the Gather page, **JOIN PUBLIC GATHER** connects and, when you are signed in,
automatically queues you in the public gather and enters the waiting room; it sits
first/top, with **JOIN FRIEND QUEUE** and **JOIN CLAN QUEUE** below it opening the friend
and clan invite subviews. While the queue
fills, play the waiting-room mini-games — **SSF3**, or the deathmatch for 2 or more
players — from the in-match mini-game bar; **GATHER MENU** or Esc → Settings → Gather
opens the in-game Gather tab. The public queue strip, chat, invite bar and Escape-menu
leave keep the queue visible; your queue place is kept and at six the gather starts.
SSF3 closes the deathmatch until it empties; its **PRACTICE** mode fights an idle
Training Dummy, its movement is the real Soldat movement with 2x horizontal motion, 6x
gravity and 4x side-jump lift (the jet is the no-fuel Soldat jet/backflip trigger with
its speed burst, no flying), and its stage uses the supplied Soldat map background,
shown whole and bottom-aligned to the floor. The v0.39.0 ladder reset was
`scripts/reset-gather-stats.sh`: dry-run by default; `--apply` takes a timestamped
backup, clears gather/deathmatch/SSF3 history and ratings, resets MMR/rated games, and
keeps accounts, sessions, profiles, clans, friends and chat. v0.39.1, v0.40.0, v0.41.0,
v0.42.0 through v0.48.0 need no new reset unless real data has accumulated.

Profile settings are at `https://soldat.c0ns.gripe/settings/profile`; clans, friends and
your faction are managed at `https://soldat.c0ns.gripe/social`, with clan and faction
stats at `https://soldat.c0ns.gripe/clans` and `/factions`, and the separate SSF3 ladder
at `https://soldat.c0ns.gripe/ssf3`. In game, `!p`/`!up` pause and resume (once per
player per map; a player pause auto-unpauses after 45 seconds), and voice chat is in the Settings **Voice** tab (hold `n` by default to
push-to-talk); `/f <message>` broadcasts to online friends,
`/w <user> <message>` DMs one friend, `/c <message>` talks to your clan and
`/faction <message>` to your faction. The client's Social page above Customize shows
the same chats and lets you DM friends from the menu.

The whole stack deploys with `docker compose up -d --build` behind Caddy on
`soldat.c0ns.gripe`; see [docs/deploy.md](docs/deploy.md) and
[docs/gather.md](docs/gather.md) for the format, schema, API and update/rebrand steps.

Admins run the admin commands (`/help` lists them) from the game's chat after
`/login <password>`, or from anywhere over rcon: with `admin_password` set, the server
listens on TCP on its game port's number (on the game's address, or `-rcon-ip`'s), as
OpenSoldat's admin server does, so its admin tools work, and so does telnet. Send the password as the first line, then a command a
line; what the server logs comes back. The password goes in the clear, so keep rcon to
networks you trust (`rcon: false` turns it off).

```bash
telnet my.server 23073
```

## Tests

From the repository's root:

```bash
odin test tests/network
```

```bash
odin test tests/server -define:ODIN_TEST_THREADS=1
```

The other suites run the same way: `tests/bots`, `tests/configs`, `tests/lists`, `tests/lobby`, `tests/mods`,
`tests/script` and `tests/client`. The server's and the client's tests use real sockets
on the loopback, so they run one at a time.

The gather flow has its own real-socket, real-database tests in the server package, and
the platform has Go tests:

```bash
odin test apps/server -define:ODIN_TEST_THREADS=1
cd platform && go test ./...
```

`tests/compare` plays the simulation against the C game, every field after every tick.
It needs the C game checked out beside this repository (`../bettersoldat`, or set
`BETTERSOLDAT`), clang and llvm-lib on the path, and miniz's source (found where xmake
left it when it built the C game, or set `MINIZ_SOURCE`):

```bash
tests/compare/build.sh
```

```bash
odin run tests/compare
```

## The code

```
core/utils       files, geometry, colours, fixed-size strings
core/resources   everything read from disk: configs, maps, animations, weapons, bots, mods
core/game        the simulation
core/network     the wire
core/bots        the bots
apps/server      the hosted game and the dedicated server
apps/client      the game a player runs
apps/launcher    what a player starts: updates the install, then starts the game
apps/resources   on Windows, the game's and the launcher's icon, manifest and version
assets/          the install: data/ and mods/
platform/        the website, account API, profiles and lobby (Go)
docs/            the design, netcode, scripting, gather and deployment guides
tests/           a package of tests each
```

[docs/design.md](docs/design.md) is the tour: the layers, the install, the simulation
and how the programs sit on it.

## Modding

`assets/mods/classic/` is how the game looks and sounds, and ships with it. A
player's own mod is a folder in `mods/`, holding only what it changes from Classic, from
one sound to every image, laid out as an OpenSoldat mod is; the Mods page makes one (an
empty folder, and says what to put in it), uses one at once, and deletes one. Its
`mod.ini` sets how big its images are in the world and where the soldier's parts are
pinned, and its `txt/font.ini` the HUD's fonts. Players' mods are shared at
[soldatreloaded-mods](https://github.com/soldatreloaded/soldatreloaded-mods), which says
how to add one; the Mods page lists them, and installs or updates one in a click.

A server is scripted in Lua: [docs/scripting.md](docs/scripting.md) is the API, and a
script is a `.lua` in the server's `scripts/`. None ship with it; examples, and the
community's, are at
[soldatreloaded-scripts](https://github.com/soldatreloaded/soldatreloaded-scripts).

## Docs

- [design.md](docs/design.md): how the code is laid out.
- [gather.md](docs/gather.md): accounts, the 3v3 format, parties and clan 3v3, SSF3, voice chat, map votes, stats, MMR and the database.
- [deploy.md](docs/deploy.md): Docker, Caddy and soldat.c0ns.gripe, and moving to a new release repository.
- [netcode.md](docs/netcode.md): the network model.
- [porting.md](docs/porting.md): porting the simulation from C, and checking it.
- [scripting.md](docs/scripting.md): the server's Lua API.
- [git.md](docs/git.md): commit messages, branches and releases.

## Licence

The code is under the MIT licence ([license.md](license.md)). The game's data and
Classic's art and sounds are from [OpenSoldat's base
content](https://github.com/opensoldat/base), under CC BY 4.0, and the menu's fonts under
the SIL Open Font License. `assets/data/NOTICE.md` and `assets/mods/classic/NOTICE.md`
say what is whose.
