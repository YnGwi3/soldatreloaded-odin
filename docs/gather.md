# Gathers, accounts and stats

Soldat Reloaded's competitive side is a **gather**: six signed-in players, two teams
of three, best of three maps, with a team map vote and a full stat sheet saved to the
shared database. While the gather is idle, signed-in players can also play the
**waiting-room deathmatch**, a teamless free-for-all with no kill limit, five minutes
per random map and its own kills-ranked ladder, or the **SSF3** 1v1 fighting minigame.
Parties and clan 3v3 gathers decide who queues together, and native **voice chat** works
in game on gather and public servers. This document is the reference for all of these
formats, the post-gather **honour** and **stats** screens, voice chat, and how the server
implements them, the social layer (factions, clans, friends and chat), the parties and
queues.

This is **v0.48.1** and uses wire **VERSION 31** (v0.48.0 and older clients cannot
connect). v0.48.1 fixes the SSF3 pose/effect pass: light/heavy and power bodies are back
on Soldat's original animations (`bije.poa`/`kolba.poa`/roll) and only the foot **kick**
uses a new, bounded leg POA animation (`ssf3_kick.poa`); the oversized effects are
replaced by the **Brackeys VFX** sprites the user supplied (fire_point, wavy_blue,
electric_ring, big_hit, blood_impact) at the old effect sizes. v0.48.0's custom
primary/secondary power loadout (online, Gather tab and offline training, with
melee/throw damage ratios), kick and 15-map pool remain. This builds on v0.47.0's
concurrent **deathmatch + SSF3** and v0.46.0's gostek-pose hitboxes.

v0.45.0 moved the 3v3
gather ladder to **TrueSkill** (stored per-account mean and uncertainty, displayed on the
existing 1000 MMR scale), gives the waiting-room deathmatch a separate free-for-all
TrueSkill MMR with each round's top killer winning the map and rounds won recorded, saves
assists, and expands the leaderboard/profiles to the full end-of-round stat set. Headshots
now count real head hits and show as HS% of hits; accuracy is capped at 100%.

v0.44.0 brought SSF3's final tuning: 2x horizontal motion, 6x gravity, jump force
2.88675, 4x side-jump lift and an 18.214 horizontal burst on the normal Soldat
jet/backflip move (Roll_Back); the invented air cannonball burst is gone. Attacks keep the
gostek's current pose and projectiles spawn from its hands; special input is more
forgiving with visible Ken/Blanka special effects; the SSF3 message log is timed player
chat only; the SELECT FIGHTER heading is removed; offline SSF3 training is in the main
menu under TRAINING below Customize. v0.43.0 tuned
SSF3 to 3x faster movement and 3x gravity with a stronger jump, made the jet a no-fuel
movement trigger with no fuel bar, let punches and powers combine with
running/rolling/prone/air, spawned projectiles at hand height, lowered the background
ground line halfway between the old deck line and the image bottom, allowed special
characters and spaces in clan tags/names, and showed `<clan tag> <account name>` on
gathers (32-byte wire name). v0.42.0 rebuilt SSF3 on the **real core Soldat movement**
(the same gravity, running, jumping, crouch/roll, prone, wall collisions and
fuel-limited jetpack as the game) with the melee buttons, hit detection and superpowers
layered on top. The backdrop is fitted whole (contained, never cropped), the overlay is
restyled in arcade neon colours, the movement guide is replaced by just the fighter
picker and superpower inputs, and the superpowers have dedicated sounds. It keeps
v0.41's default layout (LMB light, RMB jet, MMB secondary, M4 heavy, M5 block, X prone)
and the supplied Soldat map image (`assets/data/ssf3/background.png`), v0.40's solo
practice, the v0.39 batch
(numbered map picker, 10-second map-start countdown, 45-second player-pause
auto-unpause, rope in gather weapon selection, SSF3 keybinds/mouse aim, menu order),
effective-damage gather/DM stats (no overkill; M79/LAW still one-shot a 150-health
soldier) and the stats reset.

The in-game version of this guide, with the map notes and competitive advice, is the
website's **How to play** page (`platform/internal/web/templates/tutorial.html`).

## Format

| | |
|---|---|
| Players | 6, each with a Soldat Reloaded account |
| Teams | 3v3, balanced by MMR |
| Maps | up to 3: Alpha's pick, Bravo's pick, then a random decider if needed |
| Map length | 10 minutes |
| Map start | 10-second `MAP STARTS IN N` countdown before each map |
| Capture limit | 10 |
| Health | 150 per soldier |
| Respawns | 3 to 5 seconds after a death |
| Weapons | all guns, WM-v4 numbers, one grenade at spawn; rope boots available (Boots: Jet / Rope) |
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

The gather weapon selection also allows the **rope** boots: the weapons menu's boots
row toggles **Boots: Jet** / **Boots: Rope** (the rope replaces the jet boots for a
soldier that chooses it), and the shuriken secondary is allowed in gathers too.

### Queue, parties and teams

The gather server hosts **one gather at a time**. The out-of-game Gather page (account,
server address and queue) and the in-game **Gather** tab under **Esc → Settings** — a
clean, dark, semi-transparent page over the game like the other Settings pages, with
**RETURN TO GAME** — put **JOIN PUBLIC GATHER** first/top on its own, with **JOIN
FRIEND QUEUE** and **JOIN CLAN QUEUE** below it; the main page's account and
server-address settings sit below those. **JOIN PUBLIC GATHER** joins
the public queue, as a solo player or as the leader of a Friends party queueing the whole
party. Outside a connection it connects to the gather server and, for a signed-in
player, automatically queues the public gather and takes the player to the waiting room
(the page notes "Joining the public gather queue..." while the connection and queue
state come up; a gather under way or a briefly closed queue is waited out, and CANCEL or
sign-out clears the pending join). Once connected, **JOIN PUBLIC GATHER** joins the
queue directly; a queued solo player or party leader sees **LEAVE QUEUE**, and a
non-leader party member sees **IN QUEUE**. The first six players in the public queue
form the next gather (solos, friend parties, or a mix of both; at most two friend
parties can be in the public queue at once). The queue is then closed until the gather
has finished and its 45-second honour screen and 30-second stats screen have run. All
six ready on the honour screen ends that wait early. **JOIN CLAN QUEUE** opens the clan
party menu for the clan 3v3 below. The old exclusive Open, Clan and Friend queue modes
are gone: only one waiting queue exists at a time, and parties are how players group up.

Waiting-room **mini-games** — the deathmatch (2 or more players, free-for-all) and
**SSF3** (1v1 fighting) — are secondary to the queue: they run while the public gather
queue fills, the queue keeps filling while they run, and when the sixth player arrives
the gather starts and both mini-games end. They can run **at the same time**: the
deathmatch keeps its own map, clock and pause state while SSF3 has its own fighters and
arena. Each player plays one at a time — joining SSF3 leaves that player's deathmatch
place (and the deathmatch keeps running for everyone else), while joining the
deathmatch while in SSF3 is refused with a message; leaving either does not stop the
other. Playing a mini-game never takes away a queue place. They are joined from the
in-match mini-game bar or the in-game **Gather** tab, not from the out-of-game Gather
page; SSF3 fighters are picked inside the SSF3 overlay.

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
PARTY**. The old transparent in-match queue panel and its inline SSF3 picker are gone:
the compact mini-game bar shows the queue state and mini-game controls, and the Gather
tab (or **GATHER MENU** on the bar, the same as Esc → Settings → Gather) handles parties
and the full queue. There is no SSF3 picker or deathmatch toggle on the Gather pages;
SSF3 fighters are picked only inside the SSF3 overlay.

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
clan that enters CLAN GATHER starts the gather immediately:

- The waiting party is **Alpha** and the newcomer is **Bravo**; there is no MMR balancing
  because the two clans' parties are the teams. The highest-MMR player on each team is
  its captain. The rest of the gather is normal: map votes, best of three, stats, honour
  and MMR.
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

Each gather map — map 1, map 2 and a decider — starts with a **10-second ready-up
countdown** once it has loaded. The round is held paused with `GET READY` and
`MAP STARTS IN N` in the centre of the screen (not the normal pause banner); `!p` and
`!up` are refused during it, and a player joining mid-countdown sees the remaining
seconds. After 10 seconds the countdown clears and the map plays; an admin `/unpause`
can end the hold early.

Each gather draws a 15-map vote pool: the nine fixed maps (Guardian, Rotten, IceBeam,
Wretch, newLava, Mint, Pod, Spark and Campeche) plus six randomly chosen from the rest
of the installed CTF maps. The full installed map list lives under `assets/data/maps`.

1. **Map 1 — Alpha's turn.** All fifteen maps in this gather's pool are candidates. Only
   Alpha's three players can vote. They have 60 seconds and can change their vote while
   the timer runs.
2. **Map 2 — Bravo's turn.** Bravo votes on the fourteen maps that are not map 1, again
   for 60 seconds.
3. **The decider.** If one team has won both opening maps, the gather ends. Otherwise —
   at 1–1, 1–0, 0–1 or 0–0 — the server chooses **map 3 at random from the thirteen maps
   that neither team picked**. There is no vote for the decider; a six-second transition
   runs before it loads, and its map-start countdown then runs as for any map.

The map picker (and the decider screen) is a modal, dark settings-like overlay: the map
is dimmed behind a strong dark panel, and the in-game pointer is shown so clicks are
visible. Every candidate map has a key badge on its left (1..9, 0, Q, W, E, R, T in
pool order; the list is compacted for later maps, keeping badges and keys equal). The
team whose turn it is votes by clicking a map or pressing **1–9**, **0** or
**Q/W/E/R/T** (keypad digits count too); the vote goes to the displayed map and can be
changed until the timer runs out. The hint reads "Click a map or press 1-9, 0, Q/W/E/R/T
(15 maps) to vote; change it until time ends." The other team follows the count. The old top-centre
`GATHER #… · MAP #… · ALPHA x - y BRAVO` score box is gone; the series score is on the
scoreboard (`F1`) and the gather screens.

The highest vote wins. If two or more maps are tied, the voting team's captain's vote
decides when it is for one of the tied maps; otherwise the server chooses at random
among the tied maps. A team that casts no votes at all leaves every candidate tied, so
the map is random.

After map 3, the team with more map wins takes the gather. Equal map wins is a draw.
Only completed gathers count toward profiles and MMR.

### Leaving and voids

If a player disconnects while the gather is in its vote, a map, or the decider
transition, the gather is **voided**: no stats and no MMR changes count, and the queue
opens again. Disconnecting after the series is decided, when the honour screen opens,
does not void it. Honour picks a player made before leaving still count. A player who
leaves before the six are locked in is removed from their queue entry as described
under parties; no gather is voided because none has started.

### Honour and the stats screen

When the series is decided, the server opens a 45-second **honour** screen instead of
returning to the queue. Each player sees the other five players as gosteks with the
weapons they finished with, and can give one **honour** and one **dishonour** to any of
them, teammate or opponent. Both picks are optional; a player cannot give both to the
same person. Clicking another player in the Honour or Dishonour mode selects them, and
clicking them again clears the pick. **Continue** locks the picks. The screen moves on
as soon as every player still in the gather has continued, or when the 45 seconds run
out.

The picks are written to `gather_honours`, one row per honour or dishonour given. The
website's gather leaderboard shows a separate **Honour** score: honours received minus
dishonours received. Player profiles show the received counts and the score, and
`/api/me`, `/api/players/{username}` and the leaderboard API include `honour`,
`dishonour` and `honour_score` on the account. Honour does not affect MMR or the
leaderboard order.

The **stats screen** follows for 30 seconds. It shows the series result and maps, each
team's totals, and every player's series totals for kills, deaths, assists, K/D, damage
dealt/taken, captures, flag grabs and returns, headshot percentage (head hits divided by
all hits), accuracy (shots hit divided by shots fired, capped at 100%) and the honour
and dishonour they received. The numbers are every map's stats added up, sent to the
clients in a `Gather_Summary` message, together with the selected **MVP**. When the
stats screen ends the queue reopens, and the waiting room returns to a paused
deathmatch map.

**Assists and MVP.** An assist is credited to the most recent teammate (other than the
killer) who damaged a victim in the five seconds before that victim was killed; one
assist per kill, and self-damage, bots and suicides never count. The series MVP is the
player with the highest score over all six players:

`100 × kills + 60 × assists + 300 × captures + 40 × flag grabs + 60 × flag returns + 0.25 × damage dealt + 25 × min(damage dealt ÷ max(damage taken, 1), 3) − 30 × deaths`

Ties break by more kills, more assists, more captures, more damage dealt, fewer
deaths, then lower slot. The stats screen marks the MVP with a banner and highlights
the row. Assists are also saved in `player_map_stats`, so the profile and leaderboard
show career assists alongside kills and deaths; they do not themselves move MMR.

### Waiting-room deathmatch

While the gather is idle (the queue is open), any signed-in player connected to the
gather server who is not in SSF3 can opt into the waiting-room **deathmatch** from the
in-match mini-game bar or the in-game Gather tab under **Esc → Settings → Gather**.
Opting in does **not** leave the gather queue. The deathmatch runs alongside SSF3: SSF3
activity never cancels it, and deathmatch players keep playing while others fight. A
player entering SSF3 leaves their own deathmatch place; the deathmatch pauses only if
the room drops below two players and resumes when two are in again. Joining the
deathmatch while you are in SSF3 is refused with "Leave SSF3 before joining the
deathmatch."

| | |
|---|---|
| Players | 2 or more signed-in players (no player cap); the clock waits below 2 |
| Teams | none: every soldier is on its own, with friendly fire |
| Maps | random from **Rok**, **Jungle**, **Arena**, **Arena2**, **Arena3** and **Ash** (`ctf_Ash`); no immediate repeat |
| Map length | 5 minutes |
| Kill limit | none: the map always runs the full five minutes |
| Respawns | the gather server's 3 to 5 second waves |
| Weapons | all guns, WM-v4 numbers, one grenade at spawn |
| Winner | the player with the most kills at the five-minute end; ties share the map win (`won` on each `deathmatch_stats` row) |
| Rating | a separate free-for-all TrueSkill MMR (`deathmatch_ratings`), never the 3v3 gather MMR |
| Saved as | one `deathmatch_rounds` row and one `deathmatch_stats` row per participant |

