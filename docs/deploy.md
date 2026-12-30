# Deploying the platform at soldat.c0ns.gripe

The stack has **web** (website, accounts, profiles, server-list lobby), **gather-server**
(the standalone **Mach** gather server, speaking v0.14.0's wire), **gather-server-2**
(the standalone **NMS** gather server, speaking the current wire), the four dedicated
waiting-room servers **waiting-deathmatch**, **waiting-run**, **waiting-rope** and
**waiting-ssm**, and **caddy** (TLS and reverse proxy). The website, all four waiting-room
servers and both gather servers share one SQLite file in the `sr-data` Docker volume. Each
gather server owns its public queue and runs one 3v3 gather at a time; the client's Gather
page chooses NMS (default) or Mach before joining. The gather servers no longer host the
waiting deathmatch or Super Soldat Mates: those run only on their own servers. The
waiting servers are ordinary public servers in the browser; Deathmatch, Run and Rope Run
hold five players each, and Super Soldat Mates holds six fighters plus its challenger
queue.

## First deploy

Requirements: Docker Engine with Compose v2, DNS for `soldat.c0ns.gripe` pointing at the
host (an A/AAAA record), and incoming TCP 80/443 plus UDP 23073, 23074, 23075, 23076,
23077, 23078 and 23079 reachable. On a host with UFW, allow those seven UDP ports (the old stack
opened 23073, 23074 and 23076 only).

```bash
cp .env.example .env
# edit .env: set SITE_ADDRESS, PUBLIC_URL, GAME_ADDRESS, GATHER_ADDRESS (NMS),
# GATHER_MACH_ADDRESS (Mach), GITHUB_REPOSITORY, WAITING_DEATHMATCH_PORT,
# WAITING_RUN_PORT, WAITING_ROPE_PORT, WAITING_SSM_PORT, and the ports if
# something already uses 80/443
docker compose up -d --build
docker compose ps
curl -fsS https://soldat.c0ns.gripe/healthz
```

Caddy obtains and renews the certificate for `SITE_ADDRESS` automatically once DNS
points at the host. Until then, set `SITE_ADDRESS=:80` and open the host over plain HTTP.

To update later:

```bash
git pull
docker compose up -d --build
```

The database is on the named volume and is not touched by a rebuild. Back it up with:

```bash
docker compose exec web sh -c 'cat /data/gather.db' > gather-$(date +%F).db
```

For a consistent hot backup, use SQLite's backup command or stop the gather server
first; WAL files (`-wal`, `-shm`) sit beside the database and are checkpointed on a
clean shutdown.

## Database size and growth

All competitive history and social chat share one SQLite file; the website, lobby and
both gather workers write it. Video clips also keep their original MJPEG AVI (`source`)
and game-audio WAV (`game_audio`) so the game can play them in a window, and the web
video (now the client's own H.264/AAC MP4): the source AVI is capped at 128 MiB (new
clients render at most 128 MiB), the client MP4 at 32 MiB, the game-audio WAV at 10 MiB,
the voice WAV at 8 MiB and the demo at 6 MiB per clip, and a player keeps one clip. That
is up to 184 MiB per player for a new client (an old AVI-only upload can store 128 MiB of
source plus a platform-generated web video). Uploads are capped by the platform itself (a
JSON request of at most 256 MiB), so Caddy needs no extra request-body limit.
`scripts/db-report.py` reports the clips table among the rest. The heaviest rows are the match heatmap points
(`match_map_events`) on the gather side and weapon rows (`deathmatch_weapon_stats`,
whose indexes roughly double their stored bytes) on the waiting deathmatch's continuous
side. A synthetic snapshot of 200 two-map gathers, 2,000 ten-player
deathmatch rounds and 10,000 chat messages came to 10.5 MiB: about **17 KiB per
gather** (120 heatmap points per map; the server caps a map at 1,024, so a very busy
map can add roughly 50 KiB) and about **2.9 KiB per deathmatch round**. The gather
history alone was 3.4 MiB. At five-minute public deathmatch rounds that is under
1 MiB/day while the lobby stays busy.

Inspect the live file from the host (read-only by default; no container tools needed):

```bash
scripts/db-report.py \
  --db /var/lib/docker/volumes/soldat-reloaded_sr-data/_data/gather.db
```

It prints the main/WAL sizes, free pages, the largest tables with their indexes, row
counts, and measured bytes per completed gather map, deathmatch round and chat
message. If free space runs short, checkpoint and vacuum after a backup:

```bash
docker compose stop gather-server gather-server-2 waiting-deathmatch waiting-run waiting-rope waiting-ssm web
scripts/db-report.py --vacuum \
  --db /var/lib/docker/volumes/soldat-reloaded_sr-data/_data/gather.db
docker compose start web gather-server gather-server-2 waiting-deathmatch waiting-run waiting-rope waiting-ssm
```

`--vacuum` needs free disk space about the size of the database and locks it; stopping
the writers is recommended. To reclaim the largest gather table without losing any
stats, heatmap points for matches older than 30 days can be pruned (dry-run without
`--apply`) and then vacuumed:

```bash
scripts/db-report.py --prune-events-days 30 \
  --db /var/lib/docker/volumes/soldat-reloaded_sr-data/_data/gather.db
scripts/db-report.py --prune-events-days 30 --apply --vacuum \
  --db /var/lib/docker/volumes/soldat-reloaded_sr-data/_data/gather.db
```

Pruning only deletes `match_map_events` rows of non-live matches; MMR, profiles,
leaderboards, per-map stats and Deathmatch/SSM history stay intact. Old gather pages
lose their heatmap points, so keep a backup if they matter.

## Admin panel

The website's `/admin` panel is disabled until `ADMIN_PASSWORD_HASH` is set. It uses one
shared panel password (no player account is an administrator), a separate `sr_admin`
HttpOnly/SameSite=Strict session cookie, CSRF-protected forms, a 10-attempts/15-minutes
login limit per client address, and a 12-hour session. Admin pages and the login form are
marked `noindex, nofollow`.

Generate a hash without putting the password in shell history:

```bash
read -rs ADMIN_PASSWORD
printf '%s' "$ADMIN_PASSWORD" | (cd platform && go run ./cmd/adminhash)
```

Put the result in `.env` **single-quoted**: the hash contains `$`, which Compose must not
expand.

```dotenv
ADMIN_PASSWORD_HASH='pbkdf2-sha256$600000$...'
```

Then rebuild/recreate the web service (`docker compose up -d --build web`). Changing
the hash invalidates every old admin session.

The panel can:

- **Delete gathers** that are completed or aborted. This removes the match, roster, maps,
  per-player stats, weapon stats, heatmap events and honours. For a completed TrueSkill-era
  gather it also replays the surviving TrueSkill history from the first TrueSkill-rated
  gather and rewrites every surviving TrueSkill-era match's MMR before/after and each
  affected account's MMR, TrueSkill mean/uncertainty and rated-game count in the same
  transaction. Accounts' stats and honour sums are derived from the surviving gather rows.
  A gather from the old Elo era before TrueSkill is refused because its history cannot be
  rebuilt, and a live gather blocks deleting a completed gather. A player already connected
  to a game server keeps the MMR they joined with until they reconnect; delete while nobody
  is connected, or have connected players reconnect before the next gather.
- **Ban or unban accounts from playing.** The game servers read `accounts.banned_at` and
  `accounts.ban_reason`: a banned signed-in account is refused at Hello, and players
  already connected are kicked by the twice-a-second poll. A ban does not block website
  sign-in; the account sees a banner there and can still use the site. It also does not
  stop an anonymous guest: the dedicated Deathmatch, Run and Rope Run servers accept
  guests, so use the game server's `/ban`/rcon for an address or hardware-ID ban when a
  guest must be kept out too. Gathers and Super Soldat Mates require sign-in and refuse
  the banned account.

Successful admin sign-ins and every ban, unban and deletion are written to the web
service's log with the client address.

## Backfilling historical flag stats

The scoring update adds `clean_caps`, `flag_carry_seconds`, `carrier_kills` and
`covering_kills` to `player_map_stats`. Existing rows start at zero. After the new
platform/server has run its schema migration, the host tool can derive those figures
for old maps that still have `match_map_events` (dry-run by default):

```bash
scripts/backfill-gather-scoring.py \
  --db /var/lib/docker/volumes/soldat-reloaded_sr-data/_data/gather.db
scripts/backfill-gather-scoring.py --apply \
  --db /var/lib/docker/volumes/soldat-reloaded_sr-data/_data/gather.db
```

It replays each map's saved grab/kill/death/return/capture order to rebuild clean caps
(a flag grabbed at home and never dropped or thrown before the capture), carrier kills
(kills of the current enemy carrier), and covering kills (kills by a teammate while one
carried the flag, credited only if the run ended in a capture). `flag_carry_seconds` is
an estimate: old event rows have no timestamps, so each run's share of the event
sequence is multiplied by the map's stored duration. Maps with no saved events remain
at zero, and maps already carrying any non-zero scoring column are skipped (use
`--force` to recompute). Run it with the database backed up first.

## Ports and addresses

| Name | Default | Notes |
|---|---|---|
| `SITE_ADDRESS` | `soldat.c0ns.gripe` | Caddy site address; `:80` for an HTTP-only local run |
| `PUBLIC_URL` | `https://soldat.c0ns.gripe` | links in the site and footer |
| `GAME_ADDRESS` | `soldat.c0ns.gripe:23073` | the guest game address shown by the site |
| `GATHER_ADDRESS` | `soldat.c0ns.gripe:23076` | public address of the current NMS gather server (also shown in How to play) |
| `GATHER_MACH_ADDRESS` | `soldat.c0ns.gripe:23074` | public address of the Mach (v0.14.0 wire) gather server |
| `GATHER_BACKUP_ADDRESS` | empty | optional fallback NMS gather server |
| `GATHER2_PORT` | `23076` | host UDP port of the NMS gather server |
| `GITHUB_REPOSITORY` | `tin0ob/soldatreloaded` | release repository the Download page points at |
| `GATHER_PORT` | `23074` | host UDP port forwarded to the Mach gather server |
| `WAITING_DEATHMATCH_PORT` | `23075` | host UDP port of the dedicated waiting-room Deathmatch server (also the client's default waiting deathmatch address) |
| `WAITING_RUN_PORT` | `23077` | host UDP port of the dedicated waiting-room Run server (also the client's default waiting Run address) |
| `WAITING_ROPE_PORT` | `23078` | host UDP port of the dedicated waiting-room Rope Run server (also the client's default waiting Rope Run address) |
| `WAITING_SSM_PORT` | `23079` | host UDP port of the dedicated Super Soldat Mates server (also the client's default SSM address) |
| `PUBLIC_IP` | empty | optional public IPv4 the waiting-room servers advertise to the lobby; needed when their heartbeats reach the website from a private Docker address |
| `WEB_PORT` | `8080` | host loopback-only port for the web service (local debugging) |
| `DISCORD_QUEUE_WEBHOOK` | empty | incoming Discord webhook for the public gather queue status updates |
| `ADMIN_PASSWORD_HASH` | empty | PBKDF2 hash for `/admin`; empty disables the admin panel |

The client's **Gather** page has two addresses: **NMS address** defaults to
`soldat.c0ns.gripe:23076` and **Mach address** to `soldat.c0ns.gripe:23074`; both can be
edited there. Its **PROTOCOL** row chooses NMS (default) or MACH and is saved in the
client config. The same page's **WAITING-ROOM SERVERS** section holds the Deathmatch, Run,
Rope Run and Super Soldat Mates addresses (`soldat.c0ns.gripe:23075`, `:23077`, `:23078`
and `:23079` by default). The old
official lobby/worker defaults are migrated on load.

The public web service is not published directly except on `127.0.0.1:8080`; Caddy is
the public entry point. The four waiting-room servers are listed in the server browser
through their lobby heartbeats; the two gather servers are listed in the game's Gather
page by their configured addresses and require a signed-in account. A server started
with `-protocol:mach` speaks v0.14.0's wire; one started with `-protocol:nms` (the
default) speaks the current wire. A server speaks one protocol; run one of each.

## New repository and auto-update

The game's launcher already follows GitHub's latest release over fixed URLs. The
release repository is now a build setting:

```odin
REPOSITORY :: #config(SOLDATRELOADED_REPOSITORY, "tin0ob/soldatreloaded")
```

The release workflow passes `-define:SOLDATRELOADED_REPOSITORY=${GITHUB_REPOSITORY}` when
it builds the launcher (`.github/actions/package/action.yml`), so a copy of this repository
under a new owner automatically builds a launcher that updates from that new repository.
For the website, set `GITHUB_REPOSITORY` in `.env` to the same `owner/repo` so Download
buttons point at its releases.

To move to a new repo:

1. Create the new repository and push this branch/tag history to it. Keep the
   `vMAJOR.MINOR.PATCH` release-tag convention (`docs/git.md`).
2. Push an annotated tag, for example `v0.2.0`. The existing release workflow tests,
   packages the client for Windows/Linux, packages the server, and publishes the
   release and manifests. The launcher built by that tag points at the new repository.
3. On the server, set `GITHUB_REPOSITORY` and `SITE_ADDRESS` in `.env`, point DNS at the
   host and run `docker compose up -d --build`.
4. Existing players who already have the old launcher will keep following the old
   repository until they install the new release once. Announce that one migration
   download; every later update is automatic again.

The product name stays **Soldat Reloaded** for now. When it is rebranded, change the
visible names in the client/menu, the website templates, the launcher URLs and the
release constants together; the gather protocol and database do not depend on the name.

## Public-server lobby

The web service implements the same server-list API the old lobby did:

| | | |
|---|---|---|
| `POST /v1/servers` | `{"port":23074}` or `{"port":23074,"address":"203.0.113.10"}` | heartbeat; returns `{"address","port","heartbeat_seconds"}` |
| `DELETE /v1/servers` | `{"port":23074}` | remove the caller's listing |
| `GET /v1/servers` | | JSON list with `last_seen` |
| `GET /v1/servers.txt` | | one `address:port` per line; what the game browser reads |

Heartbeat listings live in memory and expire after 95 seconds. Up to 16 servers per
source address are accepted. An advertised address must be a public IPv4 address.

## Updating the shared schema

Change `platform/internal/store/schema.sql`, then update
`apps/server/gather_schema.odin` with the same statements. The platform runs the schema
on every start; the gather server also runs its copy with `IF NOT EXISTS`. For an
existing production database, add a migration for any column change that `CREATE TABLE
IF NOT EXISTS` cannot apply.

## Tests

```bash
cd platform && go test ./...
cd .. && odin test apps/server -define:ODIN_TEST_THREADS=1
odin test tests/server -define:ODIN_TEST_THREADS=1
```

The Go tests cover password hashing, sessions, stats aggregation, the JSON API, cookies
and CSRF, page rendering and the lobby. The Odin gather tests start a real server and
six clients, use a temporary SQLite file, run the full vote/all-six map-3 and 2–0 paths, and
check voiding and MMR.
