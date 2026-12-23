#!/usr/bin/env python3
"""Report how the shared Soldat Reloaded SQLite database is growing.

The database is shared by the platform and the game servers; on the droplet it lives in
the sr-data volume:

    /var/lib/docker/volumes/soldat-reloaded_sr-data/_data/gather.db

This host tool is read-only by default. It prints the main database and WAL sizes, the
rows and bytes of each table (including its indexes when SQLite's dbstat table is
available), and the measured bytes per completed gather map, per deathmatch round and per
chat message.

Optional maintenance (never implicit):
  --checkpoint              checkpoint and truncate the WAL now
  --vacuum                  checkpoint, VACUUM and ANALYZE to return free pages
                            (needs free disk space about the size of the database)
  --prune-events-days N     show how many old heatmap points would be deleted; with
                            --apply delete match_map_events for maps whose match ended
                            more than N days ago (all competitive stats are kept)

Back up the database first before --vacuum or --apply, for example:
    docker compose exec web sh -c 'cat /data/gather.db' > gather-$(date +%F).db
"""

from __future__ import annotations

import argparse
import datetime
import os
import sqlite3
import sys

DEFAULT_DB = "/var/lib/docker/volumes/soldat-reloaded_sr-data/_data/gather.db"

GATHER_TABLES = (
    "matches",
    "match_players",
    "match_maps",
    "player_map_stats",
    "gather_weapon_stats",
    "match_map_events",
    "gather_honours",
)
DEATHMATCH_TABLES = (
    "deathmatch_rounds",
    "deathmatch_stats",
    "deathmatch_weapon_stats",
)


def human(n: float) -> str:
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if abs(n) < 1024 or unit == "TiB":
            return f"{n:.1f} {unit}" if unit != "B" else f"{int(n)} B"
        n /= 1024
    return f"{n:.1f} TiB"


def qident(name: str) -> str:
    return '"' + name.replace('"', '""') + '"'


def file_size(path: str) -> int:
    try:
        return os.path.getsize(path)
    except OSError:
        return 0


def connect_report(path: str) -> sqlite3.Connection:
    # A normal connection so SQLite can see the -wal file consistently; the report only
    # SELECTs and PRAGMAs unless an explicit maintenance flag asks otherwise.
    return sqlite3.connect(path, timeout=15.0)


def table_names(conn: sqlite3.Connection) -> set[str]:
    return {
        row[0]
        for row in conn.execute(
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'"
        )
    }


def table_sizes(conn: sqlite3.Connection) -> dict[str, int]:
    """Bytes per base table, including its indexes, via dbstat when available."""
    out: dict[str, int] = {}
    try:
        rows = conn.execute(
            """
            SELECT m.tbl_name, SUM(d.pgsize)
            FROM dbstat d
            JOIN sqlite_master m ON m.name = d.name
            WHERE m.type IN ('table', 'index')
            GROUP BY m.tbl_name
            """
        ).fetchall()
    except sqlite3.Error:
        return out
    for name, size in rows:
        out[name] = int(size or 0)
    return out


def table_bytes(conn: sqlite3.Connection, sizes: dict[str, int], tables: tuple[str, ...]) -> int:
    return sum(sizes.get(name, 0) for name in tables)


