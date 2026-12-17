# Gathers, accounts and stats

Soldat Reloaded's competitive side is a **gather**: six signed-in players, two teams
of three, best of three maps, with a team map vote and a full stat sheet saved to the
shared database. While the gather is idle, signed-in players can also play the
**waiting-room deathmatch**, a teamless free-for-all with no kill limit, five minutes
per random map and its own kills-ranked ladder. This document is the reference for both
formats, the post-gather **honour** and **stats** screens, and how the server implements
them, the social layer (factions, clans, friends and chat) and the clan and friend
queues.

The in-game version of this guide, with the map notes and competitive advice, is the
website's **How to play** page (`platform/internal/web/templates/tutorial.html`).

## Format

| | |
|---|---|
| Players | 6, each with a Soldat Reloaded account |
| Teams | 3v3, balanced by MMR |
| Maps | up to 3: Alpha's pick, Bravo's pick, then a random decider if needed |
| Map length | 10 minutes |
| Capture limit | 10 |
| Respawns | 3 to 5 seconds after a death |
| Weapons | all guns, WM-v4 numbers, one grenade at spawn |
| Series | best of three; 2–0 ends it after two maps |
| Draws | a map ends drawn when both teams have the same captures; a 1–1–1 or 0–0–0 series is a match draw |

### Queue and teams

The gather server hosts **one gather at a time**. While the queue is open, a signed-in
player can join or leave it. The first six in the queue form the next gather; the queue
is then closed until the gather has finished and its 45-second honour screen and
30-second stats screen have run. All six ready on the honour screen ends that wait
early.

The server splits the six into teams of three by choosing the split whose two MMR sums
are closest. The highest-MMR player on each team is that team's captain. One team is
Alpha, the other Bravo.

### Map vote

1. **Map 1 — Alpha's turn.** All ten maps are candidates. Only Alpha's three players can
   vote. They have 60 seconds and can change their vote while the timer runs.
2. **Map 2 — Bravo's turn.** Bravo votes on the nine maps that are not map 1, again for
   60 seconds.
3. **The decider.** If one team has won both opening maps, the gather ends. Otherwise —
   at 1–1, 1–0, 0–1 or 0–0 — the server chooses **map 3 at random from the eight maps
   that neither team picked**. There is no vote for the decider; a six-second transition
   runs before it starts.

The highest vote wins. If two or more maps are tied, the voting team's captain's vote
decides when it is for one of the tied maps; otherwise the server chooses at random
among the tied maps. A team that casts no votes at all leaves every candidate tied, so
the map is random.

### Clan and friend queues

The gather queue can be started in one of three modes. The first signed-in player to
join when the queue is empty chooses the mode:

- **Open queue**: anyone signed in may join. This is the ordinary gather queue.
- **Clan queue**: the first player must be in a clan. Only members of that clan may
  join. The queue shows the clan's name.
- **Friend queue**: the first player must have at least one friend. Only that player's
  friends may join. The first queued player is the host; the queue shows the host's
  name.

Only one queue runs at a time. While a clan or friend queue is waiting, players who
are not eligible cannot join it; they wait until the six eligible players start a
gather or the queue empties. A gather started from any mode is a normal gather: the
six are split into MMR-balanced teams. If the host leaves, the next queued player
becomes host and the mode stays; if the queue empties the mode resets to Open. The
mode also resets when a gather starts and when the server returns to idle after the
stats screen. The client's queue panel and Gather page show the active mode and
offer Open, Clan and Friends starts when the queue is empty.

After map 3, the team with more map wins takes the gather. Equal map wins is a draw.
Only completed gathers count toward profiles and MMR.

### Leaving and voids

If a player disconnects while the gather is in its vote, a map, or the decider
transition, the gather is **voided**: no stats and no MMR changes count, and the queue
opens again. Disconnecting after the series is decided, when the honour screen opens,
does not void it. Honour picks a player made before leaving still count. A queue player
who leaves before the six are locked in is simply removed from the queue.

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
dealt/taken, captures, flag grabs and returns, headshots, accuracy and the honour and
dishonour they received. The numbers are every map's stats added up, sent to the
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
the row. The MVP and assists are per gather; they are not stored on the profile or
counted toward MMR.

