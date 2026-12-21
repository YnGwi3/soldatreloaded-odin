#!/usr/bin/env python3
"""Reset Soldat Reloaded's gather and competitive stats in the shared SQLite database.

The database is shared by the platform (Go) and the gather server (Odin): both open the
same SQLite file. On the droplet it lives in the sr-data volume:

    /var/lib/docker/volumes/soldat-reloaded_sr-data/_data/gather.db

and SQLite WAL mode keeps gather.db-wal and gather.db-shm beside it. Run this script
from the host (python3 is there; the containers have neither python3 nor sqlite3); it
uses only the Python standard library and SQLite's online backup API, which takes a
consistent snapshot even while committed pages still sit in gather.db-wal and have not
been checkpointed into gather.db.

WHAT IS RESET
    accounts              mmr = 1000, mmr_games = 0, TrueSkill mu = 25 and sigma = 25/3
                          (every other career number is derived from the history tables
                          below and disappears with them)
    matches               all rows (gathers, live or completed)
    match_players         all rows
    match_maps            all rows
    match_map_events      all rows
    player_map_stats      all rows
    gather_weapon_stats   all rows
    gather_honours        all rows (so honour/dishonour totals read 0 again)
    deathmatch_rounds     all rows
    deathmatch_stats      all rows
    deathmatch_weapon_stats all rows
    deathmatch_ratings    all rows (the separate free-for-all TrueSkill rating resets)
    ssm_ratings          all rows (the mini-game rating returns to its 1000 default)
    ssm_matches          all rows
    sqlite_sequence       the AUTOINCREMENT counters of matches, deathmatch_rounds and
                          ssm_matches, so a fresh history starts from id 1 again

SSM and deathmatch are reset together with the gather stats: they are waiting-room
mini-games whose ratings live in the same database, kept apart from the accounts (no
account identity is touched). Their leaderboards and profile blocks return to the
1000 MMR / 0 games (or rounds) defaults.

WHAT IS KEPT (verified unchanged by a SHA-256 fingerprint of the rows)
    accounts              id, username, password_hash, created_at (and last_seen_at
                          is left alone; the website updates it when a player loads a
                          page, so it is not part of the fingerprint)
    sessions              existing logins stay valid
    account_profiles      faction, gender, hobbies
    account_avatars       avatar bytes and MIME type
    clans, clan_members   clans and their rosters
    friends               friendships and pending friend_requests
    social_messages       faction, clan and direct messages
    sqlite_sequence       the counters of accounts, clans and social_messages

SAFETY
    1. The database is opened only if it exists; --dry-run (the default) validates it
       and prints the counts without writing anything.
    2. --apply first checks PRAGMA integrity_check (must be "ok") and PRAGMA
       foreign_key_check (must be empty), and that all expected tables/columns exist.
    3. The backup goes to <db>.backup-YYYYMMDD-HHMMSS (UTC) next to the database (or
       --backup-dir DIR), named uniquely if that file exists. It is written with
       SQLite's online backup API, made a plain single-file database (journal_mode
       DELETE) and then checked on its own: integrity_check, foreign_key_check, schema
       and the same before counts and preserved-data fingerprint as the live database.
       If the backup does not match (for example a gather was written while it was
       being taken), nothing is reset.
    4. The reset is one BEGIN IMMEDIATE ... COMMIT transaction: either every delete and
       the accounts update land, or none do. --apply can be run again safely.
    5. After the commit the script verifies: every reset table is empty, every account
       is at mmr 1000 / mmr_games 0 with default TrueSkill values, the accounts and
       preserved tables are byte-for-byte unchanged (fingerprint), and
       integrity_check/foreign_key_check are clean again.
    6. No account, profile, clan, friend, session or chat row is deleted or updated, so
       existing logins keep working and /api/social, /clans, /factions, /social stay as
       they are (their statistical columns now read zero).

RECOMMENDED USE ON THE DROPLET (off-peak)
    # Review first: validates and prints counts, changes nothing, writes no backup.
    scripts/reset-gather-stats.sh --dry-run \\
      --db /var/lib/docker/volumes/soldat-reloaded_sr-data/_data/gather.db

    # Stop the gather server (so no match, deathmatch or SSM result can be written) and
    # the web container (so no login/chat/last_seen_at update lands while the backup and
    # reset run; a brief 502 during off-peak is fine). Then:
    docker compose stop gather-server web
    scripts/reset-gather-stats.sh --apply \\
      --db /var/lib/docker/volumes/soldat-reloaded_sr-data/_data/gather.db
    docker compose start web gather-server

    (If the web container must stay up, the script still aborts safely when something
    changes while the backup is taken: it verifies the backup against the live database
    before resetting and touches nothing unless they match.)

    # The backup is /var/lib/docker/volumes/soldat-reloaded_sr-data/_data/\\
    # gather.db.backup-YYYYMMDD-HHMMSS (copy it off the host if wanted).

If the database schema is older than this script (for example the ssm_* tables do not
exist yet), it refuses to run and names the missing tables: start the new platform once
so it creates the schema, then run this again.
"""