The deathmatch is a waiting-room mini-game, secondary to the public gather queue: the
queue keeps filling during a round, and when the sixth player queues the gather starts
and the mini-game ends. There is no player cap: any number of signed-in players can
join an active deathmatch, and the clock runs from two players up. The round starts
paused with nobody opted in and resumes when two players are in. It pauses again if the
room drops below two. At five minutes the clock's end freezes the score, the map is
saved, and the next random deathmatch map starts after the scoreboard countdown. If a
gather's sixth player queues while a deathmatch is running, the deathmatch map is saved
with reason `gather`, the free-for-all ends, and the six go to the gather's team map
vote. After the gather the waiting room resets to a paused deathmatch map and players
opt in again. Entering SSF3 is not a reason to cancel the deathmatch: the round keeps
its map, clock and pause state and can finish and rotate while SSF3 runs.

The in-match waiting room and the mini-games share a compact **mini-game bar** at the
top of the screen (while the gather is idle): it always shows the public gather queue
state — `PUBLIC GATHER QUEUE X/6 · N left`, `... · you're in`, `... · gather under
way`, `... · closed while a clan party waits`, or `PUBLIC GATHER QUEUE 0/6 · 6 left` —
and the current mini-game and its controls. In the waiting room it reads `MINI-GAME ·
WAITING ROOM` with **JOIN DEATHMATCH**, **JOIN SSF3** and **GATHER MENU**. During an
active deathmatch (its round playing or at its end, with two or more players) it reads
`MINI-GAME · DEATHMATCH · <map> · N PLAYERS` with **LEAVE DEATHMATCH** / **JOIN
DEATHMATCH**, **LEAVE QUEUE** / **JOIN PUBLIC GATHER**, **JOIN SSF3** and **GATHER
MENU**. Its note says the mini-game is secondary to the queue ("Mini-game while the
queue fills · free-for-all 2+ players · gather at 6 ends it") and points to Esc →
Settings → Gather, and **GATHER MENU** opens the in-game Gather tab directly (the same
as Esc → Settings → Gather). A pending party invitation still appears below the bar,
and chat stays available (the bar does not cover the chat console or prompt). The
Escape menu offers **Leave deathmatch** for players in it. The old transparent queue
panel is gone; the Gather tab handles parties, invitations and clan queues in game.

The in-match mini-game bar (waiting room and active deathmatch) and the in-game Gather
tab have the JOIN/LEAVE DEATHMATCH toggle; from chat, `/dm` (or `/deathmatch`) toggles
it too, including while spectating; the toggle is refused while you are in SSF3 (leave
SSF3 first).

Each deathmatch round is a map: at the end (the five-minute clock, or one ending for a
gather or server stop) the player with the most kills wins it; equal top kills share the
win. The win is stored on the players' `deathmatch_stats.won` rows. The separate
**deathmatch ranking** is ordered by the free-for-all TrueSkill MMR, then rounds won,
kills and fewer deaths; `DEATHMATCH` MMR is recalculated for all participants from the
round's kill order, pairwise against every other participant (ties are draws), and never
moves gather MMR. Deathmatch kills and deaths do **not** affect gather MMR. The website's
`/leaderboard` page shows the Deathmatch ranking, `/api/deathmatch` exposes the same
list, and `/api/me` and player profiles include a `deathmatch` career block with its
MMR, rounds, wins, win rate and headshot rate. The DM map pool lives under
`assets/data/maps` and is separate from the 15-map gather pool.

### SSF3: waiting-room 1v1 fighting

SSF3 is a Street Fighter 3 style 1v1 fighting minigame on the gather server, available
to signed-in players while the gather is idle. It is one of the two waiting-room
mini-games and is joined with **JOIN SSF3** on the in-match mini-game bar or in the
in-game Gather tab; its fighter models are Soldat gosteks. There are no named
characters: every player builds a **custom loadout** from a **primary special** and a
**secondary power**. The same two rows of power chips are in the SSF3 overlay and in the
in-game Gather tab (Esc → Settings → Gather), so the loadout can be configured before
joining or changed while queued, as the waiting champion or between matches; fighters
in a live match are locked. Fights run on the real
Soldat movement: the gather server steps both fighters with the game's core soldier
simulation on a flat enclosed core map (2x horizontal motion, 6x gravity, 4x side-jump
lift, running, crouch/roll, prone, wall collisions and the no-fuel Soldat jet/backflip
with its speed burst), and SSF3
adds its melee buttons, hit detection, health, rounds, combos, primary and secondary
powers and ratings on top (punches and powers combine with moving, rolling and air and
keep the gostek's pose; projectiles leave from the hands). The stage is over the supplied Soldat map
background (a beach-hut and deck scene: the whole image is shown, never cropped, always
the same image, independent of the waiting-room map). The client sends input and draws
the frames it receives, including the server's real Soldat legs/body animations and the
jetting flame.

SSF3 can also be trained **offline** from the main menu: the **SSF3** entry under
**TRAINING** (below Customize) opens a custom-character page and **PLAY** starts a local
practice against the idle Training Dummy on this machine alone — no server, account,
gather queue, clan queue or rating. It uses the same **primary special** (Hadouken,
Shoryuken, Electric Thunder or Yoga Fire) and **secondary power** (Shoryuken, Hadouken,
Rolling Attack or Yoga Flame) loadout as online SSF3; the menu shows each base damage,
the melee/throw ratio (melee x1.0, throw x0.8), each final damage and the combined damage
if both connect. The chosen powers are used by the local simulation
and the shared overlay, with the gostek's animations and projectile visuals following the
chosen powers; the character's appearance remains a standard gostek. It runs the same
flat core-Soldat arena, punches, foot kick, specials, powers and jet/backflip boost
locally; **BACK TO MENU** or Escape returns to the menu.

SSF3 is also a waiting-room mini-game, secondary to the public gather queue: the queue
keeps filling while a fight runs, and a visible strip on the overlay shows the gather queue
progress (`MINI-GAME · PUBLIC GATHER QUEUE 3/6 · 3 left · you're in · gather at 6 ends
SSF3`, or the `0/6 · 6 left`, `gather under way` or `closed while a clan party waits`
forms). When the sixth player joins, the gather starts and SSF3 ends (the deathmatch
ends too). Players, challengers and spectators can chat over the overlay; the overlay shows player chat only
on dark plates, timed to fade after five seconds (connection/server/status lines are
never mixed into the fight). `T` for public chat, `Y` for
team chat and `/` for commands, with recent lines and the prompt drawn over the fight;
typing pauses the player's fighting input and does not move or attack. The Escape menu
keeps working and offers **Leave SSF3**.

**Queue and roles.** The first player to join is the waiting champion. The second becomes
the challenger and starts a match after a 3-second countdown; later joiners wait in the
challenger queue, up to 8. Everyone else in the waiting room spectates. The winner stays
as champion; the loser leaves the system and may rejoin the queue. After a 4-second
result screen the next queued challenger fights. If the champion leaves while waiting or
during the result screen, the next queued player is promoted. A draw writes no rating:
the champion stays and the challenger goes to the back of the queue (or becomes a
spectator if the queue is full). The loadout is locked during a match; a queued player,
the waiting champion and the champion during the result screen can change their primary
or secondary power with the overlay's chips (or the in-game Gather tab).

**Solo practice.** The waiting champion can select **PRACTICE** in the SSF3 overlay to
fight an idle **Training Dummy** alone; the server action is `.Practice`. If SSF3 is
inactive or has no champion, the sender joins as waiting champion and starts practice;
while a champion waits, that champion can start practice. The dummy is a standby
opponent that never moves, attacks or blocks. Practice starts with a short
`PRACTICE · GET READY` countdown; it has no round timer and no round or match end — the
overlay's timer shows **PRACTICE** — and a KO resets both fighters'
health, positions and power cooldowns and practice continues. The champion can change
fighter with the overlay's picker during practice (all four fighters can be tried), and
practice is the place to try the jet movement against the idle dummy.
**STOP PRACTICE** returns the champion to the waiting state; leaving SSF3 leaves it
without a forfeit to the dummy. Practice is unrated and writes nothing: no
`ssf3_ratings` or `ssf3_matches` rows and no gather or deathmatch stats. The gather
queue keeps filling and the queue strip and chat stay up; a gather at six ends practice
too. If a real player joins while the champion practices, practice ends, the dummy is
cleared and the joiner becomes the challenger in a normal rated match; spectators can
watch. Only the waiting champion can start or stop practice — other players are told
practice is unavailable.

**Controls and SSF3 keybinds.** SSF3 has its own bind section on the **Settings →
Keybinds** page, below the Soldat controls, so the fighting game can use WASD and the
mouse while the normal game keys stay as they are. Most actions take two keys/buttons;
Prone has one default key (`X`). Keyboard keys, mouse buttons (including middle and
extra buttons) and the wheel can be bound. Defaults:

| SSF3 action | Default keys |
|---|---|
| Left | `A` / Left arrow |
| Right | `D` / Right arrow |
| Jump | `W` / Up arrow |
| Crouch / roll | `S` / Down arrow |
| Jet (movement trigger: backflip) | Right mouse button (RMB) / `Shift` |
| Prone (toggle; jet while prone glides) | `X` |
| Light (primary / special) | Left mouse button (LMB) / `J` |
| Heavy | Mouse 4 / `K` |
| Kick (feet) | `F` / `C` |
| Block | Mouse 5 / `L` |
| Secondary power | Middle mouse button (MMB) / `U` |

The Keybinds note reads "SSF3: the same Soldat movement, faster; the jet is the Soldat
backflip/air trigger (no fuel, no flying); any key, mouse button or wheel can be bound." The overlay's controls panel shows the
primary and secondary power rows with their damage, the two superpower inputs and the
kick bind (or the custom loadout summary offline); the movement is Soldat's own, so it
is not explained. The jet has no fuel and no bar: it is only the
movement trigger. A config from v0.40 or earlier migrates its old
mouse defaults on first load (M2 heavy becomes M4 heavy, M4 block becomes M5 block, M2
becomes the jet) and keeps custom binds.

**Mouse aim and facing.** The mouse aims your fighter: the cursor's side of your fighter
turns them left or right, with a small 6-unit dead zone over the fighter that leaves the
server's auto-facing. Exactly one aim bit overrides auto-facing; with no aim bit (or
both, or the cursor over the fighter) the fighter faces the opponent automatically. The
aim bits use spare high bits of the SSF3 input direction and add no field of their own;
attacks, projectiles, specials, forward/back motions and the side/back jump directions
all use the resulting facing.

**Real Soldat movement (final tuning, no fuel).** SSF3 steps each fighter with the game's
core Soldier update on a flat, enclosed core map: the same running acceleration and
friction, jump wind-up/variable height/side jumps, crouch/roll, prone/get-up/crawl and
solid walls as every other mode, with 2x horizontal motion, 6x gravity, jump force
2.88675 and 4x side-jump vertical force. The stage is flat ground from x = 0 to 2000 with
solid walls at both ends; there are no slopes, ice or climbable walls, so terrain-only
Soldat tricks do not apply. The jet has **no fuel** (map jet fuel 0): holding it cannot
lift or fly, there is no fuel bar, and the jet button is only the normal Soldat
jet/backflip trigger. There is no separate custom air-cannonball trigger or state; when
the normal Soldat side-jump + jet backflip begins (Roll_Back), it keeps its core
animation/physics and gets an 18.214 horizontal speed burst. The client receives the
exact legs/body animation ids and frames and jetting flag and draws them directly. SSF3's
own layer adds the melee buttons and hit collisions, health, rounds, powers and
projectiles spawned from the fighter's hand position (standing at chest height, higher
while airborne, lower while crouched, rolling or prone). Punches (light/heavy), the foot
kick and powers can start and play while running, rolling, prone or airborne without
cancelling movement; the attack uses the core legs/stance and its punch/power body so
the gostek stays at its real position (rolling/prone keep their pose with a hand flash).
Hitboxes follow the **actual gostek pose**: each fighter's hurtbox is the scaled extents
of its core skeleton for that tick, so jumping raises it and crouching, rolling or prone
lowers/flattens it. Melee attacks have their own vertical bands (light/heavy mid/high,
kick low, uppercuts/flames high, rolls low), and projectiles are tested against the
body box at their hand height; a crouching gostek can duck a standing Hadouken and a
jumping gostek can clear the low kick instead of being hit because an attack is above
their feet point.