def report(conn: sqlite3.Connection, db_path: str) -> None:
    names = table_names(conn)
    sizes = table_sizes(conn)
    page_count = conn.execute("PRAGMA page_count").fetchone()[0]
    page_size = conn.execute("PRAGMA page_size").fetchone()[0]
    freelist = conn.execute("PRAGMA freelist_count").fetchone()[0]
    journal = conn.execute("PRAGMA journal_mode").fetchone()[0]
    total_files = (
        file_size(db_path)
        + file_size(db_path + "-wal")
        + file_size(db_path + "-shm")
    )
    print("Database:", db_path)
    print(
        f"  gather.db {human(file_size(db_path))}  "
        f"wal {human(file_size(db_path + '-wal'))}  "
        f"shm {human(file_size(db_path + '-shm'))}  "
        f"total {human(total_files)}"
    )
    print(
        f"  pages {page_count} x {page_size} B = {human(page_count * page_size)}, "
        f"free pages {freelist}, journal {journal}"
    )

    if not sizes:
        print("  (dbstat is not available in this SQLite build; table bytes unavailable)")
    else:
        print("\nLargest tables (with their indexes):")
        for name, size in sorted(sizes.items(), key=lambda x: x[1], reverse=True)[:15]:
            count = ""
            if name in names:
                try:
                    count = f"  {conn.execute('SELECT COUNT(*) FROM ' + qident(name)).fetchone()[0]} rows"
                except sqlite3.Error:
                    pass
            print(f"  {name:28s} {human(size):>10s}{count}")

    counts = {}
    for name in names:
        try:
            counts[name] = int(conn.execute("SELECT COUNT(*) FROM " + qident(name)).fetchone()[0])
        except sqlite3.Error:
            counts[name] = 0
    print("\nCompetitive history:")
    for name in GATHER_TABLES + DEATHMATCH_TABLES:
        if name in counts:
            print(f"  {name:24s} {counts[name]:8d} rows  {human(sizes.get(name, 0)):>10s}")

    completed_matches = 0
    completed_maps = 0
    try:
        completed_matches = int(
            conn.execute("SELECT COUNT(*) FROM matches WHERE status = 'completed'").fetchone()[0]
        )
        completed_maps = int(
            conn.execute(
                """
                SELECT COUNT(*) FROM match_maps mm
                JOIN matches m ON m.id = mm.match_id AND m.status = 'completed'
                """
            ).fetchone()[0]
        )
    except sqlite3.Error:
        pass
    gather_bytes = table_bytes(conn, sizes, GATHER_TABLES)
    dm_rounds = counts.get("deathmatch_rounds", 0)
    dm_bytes = table_bytes(conn, sizes, DEATHMATCH_TABLES)
    print("\nMeasured growth:")
    if completed_maps:
        print(
            f"  gather history: {human(gather_bytes)} for {completed_maps} maps "
            f"({completed_matches} gathers) = {human(gather_bytes / completed_maps)} per map, "
            f"{human(gather_bytes / completed_matches) if completed_matches else '—'} per gather"
        )
    else:
        print("  gather history: no completed maps yet")
    if dm_rounds:
        print(
            f"  deathmatch history: {human(dm_bytes)} for {dm_rounds} rounds "
            f"= {human(dm_bytes / dm_rounds)} per round"
        )
    else:
        print("  deathmatch history: no rounds yet")
    messages = counts.get("social_messages", 0)
    if messages:
        print(
            f"  social chat: {human(sizes.get('social_messages', 0))} for {messages} messages "
            f"= {human(sizes.get('social_messages', 0) / messages)} per message"
        )
    print(
        "  (bytes include each table's indexes; heatmap points are the largest gather table, "
        "weapon rows the largest deathmatch table)"
    )


def prune_events(conn: sqlite3.Connection, days: float, apply: bool) -> None:
    cutoff = int(
        (datetime.datetime.now(datetime.timezone.utc)
         - datetime.timedelta(days=days)).timestamp()
    )
    sql = """
        DELETE FROM match_map_events
        WHERE match_id IN (
            SELECT id FROM matches
            WHERE status <> 'live' AND COALESCE(ended_at, started_at) < ?
        )
    """
    if not apply:
        count = conn.execute(
            """
            SELECT COUNT(*) FROM match_map_events
            WHERE match_id IN (
                SELECT id FROM matches
                WHERE status <> 'live' AND COALESCE(ended_at, started_at) < ?
            )
            """,
            (cutoff,),
        ).fetchone()[0]
        print(
            f"Would delete {count} heatmap point rows older than {days:g} days "
            f"(cutoff {datetime.datetime.fromtimestamp(cutoff, datetime.timezone.utc).isoformat()}). "
            "Run again with --apply to delete them."
        )
        return
    conn.execute("BEGIN IMMEDIATE")
    try:
        cursor = conn.execute(sql, (cutoff,))
        conn.execute("COMMIT")
    except Exception:
        conn.execute("ROLLBACK")
        raise
    print(f"Deleted {cursor.rowcount} heatmap point rows older than {days:g} days.")


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Report how the shared Soldat Reloaded SQLite database is growing.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=__doc__,
    )
    parser.add_argument("--db", default=DEFAULT_DB, help="path to gather.db")
    parser.add_argument("--checkpoint", action="store_true", help="checkpoint and truncate the WAL")
    parser.add_argument("--vacuum", action="store_true", help="VACUUM and ANALYZE after checkpointing")
    parser.add_argument("--prune-events-days", type=float, default=0.0,
                        help="heatmap points to prune for matches older than this many days")
    parser.add_argument("--apply", action="store_true", help="actually delete pruned rows")
    args = parser.parse_args()

    if not os.path.exists(args.db):
        print("No database at " + args.db, file=sys.stderr)
        return 1
    maintenance = args.checkpoint or args.vacuum or args.prune_events_days > 0
    conn = sqlite3.connect(args.db, timeout=15.0) if maintenance else connect_report(args.db)
    try:
        if args.prune_events_days > 0:
            prune_events(conn, args.prune_events_days, args.apply)
        if args.checkpoint or args.vacuum:
            result = conn.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()
            print("WAL checkpoint:", result)
        if args.vacuum:
            conn.execute("VACUUM")
            conn.execute("ANALYZE")
            print("VACUUM and ANALYZE complete.")
        report(conn, args.db)
    finally:
        conn.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