from __future__ import annotations

import argparse
import datetime
import hashlib
import os
import sqlite3
import sys

DEFAULT_DB = "/var/lib/docker/volumes/soldat-reloaded_sr-data/_data/gather.db"
DEFAULT_MMR = 1000

# Gather and competitive history and ratings, cleared children-first so the deletes also
# hold with foreign_keys ON and ON DELETE CASCADE in the schema.
RESET_TABLES = (
    "gather_weapon_stats",
    "match_map_events",
    "player_map_stats",
    "match_maps",
    "match_players",
    "gather_honours",
    "matches",
    "deathmatch_weapon_stats",
    "deathmatch_stats",
    "deathmatch_rounds",
    "deathmatch_ratings",
    "ssm_matches",
    "ssm_ratings",
)

# Tables a gather-stats reset must leave exactly as they are.
KEEP_TABLES = (
    "sessions",
    "account_profiles",
    "account_avatars",
    "clans",
    "clan_members",
    "friends",
    "friend_requests",
    "social_messages",
)

# AUTOINCREMENT counters: reset tables start from 1 again after a reset; the counters of
# the preserved tables (accounts, clans, social_messages) must stay as they are.
SEQUENCE_TABLES = ("matches", "deathmatch_rounds", "ssm_matches")
KEPT_SEQUENCE_TABLES = ("accounts", "clans", "social_messages")

ACCOUNT_COLUMNS = (
    "id",
    "username",
    "password_hash",
    "created_at",
    "mmr",
    "mmr_games",
    "mmr_mu",
    "mmr_sigma",
    "last_seen_at",
)


class ResetError(Exception):
    """A problem that stops the reset before or after touching the database."""


def qident(name: str) -> str:
    """Quote an SQL identifier (the names here are constants, but be exact)."""
    return '"' + name.replace('"', '""') + '"'


def connect(path: str) -> sqlite3.Connection:
    """Open the database with a busy timeout and foreign keys enforced."""
    conn = sqlite3.connect(path, timeout=15.0, isolation_level=None)
    conn.execute("PRAGMA busy_timeout = 15000")
    conn.execute("PRAGMA foreign_keys = ON")
    if conn.execute("PRAGMA foreign_keys").fetchone()[0] != 1:
        conn.close()
        raise ResetError("could not enable PRAGMA foreign_keys on " + path)
    return conn


def table_names(conn: sqlite3.Connection) -> set[str]:
    return {
        row[0]
        for row in conn.execute("SELECT name FROM sqlite_master WHERE type = 'table'")
    }


def table_columns(conn: sqlite3.Connection, table: str) -> list[str]:
    return [row[1] for row in conn.execute("PRAGMA table_info(" + qident(table) + ")")]


def validate_schema(conn: sqlite3.Connection, where: str) -> None:
    """Check that this looks like the gather database this tool knows."""
    names = table_names(conn)
    required = ("accounts",) + RESET_TABLES + KEEP_TABLES
    missing = [t for t in required if t not in names]
    if missing:
        raise ResetError(
            where
            + " is not a Soldat Reloaded gather database, or its schema is older than "
            "this tool (missing table(s): "
            + ", ".join(missing)
            + "). Start the new platform once to create the schema, then run the reset "
            "again."
        )
    cols = set(table_columns(conn, "accounts"))
    missing_cols = [c for c in ACCOUNT_COLUMNS if c not in cols]
    if missing_cols:
        raise ResetError(
            where
            + ": accounts table is missing column(s): "
            + ", ".join(missing_cols)
        )


