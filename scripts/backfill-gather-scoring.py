#!/usr/bin/env python3
"""Derive the soldat-stats-web flag inputs for older gather maps.

Rounds saved before the scoring columns existed have zeroes for clean_caps,
flag_carry_seconds, carrier_kills and covering_kills. The shared database still keeps
match_map_events for many of those maps: per-player kill/death/grab/return/capture rows
in the order they happened (no timestamps). From that sequence this tool reconstructs:

  * clean_caps       a capture whose flag run started at home, was not dropped or thrown,
                     and stayed in the capturer's hands;
  * carrier_kills    a kill of the player carrying the enemy flag at that moment;
  * covering_kills   kills by a teammate while another teammate carried the enemy flag,
                     credited only when that run ended in a capture;
  * flag_carry_seconds  an estimate from each run's span of event indices over the map's
                     stored duration (the events carry no per-event time).

It also follows returns and deaths, so a flag drop or a return voids a clean run and its
pending covering kills. Maps with no event rows are left untouched, as are maps that
already have any of these fields set (pass --force to recompute them). Run without
--apply first to see the counts; with --apply it writes one transaction and prints the
changed rows.
"""

from __future__ import annotations

import argparse
import collections
import os
import sqlite3
import sys

DEFAULT_DB = "/var/lib/docker/volumes/soldat-reloaded_sr-data/_data/gather.db"


def other(team: str) -> str:
    return "bravo" if team == "alpha" else "alpha"


def derive_map(events, teams: dict[int, str], duration: int):
    """Return {account_id: {clean_caps, flag_carry_seconds, carrier_kills, covering_kills}}."""
    n = len(events)
    result = collections.defaultdict(
        lambda: {
            "clean_caps": 0,
            "flag_carry_seconds": 0.0,
            "carrier_kills": 0,
            "covering_kills": 0,
        }
    )
    carrier = {"alpha": None, "bravo": None}
    flag_home = {"alpha": True, "bravo": True}
    run_start = {"alpha": None, "bravo": None}
    run_clean = {"alpha": False, "bravo": False}
    pending = {
        "alpha": collections.defaultdict(int),
        "bravo": collections.defaultdict(int),
    }

    def end_run(team: str, end_index: int, credit_capture: bool = False, capturer=None):
        player = carrier[team]
        if player is None:
            return
        if duration > 0 and run_start[team] is not None:
            result[player]["flag_carry_seconds"] += duration * max(
                end_index - run_start[team], 0
            ) / max(n, 1)
        if credit_capture and run_clean[team] and player == capturer:
            result[player]["clean_caps"] += 1
        if credit_capture:
            for killer, count in pending[team].items():
                result[killer]["covering_kills"] += count
        carrier[team] = None
        run_start[team] = None
        run_clean[team] = False
        pending[team] = collections.defaultdict(int)

    i = 0
    while i < n:
        _, account, kind, x, y = events[i]
        team = teams.get(account)
        if kind == "kill":
            # A kill ruling writes the killer's kill event (then an assist's, at the same
            # position), followed immediately by the victim's death event.
            group = []
            pos = (x, y)
            while i < n and events[i][2] == "kill" and (events[i][3], events[i][4]) == pos:
                group.append(events[i][1])
                i += 1
            if i < n and events[i][2] == "death" and (events[i][3], events[i][4]) == pos:
                death_index = i
                victim = events[i][1]
                i += 1
                victim_team = teams.get(victim)
                killer = group[0] if group else None
                killer_team = teams.get(killer) if killer is not None else None
                if (
                    killer is not None
                    and killer_team is not None
                    and victim_team is not None
                    and killer_team != victim_team
                ):
                    if carrier[victim_team] == victim:
                        result[killer]["carrier_kills"] += 1
                    if carrier[killer_team] is not None and carrier[killer_team] != killer:
                        pending[killer_team][killer] += 1
                if victim_team is not None and carrier[victim_team] == victim:
                    end_run(victim_team, death_index)
                    flag_home[victim_team] = False
            continue
        if kind == "death":
            victim_team = team
            if victim_team is not None and carrier[victim_team] == account:
                end_run(victim_team, i)
                flag_home[victim_team] = False
            i += 1
            continue
        if kind == "grab":
            if team is None:
                i += 1
                continue
            if carrier[team] is not None:
                # A second grab before any death/return/capture means the previous carrier
                # let the flag go (a throw or drop that has no event of its own).
                end_run(team, i)
            run_clean[team] = flag_home[team]
            carrier[team] = account
            run_start[team] = i
            flag_home[team] = False
            pending[team] = collections.defaultdict(int)
            i += 1
            continue
        if kind == "capture":
            if team is not None:
                end_run(team, i, credit_capture=True, capturer=account)
                flag_home[team] = True
                pending[team] = collections.defaultdict(int)
            i += 1
            continue
        if kind == "return":
            if team is not None:
                enemy = other(team)
                if carrier[enemy] is not None:
                    end_run(enemy, i)
                flag_home[enemy] = True
            i += 1
            continue
        i += 1

    for team in ("alpha", "bravo"):
        if carrier[team] is not None:
            end_run(team, n)
    return result


