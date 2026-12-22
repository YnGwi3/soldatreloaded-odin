# Deploying the platform at soldat.c0ns.gripe

The stack has **web** (website, accounts, profiles, server-list lobby), **gather-server**
and **gather-server-2** (gather match workers, each one 3v3 at a time), **public-server**
(the Gather Lobby Deathmatch) and **caddy** (TLS and reverse proxy). The
website, the public lobby and both gather workers share one SQLite file in the `sr-data`
Docker volume. The public lobby hands six queued players to a free worker and the
worker returns them to the lobby after the match.

## First deploy

Requirements: Docker Engine with Compose v2, DNS for `soldat.c0ns.gripe` pointing at the
host (an A/AAAA record), and incoming TCP 80/443 plus UDP 23073 reachable.

```bash
cp .env.example .env
# edit .env: set SITE_ADDRESS, PUBLIC_URL, GAME_ADDRESS, GATHER_ADDRESS,
# GATHER_BACKUP_ADDRESS, GATHER_LOBBY_ADDRESS, GITHUB_REPOSITORY, and the ports if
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

## Ports and addresses

| Name | Default | Notes |
|---|---|---|
| `SITE_ADDRESS` | `soldat.c0ns.gripe` | Caddy site address; `:80` for an HTTP-only local run |
| `PUBLIC_URL` | `https://soldat.c0ns.gripe` | links in the site and footer |
| `GAME_ADDRESS` | `soldat.c0ns.gripe:23073` | the guest game address shown by the site |
| `GATHER_ADDRESS` | `soldat.c0ns.gripe:23074` | public address of gather match worker 1 (`-gather-worker`) |
| `GATHER_BACKUP_ADDRESS` | `soldat.c0ns.gripe:23076` | public address of gather match worker 2 (`-gather-worker`) |
| `GATHER_LOBBY_ADDRESS` | `soldat.c0ns.gripe:23075` | public lobby address shown in How to play and used by workers to return players |
| `GATHER2_PORT` | `23076` | host UDP port of the second gather worker |
| `GITHUB_REPOSITORY` | `tin0ob/soldatreloaded` | release repository the Download page points at |
| `GATHER_PORT` | `23074` | host UDP port forwarded to gather worker 1 (the public server keeps 23073) |
| `PUBLIC_PORT` | `23073` | host UDP port of the public lobby/deathmatch server; the site's public address and the client default use 23075, set externally in `.env` or your proxy/port mapping |
| `PUBLIC_IP` | empty | optional public IPv4 the guest public server advertises to the lobby; needed when its heartbeat reaches the website from a private Docker address |
| `WEB_PORT` | `8080` | host loopback-only port for the web service (local debugging) |
| `DISCORD_QUEUE_WEBHOOK` | empty | incoming Discord webhook for the public gather queue status updates |

The client's **Gather** address defaults to the public lobby
(`soldat.c0ns.gripe:23075`); the old official `23074`/`23076` defaults are migrated on
load. The two gather workers (`GATHER_ADDRESS` and `GATHER_BACKUP_ADDRESS`) are assigned
by the lobby and are not configured in the client. Self-hosted deployments that change
the lobby address set the client's address and `GATHER_LOBBY_ADDRESS` to match; the
official default ships as 23075. The public lobby's queue and the workers' assignment
rows live in the same SQLite database.

The public web service is not published directly except on `127.0.0.1:8080`; Caddy is
the public entry point. The public server is listed in the server browser and runs the
lobby on its public port (23075 in this deployment); gather workers are not
listed publicly and accept only the six accounts assigned to them. Guests may join the
public lobby; gathers still require a signed-in account.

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