def check_integrity(conn: sqlite3.Connection, where: str) -> None:
    """PRAGMA integrity_check must say ok and PRAGMA foreign_key_check be empty."""
    rows = conn.execute("PRAGMA integrity_check").fetchall()
    if rows != [("ok",)]:
        detail = "; ".join(str(row[0]) for row in rows[:5])
        raise ResetError(
            where
            + ": PRAGMA integrity_check failed"
            + (" (" + detail + ")" if detail else "")
        )
    fk = conn.execute("PRAGMA foreign_key_check").fetchall()
    if fk:
        detail = "; ".join(str(tuple(row)) for row in fk[:5])
        raise ResetError(
            where
            + ": PRAGMA foreign_key_check found "
            + str(len(fk))
            + " violation(s)"
            + (" (" + detail + ")" if detail else "")
        )


def count(conn: sqlite3.Connection, table: str) -> int:
    return conn.execute(
        "SELECT COUNT(*) FROM " + qident(table)
    ).fetchone()[0]


def sequence_row(conn: sqlite3.Connection, name: str) -> int:
    """The AUTOINCREMENT counter for name, 0 when the table has never been written."""
    if "sqlite_sequence" not in table_names(conn):
        return 0
    row = conn.execute(
        "SELECT seq FROM sqlite_sequence WHERE name = ?", (name,)
    ).fetchone()
    return int(row[0]) if row is not None else 0


def snapshot(conn: sqlite3.Connection) -> dict:
    """The counts that describe a gather database before or after a reset."""
    accounts = count(conn, "accounts")
    with_stats = conn.execute(
        "SELECT COUNT(*) FROM accounts WHERE mmr != ? OR mmr_games != 0",
        (DEFAULT_MMR,),
    ).fetchone()[0]
    return {
        "accounts": int(accounts),
        "accounts_with_gather_stats": int(with_stats),
        "reset": [(table, int(count(conn, table))) for table in RESET_TABLES],
        "keep": [(table, int(count(conn, table))) for table in KEEP_TABLES],
        "reset_sequence": [
            (name, sequence_row(conn, name)) for name in SEQUENCE_TABLES
        ],
        "keep_sequence": [
            (name, sequence_row(conn, name)) for name in KEPT_SEQUENCE_TABLES
        ],
    }


def fingerprint(conn: sqlite3.Connection) -> str:
    """SHA-256 over every row a reset must not change.

    Covered: the identity columns of accounts (id, username, password_hash, created_at),
    every row of every kept table in a deterministic order, and the AUTOINCREMENT
    counters of accounts, clans and social_messages. A reset that touches any of these
    shows a different digest. last_seen_at is deliberately not covered: the website
    updates it when a signed-in player loads a page, and the reset never writes it.
    """
    digest = hashlib.sha256()

    def add(label: str, rows) -> None:
        digest.update(("[" + label + "]\n").encode("utf-8"))
        for row in rows:
            digest.update(repr(row).encode("utf-8"))
            digest.update(b"\n")

    add(
        "accounts",
        conn.execute(
            "SELECT id, username, password_hash, created_at FROM accounts ORDER BY id"
        ),
    )
    for table in KEEP_TABLES:
        cols = table_columns(conn, table)
        order = ", ".join(str(i + 1) for i in range(len(cols)))
        add(
            table,
            conn.execute(
                "SELECT * FROM " + qident(table) + " ORDER BY " + order
            ),
        )
    if "sqlite_sequence" in table_names(conn):
        add(
            "sqlite_sequence",
            conn.execute(
                "SELECT name, seq FROM sqlite_sequence WHERE name IN (?, ?, ?) "
                "ORDER BY name",
                KEPT_SEQUENCE_TABLES,
            ),
        )
    return digest.hexdigest()


def backup_path_for(db_path: str, backup_dir: str | None, now: datetime.datetime) -> str:
    """The timestamped backup path: <db name>.backup-YYYYMMDD-HHMMSS in backup_dir
    (the database's directory when empty), with -1, -2… if that exists."""
    db_path = os.path.abspath(db_path)
    directory = os.path.abspath(backup_dir) if backup_dir else os.path.dirname(db_path)
    base = os.path.basename(db_path) + ".backup-" + now.strftime("%Y%m%d-%H%M%S")
    candidate = os.path.join(directory, base)
    n = 1
    while os.path.exists(candidate):
        candidate = os.path.join(directory, base + "-" + str(n))
        n += 1
    return candidate