**Movement inputs in the minigame.** Left/Right run, Jump jumps, Crouch + direction
rolls while moving (Crouch alone stays a crouch), Prone toggles lying down, and Jet is
the held jetpack button. These are the ordinary Soldat controls: the overlay's guide
does not explain them and shows only the power loadout and how to do the two
superpowers.

**SSF3 layer on top of movement.** Light/Heavy attacks, the foot kick, the chosen
primary special and secondary power work as before, as do block
(grounded only), hitstun, blockstun, combos, tech/knockback push, health, rounds,
practice and ratings. Punches and
powers can start and play while running, rolling, prone or airborne and never cancel the
core movement; the attack uses the core legs/stance plus its punch/power body (rolling
and prone keep their whole pose with a hand flash), and projectiles leave from the hand
position. An attack cannot start while another is active, in hit/blockstun or while
blocking; hit/blockstun and KO briefly lock movement, while the core still falls, lands
and collides with the floor/walls, so gravity and collision remain Soldat's throughout.

**Primary specials.** Detected by the server from the last 25 ticks of
facing-relative directions plus the Light or Heavy press. With the defaults Light is
LMB (or `J`) and Heavy is Mouse 4 (or `K`), and WASD/arrows supply the directions; all
of it can be rebound in the SSF3 Keybinds section. "Forward" is toward the opponent on
the aimed side.

| Primary special | Input | Kind | Base damage | Online damage | Effect |
|---|---|---|---|---|---|
| Hadouken | Down, Forward + Light (LMB/J) | throw | 11 | 9 | projectile |
| Shoryuken | Forward, Down + Heavy (M4/K) | melee | 14 | 14 | close uppercut |
| Electric Thunder | Down, Down + Light (LMB/J) | melee | 10 | 10 | close area attack |
| Yoga Fire | Back, Down + Heavy (M4/K) | throw | 12 | 10 | projectile; longer normal reach |

**Secondary powers.** Every loadout also has a secondary power on the Secondary bind
(MMB / `U` by default), with a 3-second (180-tick) cooldown tracked per fighter and
shown in the overlay's POWER indicator (and in each frame as `secondary_cd`, 0 when
ready). It can start while running, rolling, prone or airborne and combines with that
movement, but not while blocking, during another attack, or in hitstun/blockstun; the
cooldown resets to ready at the start of each round.