def backfill(conn: sqlite3.Connection, apply: bool, force: bool) -> None:
    maps = conn.execute(
        """
        SELECT mm.match_id, mm.map_number, mm.duration_seconds
        FROM match_maps mm
        JOIN matches m ON m.id = mm.match_id AND m.status = 'completed'
        ORDER BY mm.match_id, mm.map_number
        """
    ).fetchall()
    totals = collections.Counter()
    maps_done = 0
    maps_skipped = 0
    rows_changed = 0
    prepared = []
    for match_id, map_number, duration in maps:
        events = conn.execute(
            """
            SELECT rowid, account_id, kind, x, y FROM match_map_events
            WHERE match_id = ? AND map_number = ? ORDER BY rowid
            """,
            (match_id, map_number),
        ).fetchall()
        if not events:
            continue
        rows = conn.execute(
            """
            SELECT account_id, team, clean_caps, flag_carry_seconds, carrier_kills, covering_kills
            FROM player_map_stats WHERE match_id = ? AND map_number = ?
            """,
            (match_id, map_number),
        ).fetchall()
        if not rows:
            continue
        if not force and any(row[2] or row[3] or row[4] or row[5] for row in rows):
            maps_skipped += 1
            continue
        teams = {row[0]: row[1] for row in rows}
        derived = derive_map(events, teams, int(duration or 0))
        map_totals = collections.Counter()
        map_rows = []
        for account_id, _, _, _, _, _ in rows:
            values = derived.get(account_id)
            if values is None:
                values = {
                    "clean_caps": 0,
                    "flag_carry_seconds": 0.0,
                    "carrier_kills": 0,
                    "covering_kills": 0,
                }
            carry = int(round(values["flag_carry_seconds"]))
            record = (
                int(values["clean_caps"]),
                carry,
                int(values["carrier_kills"]),
                int(values["covering_kills"]),
                match_id,
                map_number,
                account_id,
            )
            map_rows.append(record)
            map_totals["clean_caps"] += record[0]
            map_totals["flag_carry_seconds"] += record[1]
            map_totals["carrier_kills"] += record[2]
            map_totals["covering_kills"] += record[3]
        totals.update(map_totals)
        prepared.append((match_id, map_number, map_rows))
        maps_done += 1
        rows_changed += len(map_rows)

    print(
        f"Maps with events backfilled: {maps_done}; already filled and skipped: {maps_skipped}; "
        f"player rows: {rows_changed}"
    )
    print(
        "Derived totals: "
        f"clean caps {totals['clean_caps']}, flag carry {totals['flag_carry_seconds']} s, "
        f"carrier kills {totals['carrier_kills']}, covering kills {totals['covering_kills']}"
    )
    if not apply:
        print("Dry run: nothing written. Run again with --apply to save these values.")
        return
    conn.execute("BEGIN IMMEDIATE")
    try:
        for match_id, map_number, map_rows in prepared:
            for clean, carry, carrier_kills, covering, m, mn, account in map_rows:
                conn.execute(
                    """
                    UPDATE player_map_stats
                    SET clean_caps = ?, flag_carry_seconds = ?,
                        carrier_kills = ?, covering_kills = ?
                    WHERE match_id = ? AND map_number = ? AND account_id = ?
                    """,
                    (clean, carry, carrier_kills, covering, m, mn, account),
                )
        conn.execute("COMMIT")
    except Exception:
        conn.execute("ROLLBACK")
        raise
    print(f"Updated {rows_changed} player_map_stats rows.")


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Derive clean caps, flag carry time, carrier kills and covering kills for old gather maps.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=__doc__,
    )
    parser.add_argument("--db", default=DEFAULT_DB, help="path to gather.db")
    parser.add_argument("--apply", action="store_true", help="write the derived values")
    parser.add_argument(
        "--force",
        action="store_true",
        help="recompute maps even if their scoring columns are already non-zero",
    )
    args = parser.parse_args()
    if not os.path.exists(args.db):
        print("No database at " + args.db, file=sys.stderr)
        return 1
    conn = sqlite3.connect(args.db, timeout=15.0)
    try:
        backfill(conn, args.apply, args.force)
    finally:
        conn.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