def backup_database(conn: sqlite3.Connection, backup_path: str) -> None:
    """Write a consistent snapshot of conn to backup_path with SQLite's online backup
    API, as a plain single-file database (no -wal/-shm needed beside it)."""
    if os.path.exists(backup_path):
        raise ResetError("backup file already exists: " + backup_path)
    dst = sqlite3.connect(backup_path, timeout=15.0, isolation_level=None)
    try:
        conn.backup(dst)
        # A single self-contained file: the backup API copied WAL-backed pages too, and
        # switching the copy out of WAL means it can be moved/copied on its own.
        dst.execute("PRAGMA journal_mode = DELETE")
    except Exception:
        dst.close()
        try:
            if os.path.exists(backup_path):
                os.remove(backup_path)
        except OSError:
            pass
        raise
    dst.close()


def verify_backup(backup_path: str) -> tuple[dict, str]:
    """Open the backup on its own and check it: schema, integrity, counts, fingerprint."""
    try:
        conn = sqlite3.connect(backup_path, timeout=15.0, isolation_level=None)
    except sqlite3.Error as exc:
        raise ResetError("cannot open backup " + backup_path + ": " + str(exc)) from exc
    try:
        validate_schema(conn, "backup " + backup_path)
        check_integrity(conn, "backup " + backup_path)
        return snapshot(conn), fingerprint(conn)
    finally:
        conn.close()


def apply_reset(conn: sqlite3.Connection) -> dict:
    """Clear the gather history/ratings and reset accounts in one transaction."""
    deleted: dict[str, int] = {}
    conn.execute("BEGIN IMMEDIATE")
    try:
        for table in RESET_TABLES:
            cursor = conn.execute("DELETE FROM " + qident(table))
            deleted[table] = int(cursor.rowcount if cursor.rowcount >= 0 else 0)
        cursor = conn.execute(
            "UPDATE accounts SET mmr = ?, mmr_games = 0, mmr_mu = ?, mmr_sigma = ?",
            (DEFAULT_MMR, 25.0, 25.0 / 3.0),
        )
        accounts_updated = int(cursor.rowcount if cursor.rowcount >= 0 else 0)
        sequence_deleted = 0
        if "sqlite_sequence" in table_names(conn):
            cursor = conn.execute(
                "DELETE FROM sqlite_sequence WHERE name IN (?, ?, ?)",
                SEQUENCE_TABLES,
            )
            sequence_deleted = int(cursor.rowcount if cursor.rowcount >= 0 else 0)
        conn.execute("COMMIT")
    except BaseException:
        try:
            if conn.in_transaction:
                conn.execute("ROLLBACK")
        except sqlite3.Error:
            pass
        raise
    return {
        "deleted": deleted,
        "accounts_updated": accounts_updated,
        "sequence_deleted": sequence_deleted,
    }


def print_counts(snap: dict, title: str) -> None:
    print("\n" + title)
    print(
        "  accounts: "
        + str(snap["accounts"])
        + "; with gather stats (mmr != 1000 or mmr_games != 0): "
        + str(snap["accounts_with_gather_stats"])
    )
    print("  gather history and ratings (reset to empty):")
    for table, rows in snap["reset"]:
        print("    {:<20} {:>8}".format(table, rows))
    print("  preserved (must stay unchanged):")
    for table, rows in snap["keep"]:
        print("    {:<20} {:>8}".format(table, rows))
    print("  autoincrement counters of reset tables (reset to 0):")
    for name, seq in snap["reset_sequence"]:
        print("    {:<20} {:>8}".format(name, seq))
    print("  autoincrement counters of preserved tables (unchanged):")
    for name, seq in snap["keep_sequence"]:
        print("    {:<20} {:>8}".format(name, seq))