| Secondary (MMB/`U`) | Kind | Base damage | Online damage | Effect |
|---|---|---|---|---|
| Shoryuken | melee | 15 | 15 | rising uppercut, close range, high damage |
| Hadouken | throw | 12 | 10 | projectile |
| Rolling Attack | melee | 13 | 13 | quick forward-moving hit |
| Yoga Flame | melee | 13 | 13 | short-range flame burst |

The online and offline damage numbers are the same: throw/projectile powers use the 0.8
ratio and melee powers the full ratio. The loadout is shown in the overlay and the
in-game Gather tab; the server carries the chosen primary/secondary powers in the frame
and uses them for damage, projectiles and visuals. Historical match rows still store the
legacy gostek archetype (derived from the primary power) for compatibility, and the
old character names are not shown in the SSF3 UI, queue or results.

**Fighting animations and effects.** SSF3 keeps Soldat's original, well-tested body
animations for light/heavy and the power bodies (`bije.poa` Punch for jabs and
projectiles, `kolba.poa` Melee for heavies/uppercuts/flames, the roll for Rolling
Attack). Only the foot **kick** replaces the legs animation: `assets/data/anims/ssf3_kick.poa`
is a 14-frame, bounded leg kick generated by `scripts/ssf3_poa.py` (front knee up, foot
snaps forward at shin height, hold, recover; the back foot stays planted and the body
keeps the core pose). The old flat neon circles/rectangles for hits, blocks,
projectiles and powers are replaced by the **Brackeys VFX** sheets the user supplied
(`assets/data/ssf3/sparks/`: `fire_point`, `fire_blue`, `wavy_blue`, `electric_ring`,
`electric_green`, `big_hit`, `blood_impact`; converted by `scripts/ssf3_sparks.py`)
drawn at the old effect footprints: ~22-unit fireballs, ~18-24-unit power bursts,
~50-unit electric rings, ~30-unit hit impacts. No more oversized effects.

The **kick** is a separate low foot hit on its own bind (`F`/`C` by default; it uses the
same attacking-state rules as light/heavy): 6-tick startup, 4 active, 12 recovery, 82
reach, 7-8 damage depending on the primary power's legacy archetype (Hadouken/Yoga
Fire 8, Shoryuken/Electric 7), and a low vertical band. It uses the dedicated low leg
POA kick animation. It hits crouchers
and rolling opponents, while a jump clears it. A light hit chains into a heavy if the
heavy is pressed as the light recovers, while the opponent is still in hitstun;
consecutive hits during hitstun raise the combo counter, which resets when hitstun ends. Blocking cuts damage to 20% (at least 1), with
blockstun and pushback, and resets the combo. Each fighter has 100 health per round.

**Arena and background.** World x runs from 0 to 2000 with fighters starting at 500 and
1500; the core map's ceiling is 800 units up and solid walls bound the stage. The client
fits the supplied Soldat map image `assets/data/ssf3/background.png` (1926×686; the
beach huts, large tree, people and wooden deck) **whole inside the arena band** between
the top HUD and the controls: contain, never cover-cropped, horizontally centred,
bottom-aligned and letterboxed if the view is wider than the image. The fighter floor
is halfway between the old deck line and the picture bottom, so the full image stays
visible. The overlay uses an arcade neon palette (cyan/magenta/yellow over
deep purple) for the HUD, banners, fighter cards, buttons and controls panel; the
background is always this image, independent of the waiting-room/deathmatch map, and
does not use the minimap. If the image is missing, a placeholder panel stands in.

**Rounds and match.** A round is 60 seconds. A KO ends it at once; otherwise the higher
health at the clock wins, and equal health is a drawn round. The match is best of three
rounds: the first to two round wins takes it. If three rounds are played and neither side
has two wins, more round wins wins; if round wins are equal, more total health left
across the rounds wins; if still tied it is a draw. There are 3-second countdowns before
a round and 2-second pauses after a round.

**Leaving and forfeits.** The Escape menu offers **Leave SSF3** while you are the
champion, the challenger or in the challenger queue, shown as **Leave SSF3 (forfeit)**
in a rated match's countdown, fighting round or round end. Leaving (or disconnecting)
during a rated match's countdown, a fighting round or a round's end is a forfeit: the
opponent wins the match and the SSF3 rating counts. Leaving during the result screen, or
as a waiting champion, has no forfeit (the champion spot is filled from the queue as
above). In solo practice, leaving (or disconnecting) simply leaves SSF3 — there is no
forfeit to the dummy and no rating; **STOP PRACTICE** is the way back to waiting. A
spectator or queued player leaving simply leaves the system.

**Running alongside the deathmatch.** SSF3 and the waiting-room deathmatch are
independent mini-games and can run at the same time. The first SSF3 join no longer
cancels the deathmatch: its round keeps its map, clock, participants and pause state,
and `gather_dm_tick` continues saving and rotating deathmatch maps while SSF3 is active.
Joining SSF3 drops only that player's own deathmatch place (leaving the deathmatch to
continue for the others; it pauses if fewer than two remain). `Join_Deathmatch` is
allowed while SSF3 is running for anyone not in SSF3; a player currently in SSF3 is
refused with a message. When SSF3 becomes empty it goes inactive without restarting or
otherwise changing the deathmatch. A gather that starts cancels SSF3 and ends the
deathmatch; an unfinished fight and any pending countdown get no rating. SSF3 actions
are refused while a gather is under way, and joining SSF3 requires a signed-in account.

**What each player sees.** The server sends SSF3 state and frames to everyone, and each
client chooses its screen from its own membership. An SSF3 champion, challenger or
queued player sees the SSF3 overlay even while a deathmatch plays. A player in the
deathmatch (or a player watching it while it is playing) keeps the normal deathmatch
HUD, minimap and mini-game bar; that bar still offers **JOIN SSF3**, which leaves the
deathmatch and joins SSF3. A player in neither mini-game sees SSF3 while the
deathmatch is idle; once the deathmatch is playing they see it with the bar, and can
join either game. While the deathmatch waits for players (paused), a player who joined
it sees the waiting room; a player who did not sees SSF3. Escape → Gather and the
mini-game bar can move between the two.

**SSF3 rating.** SSF3 has its own Elo rating, completely separate from gather MMR. Every
decisive match (including a forfeit) reads both players' rows in `ssf3_ratings` (default
1000 MMR, 0 games), computes Elo with K = 32, and writes both rating rows plus one
`ssf3_matches` row in a single transaction. The match row stores the two accounts, the
fighters, MMR before and after for each player, winner and loser rounds, and the end
time. A draw writes nothing. Guests, missing accounts or a database failure keep the
game result, log the error and leave the rating fields zero. The result screen shows
the winner's and loser's new MMR and the winner's gain. Practice matches are not
decisive and write no rating or match row. SSF3 never changes gather MMR.

The website exposes the separate ladder at **`/ssf3`** (ranked by SSF3 MMR, then wins,
then username; only accounts with at least one game; up to 50 rows), **`GET /api/ssf3`**
(`{"entries":[...]}` with the account fields plus `mmr`, `games`, `wins`, `losses`,
`win_rate`), and an **SSF3** block on the player page and in the profile JSON
(`/api/me`, `/api/players/{username}`): `{"mmr":1000,"games":0,"wins":0,"losses":0,"win_rate":0}`
for an account that has not played. The header and footer link to `/ssf3`.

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
| `voice.mode` | `Off`, `Push_To_Talk` or `Open` | `Push_To_Talk` |
| `voice.input_device` | Microphone device name; `""` is the system default | `""` |
| `voice.output_device` | Voice output device name; `""` is the system default | `""` |
| `voice.input_gain` | Microphone gain, 0–200% | `100` |
| `voice.output_volume` | Other players' voices, 0–100% | `80` |