### Waiting-room deathmatch

While the gather is idle (the queue is open), any signed-in player connected to the
gather server can opt in from the in-game queue panel or the Gather page. Opting in does
**not** leave the gather queue.

| | |
|---|---|
| Players | any signed-in players, at least 2 for the clock to run |
| Teams | none: every soldier is on its own, with friendly fire |
| Maps | random from **Rok**, **Jungle**, **Arena**, **Arena2**, **Arena3**; no immediate repeat |
| Map length | 5 minutes |
| Kill limit | none: the map always runs the full five minutes |
| Respawns | the gather server's 3 to 5 second waves |
| Weapons | all guns, WM-v4 numbers, one grenade at spawn |
| Saved as | one `deathmatch_rounds` row and one `deathmatch_stats` row per participant |

The round starts paused with nobody opted in and resumes when two players are in. It
pauses again if the room drops below two. At five minutes the clock's end freezes the
score, the map is saved, and the next random deathmatch map starts after the scoreboard
countdown. If a gather's sixth player queues while a deathmatch is running, the
deathmatch map is saved with reason `gather`, the free-for-all ends, and the six go to
the gather's team map vote. After the gather the waiting room resets to a paused
deathmatch map and players opt in again.

The in-game queue panel and the Gather page have the Join/Leave Deathmatch toggle; from
chat, `/dm` (or `/deathmatch`) toggles it too, including while spectating.

Deathmatch kills and deaths do **not** affect gather MMR. The website's
`/leaderboard` page shows the separate **Deathmatch ranking** ordered by total kills,
then fewer deaths; `/api/deathmatch` exposes the same list, and `/api/me` and player
profiles include a `deathmatch` career block. The DM map pool lives under
`assets/data/maps` and is separate from the ten-map gather pool.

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
  create a clan (name 3–32 characters, tag 2–6 uppercase letters/digits), or join an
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
| `damage_dealt`, `damage_taken` | rounded damage exchanged with another player; self-damage is ignored |
| `captures` | flags captured |
| `flag_grabs`, `flag_returns`, `flag_drops`, `flag_throws` | flag plays |
| `headshots` | kills whose killing blow hit the head |
| `shots_fired`, `shots_hit` | trigger pulls of guns/projectiles, and damaging hits |

From those rows and the completed `match_players` / `match_maps` rows, the website
derives:

- **K/D** = kills ÷ deaths.
- **Win rate** = completed gathers won ÷ completed gathers played.
- **Damage ratio** = damage dealt ÷ damage taken.
- **Caps per map** = captures ÷ maps played.
- **Hit rate** = damaging hits ÷ shots fired. This is an indicator, not a precision
  percentage: a single shotgun blast can register several hits, and an explosion can hit
  several players.

Zero denominators show the numerator for kills and captures and 0 for the others, so a
profile never divides by zero. The profile also lists raw totals, gather and map records
and the last eight gathers with per-map lines.

The waiting-room deathmatch records its own round and player rows:
`deathmatch_rounds` (map, start, end, duration, reason: `time`, `gather` or `server`) and
`deathmatch_stats` (kills, deaths, damage dealt/taken, headshots, shots fired/hit per
account and round). The DM ranking and profile block sum those rows; no gather queries or
MMR touch them.

The honour screen writes `gather_honours` (the match, voter, target, `honour` or
`dishonour`, and when it was given). The gather leaderboard's Honour column and the
profile's honour counts aggregate those rows; they never change MMR.

Assists used by the post-gather stats screen and MVP are counted live from the series'
rulings; they are not written to `player_map_stats` and do not affect MMR. The MVP is
selected from the series totals and shown on the stats screen; it is not stored on the
profile.

### MMR

Every account starts at **1000 MMR**. After a completed gather:

1. Each team's average MMR before the match sets the expected result:
   `expected = 1 / (1 + 10 ^ ((avg_bravo - avg_alpha) / 400))`.
2. The actual result is 1 for Alpha's win, 0 for Bravo's and 0.5 for a draw.
3. Every player on a side moves by `32 × (actual - expected)` in that side's direction.
4. The new MMR is rounded, written to `accounts`, and recorded on the match row. A
   completed match adds one to the account's rated-games count.