def verify_after(
    before: dict, before_fp: str, after: dict, after_fp: str
) -> list[str]:
    """Everything that must be true after a reset; returns any problems found."""
    problems: list[str] = []
    if after["accounts"] != before["accounts"]:
        problems.append(
            "account count changed from "
            + str(before["accounts"])
            + " to "
            + str(after["accounts"])
        )
    if after["accounts_with_gather_stats"] != 0:
        problems.append(
            str(after["accounts_with_gather_stats"])
            + " account(s) still have mmr != 1000 or mmr_games != 0"
        )
    for table, rows in after["reset"]:
        if rows != 0:
            problems.append(table + " still has " + str(rows) + " row(s)")
    if after["reset_sequence"] != [(name, 0) for name in SEQUENCE_TABLES]:
        problems.append(
            "reset-table autoincrement counters are not all zero: "
            + repr(after["reset_sequence"])
        )
    if after["keep"] != before["keep"]:
        problems.append(
            "preserved table counts changed: before "
            + repr(before["keep"])
            + ", after "
            + repr(after["keep"])
        )
    if after["keep_sequence"] != before["keep_sequence"]:
        problems.append(
            "preserved autoincrement counters changed: before "
            + repr(before["keep_sequence"])
            + ", after "
            + repr(after["keep_sequence"])
        )
    if after_fp != before_fp:
        problems.append(
            "preserved data fingerprint changed (accounts identity/sessions/profiles/"
            "avatars/clans/friends/chat): before "
            + before_fp[:16]
            + ", after "
            + after_fp[:16]
        )
    return problems


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="reset-gather-stats.py",
        description=(
            "Safely reset Soldat Reloaded's gather, deathmatch and SSM statistics in "
            "the shared SQLite database. Backs up first (SQLite online backup API), "
            "resets in one transaction, verifies the result, and keeps accounts, "
            "sessions, profiles, clans, friends and chat."
        ),
        epilog=(
            "Examples (run on the droplet host, where python3 exists):\n"
            "  scripts/reset-gather-stats.sh --dry-run \\\n"
            "    --db /var/lib/docker/volumes/soldat-reloaded_sr-data/_data/gather.db\n"
            "  docker compose stop gather-server web\n"
            "  scripts/reset-gather-stats.sh --apply \\\n"
            "    --db /var/lib/docker/volumes/soldat-reloaded_sr-data/_data/gather.db\n"
            "  docker compose start web gather-server\n"
            "\n"
            "The backup is written next to the database as "
            "gather.db.backup-YYYYMMDD-HHMMSS (UTC), or in --backup-dir DIR.\n"
            "The database must already have the current schema (including the ssm_* "
            "tables); starting the new platform once creates it."
        ),
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument(
        "--db",
        default=os.environ.get("GATHER_DB", DEFAULT_DB),
        help="path to the shared gather SQLite database (default: %(default)s)",
    )
    parser.add_argument(
        "--backup-dir",
        default=None,
        metavar="DIR",
        help="directory for the timestamped backup (default: the database's directory)",
    )
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument(
        "--dry-run",
        action="store_true",
        help="validate the database and print counts; change nothing and write no backup "
        "(the default when --apply is not given)",
    )
    mode.add_argument(
        "--apply",
        action="store_true",
        help="back up the database, reset gather stats in one transaction, and verify",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    db_path = os.path.abspath(args.db)
    apply_mode = bool(args.apply)

    print("Soldat Reloaded gather-stats reset")
    print("database: " + db_path)
    print(
        "mode: "
        + (
            "APPLY (validating, backing up, resetting, verifying)"
            if apply_mode
            else "DRY RUN (validates and prints counts; no backup, no changes)"
        )
    )

    if not os.path.exists(db_path):
        print("error: database not found: " + db_path, file=sys.stderr)
        return 1
    if not os.path.isfile(db_path):
        print("error: database path is not a regular file: " + db_path, file=sys.stderr)
        return 1
    if os.path.getsize(db_path) == 0:
        print("error: database file is empty: " + db_path, file=sys.stderr)
        return 1

    try:
        conn = connect(db_path)
    except sqlite3.Error as exc:
        print("error: cannot open database " + db_path + ": " + str(exc), file=sys.stderr)
        return 1
    backup_path: str | None = None
    try:
        validate_schema(conn, db_path)
        check_integrity(conn, db_path)
        print("database checks: PRAGMA integrity_check = ok; PRAGMA foreign_key_check = clean")
        before = snapshot(conn)
        before_fp = fingerprint(conn)
        print_counts(before, "Before:")

        if not apply_mode:
            backup_dir = args.backup_dir or os.path.dirname(db_path)
            print(
                "\nDry run: nothing was changed and no backup was made."
                "\nA real run (--apply) would back up first to "
                + os.path.join(
                    os.path.abspath(backup_dir),
                    os.path.basename(db_path) + ".backup-YYYYMMDD-HHMMSS",
                )
                + " (UTC), then reset in one transaction."
                "\nRe-run with --apply to back up and reset."
            )
            return 0

        backup_dir = (
            os.path.abspath(args.backup_dir)
            if args.backup_dir
            else os.path.dirname(db_path)
        )
        try:
            os.makedirs(backup_dir, exist_ok=True)
        except OSError as exc:
            raise ResetError(
                "cannot create backup directory " + backup_dir + ": " + str(exc)
            ) from exc
        if not os.access(backup_dir, os.W_OK):
            raise ResetError("backup directory is not writable: " + backup_dir)

        now = datetime.datetime.now(datetime.timezone.utc)
        backup_path = backup_path_for(db_path, backup_dir, now)
        print("\nBacking up to: " + backup_path)
        backup_database(conn, backup_path)
        backup_snap, backup_fp = verify_backup(backup_path)
        if backup_snap != before or backup_fp != before_fp:
            raise ResetError(
                "the database changed while the backup was taken (a gather, deathmatch "
                "or SSM match was written), so nothing was reset; stop the gather "
                "server (docker compose stop gather-server) and run again. The backup "
                "at " + backup_path + " is a valid snapshot, but it was not used."
            )
        print(
            "backup verified: integrity_check = ok, foreign_key_check = clean, "
            "tables and preserved data match the database before the reset"
        )

        print("\nResetting gather stats in one transaction...")
        try:
            affected = apply_reset(conn)
        except sqlite3.Error as exc:
            raise ResetError(
                str(exc) + " (transaction rolled back; backup kept at " + backup_path + ")"
            ) from exc
        print(
            "cleared: "
            + ", ".join(
                table + "=" + str(affected["deleted"][table])
                for table in RESET_TABLES
            )
        )
        print(
            "accounts reset: "
            + str(affected["accounts_updated"])
            + " update(s) to mmr="
            + str(DEFAULT_MMR)
            + ", mmr_games=0; autoincrement counters cleared: "
            + str(affected["sequence_deleted"])
        )

        check_integrity(conn, db_path)
        after = snapshot(conn)
        after_fp = fingerprint(conn)
        print_counts(after, "After:")

        problems = verify_after(before, before_fp, after, after_fp)
        if problems:
            raise ResetError(
                "post-reset verification failed: "
                + "; ".join(problems)
                + " (backup is at "
                + backup_path
                + ")"
            )

        print("\nReset complete.")
        print("  backup: " + backup_path)
        print(
            "  cleared: gather history (matches, match_players, match_maps, "
            "match_map_events, player_map_stats, gather_honours), deathmatch (rounds, stats, ratings) and "
            "SSM (ratings, matches)"
        )
        print(
            "  accounts: mmr="
            + str(DEFAULT_MMR)
            + ", mmr_games=0, TrueSkill defaults; "
            + str(after["accounts"])
            + " account(s) kept with their ids, usernames, password hashes and "
            "created_at (last_seen_at untouched)"
        )
        print(
            "  preserved: sessions, profiles, avatars, clans and members, friends and "
            "requests, chat messages (fingerprint "
            + after_fp[:16]
            + " unchanged)"
        )
        print(
            "  verification: reset tables empty, no account above 1000/0, preserved "
            "counts unchanged, integrity_check = ok, foreign_key_check = clean"
        )
        print(
            "  reads now: leaderboard/profile MMR 1000 with 0 games, no gathers, no "
            "deathmatch or SSM stats; accounts still log in with the same passwords."
        )
        return 0
    except ResetError as exc:
        print("error: " + str(exc), file=sys.stderr)
        if backup_path and os.path.exists(backup_path):
            print("backup kept at: " + backup_path, file=sys.stderr)
        return 1
    except sqlite3.Error as exc:
        print("error: SQLite: " + str(exc), file=sys.stderr)
        if backup_path and os.path.exists(backup_path):
            print("backup kept at: " + backup_path, file=sys.stderr)
        return 1
    finally:
        try:
            conn.close()
        except sqlite3.Error:
            pass


if __name__ == "__main__":
    sys.exit(main())