The tab lists the current input and output devices, lets you refresh them, and says
plainly where the push-to-talk key lives. Changes take effect at once. `Off` sends
nothing and plays nothing (received frames are dropped); `Push_To_Talk` sends while the
key bound to the **Push to talk** action (`+voice`) is held; `Open` sends continuously
while joined to a server.

**Push-to-talk key.** `+voice` is bindable on the Controls page under **TALK** and
defaults to **`n`**. It is read as a key, so pause, an open menu and the chat prompt do
not block it, and it does not take a key from chat. It also keeps working while SSF3 owns
this player's screen. Voice is not sent offline, in demos, or before the server's `Welcome`.

### Channels and the server relay

Each frame is 16 kHz mono signed 16-bit PCM, 20 ms long (320 samples, 640 bytes, 50
frames per second), carried in the unreliable `Msg_Voice` (`slot`, `seq`, `data`). The
server (`apps/server/voice.odin`) reads each frame, overwrites its slot with the sender's
real slot, and relays it to every joined player allowed to hear it; malformed frames,
frames from unjoined players and frames from a spectator in a team game are dropped. It
keeps nothing.

- **Lobby, waiting room and deathmatch / SSF3:** every joined player except the sender
  hears you, spectators included. On the gather server this is the idle phase (the
  waiting room, and the deathmatch and SSF3, whether one or both are running). On a public server it is anything that is not a
  CTF round in progress: the pre-round/waiting lobby, the end of a round and deathmatch
  mode.
- **Team games and active gathers:** only your teammates hear you, and you only hear your
  teammates. A gather is team-only from its vote through its playing maps, honour and
  results screens. A public CTF round is team-only while it is playing. Spectators are
  not on a team, so in team voice they neither hear nor speak; other spectators cannot
  be heard either.
- A player only ever receives frames from other joined players; the sender never hears
  their own voice back.

The wire is **VERSION 31** (v0.48.1): v0.48.0 and older clients are incompatible and
must update. Wire 31 changes no message layout; it requires the fixed SSF3 client assets
and pose/effect code (wire 30 added `primary_power`/`secondary_power` to `SSF3_Player`
and `Msg_SSF3_Action`; `fighter` remains the legacy gostek archetype derived from the
primary power). Wire 29 required the concurrent-mini-game client routing; wire 28 added
the 15-map gather pool, the SSF3 Kick attack/input bit and frame power ids; wire 27
widened the player name to 32 bytes; wire 26 added the SSF3 frame `fuel` reading and the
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
- **Factions** — `/factions` compares Communists and Fascists: members, clans,
  average MMR, gather appearances, W–L, kills, deaths, K/D and captures, plus each
  faction's clans and top members. Both factions are always shown.

Both pages are linked from the header nav, footer, Social page and leaderboard.

## Stats

The server collects each map's events and rulings and writes one row per player per map
to `player_map_stats`:

| Column | What it is |
|---|---|
| `kills`, `deaths` | kills (suicides don't count as kills) and deaths |
| `assists` | kills credited to the most recent teammate who damaged the victim within five seconds |
| `damage_dealt`, `damage_taken` | effective damage exchanged with another player: each hit counts at most the victim's health before it (no overkill), rounded; self-damage is ignored |
| `captures` | flags captured |
| `flag_grabs`, `flag_returns`, `flag_drops`, `flag_throws` | flag plays |
| `headshots` | damaging hits that struck the head; shown as HS% = headshots ÷ shots_hit |
| `shots_fired`, `shots_hit` | trigger pulls/projectiles fired, and damaging hits |

From those rows and the completed `match_players` / `match_maps` rows, the website
derives:

- **K/D** = kills ÷ deaths.
- **Win rate** = completed gathers won ÷ completed gathers played.
- **Damage ratio** = damage dealt ÷ damage taken.
- **Caps per map** = captures ÷ maps played.
- **Headshot rate (HS%)** = headshot hits ÷ all damaging hits.
- **Accuracy** = damaging hits ÷ shots fired, capped at 100%. This is an indicator, not
  a precision percentage: a single shotgun blast can register several hits, and an
  explosion can hit several players, so the raw count can exceed the shots fired.

Zero denominators show the numerator for kills and captures and 0 for the others, so a
profile never divides by zero. The profile also lists raw totals, gather and map records
and the last eight gathers with per-map lines.

The waiting-room deathmatch records its own round and player rows:
`deathmatch_rounds` (map, start, end, duration, reason: `time`, `gather` or `server`) and
`deathmatch_stats` (kills, deaths, `won`, damage dealt/taken, headshot hits, shots
fired/hit per account and round), plus the separate free-for-all TrueSkill rows in
`deathmatch_ratings`. The DM ranking and profile block sum the saved rounds and show
their MMR; no gather query or gather/SSF3 MMR touches them. DM damage dealt/taken is
effective damage too (no overkill). A deathmatch round is saved when its clock runs
out, when a gather starts, or when the server stops; joining SSF3 never cancels it (the
round simply pauses if the room drops below two players).

SSF3 records its own rating: `ssf3_ratings` holds one row per account that has played
(SSF3 MMR, games, wins, losses, update time) and `ssf3_matches` holds one row per
decisive match (winner and loser accounts, fighters, winner/loser MMR before and after,
winner and loser rounds, end time). Both are written in one transaction per decisive
match; draws write nothing, and no SSF3 query or rating touches gather MMR.

The honour screen writes `gather_honours` (the match, voter, target, `honour` or
`dishonour`, and when it was given). The gather leaderboard's Honour column and the
profile's honour counts aggregate those rows; they never change MMR.

Assists used by the post-gather stats screen and MVP are counted live from the series'
rulings; they are not written to `player_map_stats` and do not affect MMR. The MVP is
selected from the series totals and shown on the stats screen; it is not stored on the
profile.

### MMR

Every account starts at **1000 MMR** and is rated with **TrueSkill** for the 3v3
gather (Elo is still used only for the 1v1 SSF3 rating). Each account stores its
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

The gather server reads the session's account at Hello. Because only one gather can run
and the queue is closed during it, no other match can move a player's MMR between the
queue and the result.

SSF3 uses its own separate Elo rating (initial 1000, K = 32) in `ssf3_ratings` and
`ssf3_matches`. It never changes gather MMR and does not appear on the gather
leaderboard; see SSF3 above.

Deathmatch uses its own separate free-for-all TrueSkill rating in `deathmatch_ratings`
(initial `mu = 25`, `sigma = 25/3`, 1000 MMR). Each saved round with at least one kill
compares every participant's kills with every other participant's (ties are draws) and
averages the pairwise TrueSkill updates; a round win over stronger players moves a
player more. Deathmatch MMR never appears on the gather ladder and never changes gather
or SSF3 MMR.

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
- `player_map_stats` — one row per player per map, including kills, deaths, assists and
  the other per-map counters.
- `deathmatch_rounds` — one row per waiting-room deathmatch map, with its map, start/end,
  duration and why it ended.
- `deathmatch_stats` — one row per player per deathmatch round, with kills, deaths,
  `won`, damage, headshot hits and shots.
- `deathmatch_ratings` — the separate free-for-all TrueSkill MMR (`mmr`, `mu`, `sigma`,
  update time) for accounts that have played a rated deathmatch round.
- `ssf3_ratings` — one row per account that has played SSF3: SSF3 MMR (default 1000),
  games, wins, losses and update time. Separate from `accounts.mmr`.
- `ssf3_matches` — one row per decisive SSF3 match: winner and loser accounts, their
  fighters, MMR before and after for each, winner and loser rounds and end time. Written
  with the two rating updates in one transaction; draws write nothing.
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

Only `completed` matches count in profile queries. Stale `live` rows are marked
`aborted` when a gather server starts, and a voided gather is marked `aborted`
immediately.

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
../build/soldatreloaded-server -gather -gather-db:../build/gather.db -port:23074
```

The client's Gather page defaults to `https://soldat.c0ns.gripe` for accounts and
`soldat.c0ns.gripe:23074` for the server; both addresses are editable on that page for
local testing (`http://127.0.0.1:8080` and `127.0.0.1:23074`).

### Docker

See [deploy.md](deploy.md). The compose stack starts the platform, one gather server
and Caddy, with SQLite in the shared `sr-data` volume.

### Compatibility

This release is **v0.48.1** and uses wire **VERSION 31** (`core/network/message.odin`);
v0.48.0 and older clients (wire 30 and below) cannot join and must update; the launcher
fetches the new release. Wire 31 has no new fields; it requires the corrected POA/VFX
client. Wire 30's custom power loadout fields, the frame powers, 15-map gather pool,
Kick attack and 32-byte `network.Name` remain. Wire 26's SSF3 frame `fuel` and Soldat
animation fields stay, as do wire 25's `SSF3_Fighter_State.Prone`, the
`extra` byte in `Msg_SSF3_Input` with `SSF3_INPUT_JET` and `SSF3_INPUT_PRONE`, and
`Msg_SSF3_Frame.jetting` for jet flames stay; the earlier wire fields
(`PAUSE_MAP_START` in `Pause.by_slot`, the SSF3 aim bits in `Msg_SSF3_Input.dir`, and the
v0.40 `Practice` action and `practice` state flag) are unchanged.

### Resetting gather stats

`scripts/reset-gather-stats.sh` resets the shared database's competitive history for a
new season (the v0.39.0 batch's release ran it after the test gather; v0.39.1, v0.40.0
and v0.41.0 change no stored ratings and add no new reset step — practice writes no
rows — so no new reset is needed unless real data has accumulated). It is dry-run by default;
`--apply` makes a timestamped backup beside the database, resets in one transaction and
verifies the result. Stop the gather server first so no result is written while it
runs. It clears the gather history and ratings — `matches`,
`match_players`, `match_maps`, `player_map_stats`, `gather_honours`,
`deathmatch_rounds`, `deathmatch_stats`, `deathmatch_ratings`, `ssf3_ratings` and `ssf3_matches` — and resets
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
- SSF3 runs in the idle waiting room; while it is active, its fighting controls replace
  the ordinary gameplay input (see SSF3 above).

On any game server:

- The pause commands are chat lines **`!p`** and **`!up`**. `!p` pauses the game and
  `!up` resumes it. Each player may pause **once per map**; only the player who paused
  may unpause with `!up`, and other players are told who can resume. A player pause
  **auto-unpauses after 45 seconds** (the pause overlay says so, and the server
  announces why it resumed). Spectators and bots cannot pause. Admin `/pause` and
  `/unpause` still work and override a player pause; admin pauses and the
  waiting-room deathmatch's automatic pause have no 45-second limit. While paused, the
  server freezes the round and shows a pause overlay to everyone, including a player
  who joins mid-pause. During the 10-second map-start hold, `!p` and `!up` are refused
  and the screen shows `GET READY` / `MAP STARTS IN N` instead of the pause banner; an
  admin `/unpause` ends the hold early.
- **Voice chat** works on public and gather servers: set the mode and devices in
  Settings → Voice, and hold the key bound to **Push to talk** (`+voice`, `n` by
  default) to speak in push-to-talk mode (see Voice chat above).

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
while SSF3 is active).

In SSF3, normal gameplay input is replaced by the fighting controls from the **Settings
→ Keybinds → SSF3** section: by default Left/Right on `A`/`D` (or Left/Right arrows),
Jump on `W`/Up arrow, Crouch/roll on `S`/Down arrow, Light on LMB/`J`, Heavy on
Mouse4/`K`, Block on Mouse5/`L`, Secondary on MMB/`U`, Jet on RMB/`Shift` and Prone on
`X`; the mouse aims your fighter (see SSF3 above). Voice push-to-talk and the Escape menu keep working. Text chat also stays
available in the waiting-room mini-games: `T` opens public chat, `Y` team chat and `/`
commands, including over the SSF3 overlay (typing does not move or attack there) and
during the deathmatch.

The **Escape menu** works in every mini-game and adds a dynamic button for the one you
are in: **Leave deathmatch** when you are in the waiting-room deathmatch (it opts you
out of the deathmatch), or **Leave SSF3** when you are the champion, challenger or in
the challenger queue — shown as **Leave SSF3 (forfeit)** during a countdown, a fighting
round or the round end, where leaving counts as a forfeit. It sends the same leave
action as the mini-game's own leave control.

The in-game **Gather** tab is under **Esc → Settings → Gather**, and **GATHER MENU** on
the mini-game bar opens it directly. Like the other in-game Settings pages it is dark
and semi-transparent over the running game, with **RETURN TO GAME**. It shows
`PUBLIC GATHER QUEUE X/6 · N left` (or
`you're in`, `gather under way`, `closed while a clan party waits`), **JOIN PUBLIC
GATHER** / **LEAVE QUEUE**, **JOIN FRIEND QUEUE** / **JOIN CLAN QUEUE**, and in its
MINI-GAMES section **JOIN/LEAVE DEATHMATCH** and **JOIN/LEAVE SSF3**, plus **RETURN TO
GAME**. SSF3 fighters are picked only in the SSF3 overlay.

Use `T` for public chat, `Y` for team chat, `/` for commands, `V` for radio, `n` (by
default) for push-to-talk, `F1` for the scoreboard and `Tab` for the weapons menu. See
the website's tutorial for the full default key list.

## Files