The gather server reads the session's account at Hello. Because only one gather can run
and the queue is closed during it, no other match can move a player's MMR between the
queue and the result.

## The schema

`platform/internal/store/schema.sql` is the single source of truth and the Go platform
creates it on startup. `apps/server/gather_schema.odin` is a copy the Odin server runs
with `CREATE TABLE IF NOT EXISTS` so it can also start alone. Keep the two in step.

- `accounts` — username, password hash, MMR, rated games, timestamps.
- `sessions` — token hash, account, expiry.
- `matches` — start/end, status (`live`, `completed`, `aborted`), map picks, score and
  winner.
- `match_players` — the six players, team, captain, MMR before and after.
- `match_maps` — each map played, who picked it, caps, winner and duration.
- `player_map_stats` — one row per player per map.
- `deathmatch_rounds` — one row per waiting-room deathmatch map, with its map, start/end,
  duration and why it ended.
- `deathmatch_stats` — one row per player per deathmatch round, with kills, deaths,
  damage, headshots and shots.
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

## Player commands and controls

The gather server still accepts normal chat, team chat, radio, the scoreboard and admin
commands. In a gather:

- `/team` is refused; teams are set by the gather.
- The ordinary team menu is closed on a gather server; the gather panel is the
  queue, vote, honour and stats interface.

On any game server:

- The pause commands are chat lines **`!p`** and **`!up`**. `!p` pauses the game and
  `!up` resumes it. Each player may pause **once
  per map**; only the player who paused may unpause with `!up`, and other players are
  told who can resume. Spectators and bots cannot pause. Admin `/pause` and `/unpause`
  still work and override a player pause. While paused, the server freezes the round
  and shows a pause overlay to everyone, including a player who joins mid-pause. The
  waiting-room deathmatch's automatic pause does not need this command.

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
not connected to a server. `/dm` is still the deathmatch waiting-room toggle.

Use `Y` for team chat, `V` for radio, `F1` for the scoreboard and `Tab` for the weapons
menu. See the website's tutorial for the full default key list.

## Files

| File | Role |
|---|---|
| `core/network/message.odin` | wire messages: `Gather_Pool`, `Gather_State`, `Gather_Action`, `Gather_Summary`, `Pause`, and the account token in `Hello` |
| `platform/internal/store/schema.sql` | shared database schema, kept identical to `apps/server/gather_schema.odin` |
| `platform/internal/store/social.go` | profile, avatar, clan and friend data and queries |
| `platform/internal/store/chat.go` | social chat messages and validation |
| `platform/internal/store/clanstats.go` | clan and faction stats aggregates |
| `platform/internal/web/settings.go` | profile settings and avatar serving |
| `platform/internal/web/social.go` | social page actions (clans and friends) |
| `platform/internal/web/chat.go` | `/api/social/chat` |
| `platform/internal/web/clans.go` | `/clans`, `/clans/{tag}` and `/factions` pages |
| `apps/server/gather.odin` | queue and clan/friend modes, team balancing, votes, Bo3/decider, assists, MVP, honour, stats, MMR, database writes |
| `apps/server/pause.odin` | `!p`/`!up`, admin pause ownership and pause broadcasts |
| `apps/server/social.odin` | social chat poll/delivery, `/f`, `/c`, `/faction` and `/w` |
| `apps/server/gather_db.odin` | direct SQLite helpers and session authentication |
| `apps/server/gather_schema.odin` | Odin copy of the schema |
| `apps/server/gather_test.odin` | real-socket integration tests |
| `apps/server/gather_social_test.odin` | assists/MVP, pause, social chat and clan/friend queue tests |
| `apps/client/menu/account.odin` | account and gather page |
| `apps/client/menu/social.odin` | social API data and the menu Social page state |
| `apps/client/menu/social_page.odin` | Faction, Clan and Friends tabs, chat and DM |
| `apps/client/match/gather.odin` | queue modes, vote, honour grid and post-gather stats/MVP overlays |
| `apps/client/hud/draw_pause.odin` | the shared pause overlay |
