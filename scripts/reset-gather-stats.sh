#!/usr/bin/env bash
# Safe gather-stats reset for the droplet's shared SQLite database (task-29).
#
# The database lives on the host at
#   /var/lib/docker/volumes/soldat-reloaded_sr-data/_data/gather.db
# with gather.db-wal and gather.db-shm beside it while WAL is active. Run this on the
# host (python3 and its stdlib sqlite3 are there; the containers have neither python3
# nor sqlite3), as a user that can read and write the database's directory.
#
#   scripts/reset-gather-stats.sh --dry-run \
#     --db /var/lib/docker/volumes/soldat-reloaded_sr-data/_data/gather.db
#
#   # Off-peak, after reviewing the counts. Stop the gather server (no match, deathmatch
#   # or SSF3 result can be written) and the web container (no login/chat/last_seen_at
#   # update lands while the backup and reset run); a brief 502 is fine off-peak:
#   docker compose stop gather-server web
#   scripts/reset-gather-stats.sh --apply \
#     --db /var/lib/docker/volumes/soldat-reloaded_sr-data/_data/gather.db
#   docker compose start web gather-server
#
# If the web container must stay up, the script still aborts safely if anything changes
# while the backup is taken: it checks the backup against the live database first.
#
# --db defaults to the droplet path above; --backup-dir DIR puts the backup elsewhere
# (default: next to the database, as gather.db.backup-YYYYMMDD-HHMMSS in UTC).
# See reset-gather-stats.py --help and its header for what is reset and what is kept.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec python3 "$here/reset-gather-stats.py" "$@"