| File | Role |
|---|---|
| `core/network/message.odin` | wire messages and `VERSION` 25: `Gather_Pool`, `Gather_State`, `Gather_Action`, `Gather_Party`, `Gather_Summary`, `Pause` (with `PAUSE_MAP_START`), `Voice`, `SSF3_Action` (with `Practice`), `SSF3_State` (with `practice`), `SSF3_Frame` (with `jetting`), `SSF3_Input` (with the aim bits and the `extra` jet/prone bits), `SSF3_Fighter_State.Prone`, and the account token in `Hello` |
| `core/resources/client_config.odin` | client config, including `Voice_Settings` defaults, the `+voice` key bind and SSF3 keybinds (`ssf3_binds` / `SSF3_DEFAULT_BINDS`: left/right/jump/crouch, jet, prone, light, heavy, block, secondary) plus the v0.40-and-earlier SSF3 mouse-layout migration |
| `platform/internal/store/schema.sql` | shared database schema, kept identical to `apps/server/gather_schema.odin` |
| `platform/internal/store/social.go` | profile, avatar, clan and friend data and queries |
| `platform/internal/store/chat.go` | social chat messages and validation |
| `platform/internal/store/clanstats.go` | clan and faction stats aggregates |
| `platform/internal/store/ssf3.go` | SSF3 rating reads and the SSF3 leaderboard query |
| `platform/internal/web/settings.go` | profile settings and avatar serving |
| `platform/internal/web/social.go` | social page actions (clans and friends) |
| `platform/internal/web/chat.go` | `/api/social/chat` |
| `platform/internal/web/clans.go` | `/clans`, `/clans/{tag}` and `/factions` pages |
| `platform/internal/web/ssf3_test.go` | SSF3 API, `/ssf3` page and profile tests |
| `platform/internal/web/templates/ssf3.html` | the `/ssf3` leaderboard page |
| `apps/server/gather.odin` | gather queue and party orchestration, team balancing, votes, map picker inputs, 10-second map-start hold, effective-damage stats (no overkill) and rope tuning, Bo3/decider, assists, MVP, honour, stats, MMR, database writes, idle deathmatch (including Ash) |
| `apps/server/party.odin` | friend and clan parties, invites, candidates, the public queue and the clan 3v3 |
| `apps/server/voice.odin` | voice relay and channel rules (`voice_team_only`, `voice_allowed`) |
| `apps/server/ssf3.odin` | SSF3 lobby, challenger queue, solo practice against the Training Dummy (no rating/stats, KO reset, real join ends it), the SSF3 layer on top of core Soldat movement (melee attacks, specials, secondary powers, projectiles, rounds, combo/hitstun), mouse-aim facing override, forfeits and separate MMR writes |
| `apps/server/ssf3_arena.odin` | the core Soldat arena SSF3 steps its fighters in: flat enclosed core poly-map, core soldier spawn/mirror, `game.soldier_update` movement (2x horizontal motion, 6x gravity, jump force 2.88675, 4x side-jump lift), no-fuel jet/backflip and real animation state, grounded stabilisation on the flat floor |
| `apps/server/pause.odin` | `!p`/`!up`, 45-second player-pause auto-unpause, map-start hold, admin pause ownership and pause broadcasts |
| `apps/server/social.odin` | social chat poll/delivery, `/f`, `/c`, `/faction` and `/w` |
| `apps/server/gather_db.odin` | direct SQLite helpers and session authentication |
| `apps/server/gather_schema.odin` | Odin copy of the schema (including `ssf3_ratings` and `ssf3_matches`) |
| `apps/server/gather_test.odin` | real-socket gather integration tests, including the map-start hold |
| `apps/server/gather_social_test.odin` | assists/MVP, pause and 45-second auto-unpause, and social chat tests |
| `apps/server/gather_v039_test.odin` | v0.39.1 tests: effective-damage stats and rope, 45-second player pause limit, 10-second map-start hold |
| `apps/server/gather_party_test.odin` | friend party, public queue, clan 3v3 and party leave-rule tests |
| `apps/server/voice_test.odin` | real-socket voice relay and channel tests |
| `apps/client/match/ssf3_offline.odin` | offline SSF3 training: local practice-only SSF3 simulation (flat core arena, movement, punches, specials, powers, jet/backflip boost, idle Training Dummy, KO reset) used by the menu's SSF3 page |
| `apps/client/menu/ssf3.odin` | main-menu SSF3 page: pick a fighter and start offline training (under TRAINING, below Customize) |
| `apps/server/ssf3_test.odin` | SSF3 real core-Soldat movement (running, jumps, side-jump lift, roll, prone, no-fuel jet/backflip/walls), mouse aim, melee/specials, hand-spawned projectiles, secondary powers, practice, lobby, forfeit, concurrent deathmatch, MMR and wire tests |
| `apps/client/menu/menu.odin` | menu pages and rail, with the Gather tab available in game under Esc → Settings → Gather |
| `apps/client/menu/account.odin` | account, Gather page and in-game Gather tab: JOIN PUBLIC GATHER first/top, JOIN FRIEND/CLAN QUEUE, invite subviews, mini-game toggles and RETURN TO GAME |
| `apps/client/menu/social.odin` | social API data and the menu Social page state |
| `apps/client/menu/social_page.odin` | Faction, Clan and Friends tabs, chat and DM |
| `apps/client/menu/voice.odin` | Settings Voice tab: mode, devices, gain, volume and help |
| `apps/client/online/party.odin` | client party/queue rules, public queue line and UI state shared by the Gather pages and the in-match bar |
| `apps/client/online/ssf3.odin` | client SSF3 state (including `practice`), fighter data (including secondary powers), roles, status, fighter-picker rules and button state |
| `apps/client/match/gather.odin` | in-match mini-game bar (public queue state, waiting-room and deathmatch controls), dark modal map picker with pointer/numbers/1-9-0 hotkeys and decider, honour grid and post-gather stats/MVP overlays |
| `apps/client/match/ssf3.odin` | SSF3 overlay (arcade-neon UI, whole supplied background image contained in the arena, real Soldat animation frames plus the bounded leg-kick POA, Brackeys VFX special/power/projectile/hit effects at the old sizes, jet flames, superpower sounds, primary/secondary power picker, superpower guide, PRACTICE/STOP PRACTICE and Training Dummy UI, gather-queue strip and chat over the fight) |
| `apps/client/draw/ssf3_art.odin` | The SSF3 Brackeys VFX sheet loader (`data/ssf3/sparks/*.png`: fire_point/fire_blue, wavy_blue, electric_ring/green, big_hit, blood_impact) used for its special/power/hit effects |
| `scripts/ssf3_poa.py` | Generator for the bounded leg-kick POA (`ssf3_kick.poa`) |
| `scripts/ssf3_sparks.py` | Converts the user-supplied Brackeys VFX predrawn sheets into small transparent SSF3 sheets (`assets/data/ssf3/sparks/`) |
| `apps/client/menu/controls.odin` | Keybinds page, including the dedicated SSF3 section (ten actions: left/right/jump/crouch, jet, prone, light, heavy, block, secondary; mouse/keyboard/wheel bindable) |
| `apps/client/hud/menus.odin` | Escape, team, weapons (including the rope boots row), kick and map menus, including the dynamic Leave deathmatch / Leave SSF3 row |
| `apps/client/draw/preview.odin` | gostek preview poses, including SSF3's real Soldat animation frames and its fighting poses |
| `apps/client/match/voice.odin` | per-tick voice capture send and received-frame playback |
| `apps/client/sound/voice.odin` | miniaudio capture/playback engine, device list and mixing |
| `apps/client/online/line.odin` | line state: gather, party, SSF3 and voice frames |
| `apps/client/hud/draw_pause.odin` | the shared pause overlay with the 45-second auto-unpause note and the gather `MAP STARTS IN N` countdown |
| `assets/data/ssf3/background.png` | supplied Soldat map image (1926×686) used as the SSF3 background, fitted whole with the deck/feet line on the fighter floor |
| `assets/mods/classic/sfx/ssf3_*.wav` | dedicated arcade sounds for SSF3 superpowers, hits/blocks and KO |
| `assets/data/ssf3/README.md` | notes the supplied SSF3 background image and that the v0.40 Ash-centre render was replaced |
