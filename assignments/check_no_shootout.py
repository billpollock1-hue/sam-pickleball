"""
check_no_shootout.py

Runs as step 0 of run_all.sh, before the scrape-skip decision. Also invoked
every 15 minutes, all day, as part of the shootout-scraper launchd job.

DEN requires a minimum of 8 signed-up players to run a shootout. If today's
signup sheet has fewer than 8 players AT THE ACTUAL CUTOFF, there will be
no shootout today, and there's nothing to scrape.

This reads today's live player count directly from the signup monitor's own
state file (signup_monitor_state.json) rather than opening a separate browser
session. The monitor already polls DEN every 15 minutes and persists exactly
this information -- there's no reason to duplicate that work with a second,
slower, more fragile Playwright session (the original browser-based version
of this script hung for 30s on Vaadin's date-picker overlay). This version
has no browser dependency at all and should complete in well under a second.

CUTOFF-GATED WRITE (added after the shootout-scraper job moved to 15-minute
all-day polling): this script used to write a no-shootout record on ANY run
where the count was under 8 -- fine when it only ran 3x/day at 10:42 AM or
later, but with 15-minute polling starting well before dawn, an early-morning
run could see e.g. 7 signups (before people finished signing up) and lock in
"no shootout" hours before the real cutoff, even though the 8th player
signed up shortly after. Confirmed live 2026-07-23. Now only WRITES a
no-shootout record once the real cutoff (matching run_all.sh's own CUTOFF)
has actually passed.

SELF-CORRECTING: if today is currently marked no-shootout but a later check
finds the count has recovered to the real minimum (e.g. that same 8th
player, or a shootout gets manually launched anyway), the stale entry is
removed automatically -- a temporary early-morning dip should never
permanently block the rest of the day, since this script re-checks every
15 minutes regardless.

If under 8 at/after the cutoff, records today's date in
data/no_shootout_dates.csv so that:
  - run_all.sh's required_date walk-back treats today like a weekend (a date
    that never had -- and now provably won't have -- a shootout to scrape).
  - generate_assignments_viewer.py can warn accordingly instead of showing
    the misleading PRELIMINARY banner for this date.
  - launcher_poller.py skips attempting an automated launch for today.
"""

import json
import sys
from pathlib import Path
from datetime import datetime, time
from zoneinfo import ZoneInfo

import pandas as pd

MIN_PLAYERS_FOR_SHOOTOUT = 8

# Matches Bill's confirmed 6:40 AM MST cutoff for the signup-count
# determination -- earlier than run_all.sh's own results-availability
# CUTOFF (8:15 AM), since this check only needs signups to be settled,
# not results to be posted.
CUTOFF = time(6, 40)

# Anchored to the script's own location, not the current working directory --
# run_all.sh invokes this via `(cd assignments && python3 check_no_shootout.py)`,
# and a cwd-relative "data/no_shootout_dates.csv" silently wrote to
# assignments/data/no_shootout_dates.csv instead of the repo-root data/ that
# run_all.sh's SHOULD_SKIP_SCRAPE block actually reads from. This resolves to
# the same repo-root data/ directory regardless of what cwd the script is
# launched from.
NO_SHOOTOUT_LOG = Path(__file__).resolve().parent.parent / "data" / "no_shootout_dates.csv"

# Deployed runtime copy of the signup monitor -- this is where the actual
# launchd job runs from and writes its state, per the known divergence
# between the git-tracked signup-monitor/ source and this live copy.
MONITOR_STATE_FILE = Path(
    "/Users/billpollock/Library/Application Support/PBMonitor/signup_monitor_state.json"
)


def now_mt():
    return datetime.now(ZoneInfo("America/Phoenix"))


def todays_date():
    return now_mt().date()


class NoSnapshotForToday(RuntimeError):
    """The signup monitor's state has no snapshot for today's date."""


LAUNCHER_CONFIG = Path(__file__).resolve().parent.parent / "launcher" / "launcher_config.json"
MONITOR_FRESH_SECONDS = 30 * 60


def monitor_state_is_fresh():
    """True if the signup monitor saved its state within the last 30 minutes,
    i.e. it is running and simply found no sheet for today (not a dead monitor)."""
    try:
        age = datetime.now().timestamp() - MONITOR_STATE_FILE.stat().st_mtime
        return age <= MONITOR_FRESH_SECONDS
    except Exception:
        return False


def launched_today(today_str):
    """True if the launcher already recorded a successful launch today."""
    try:
        cfg = json.loads(LAUNCHER_CONFIG.read_text())
        return cfg.get("last_autolaunch_date") == today_str
    except Exception:
        return False


def get_todays_signup_count(today_str):
    if not MONITOR_STATE_FILE.exists():
        raise RuntimeError(f"Signup monitor state file not found: {MONITOR_STATE_FILE}")

    state = json.loads(MONITOR_STATE_FILE.read_text())
    snapshots = state.get("snapshots", {})

    if today_str not in snapshots:
        raise NoSnapshotForToday(
            f"No snapshot for {today_str} in signup monitor state yet -- "
            f"the monitor may not have polled today's sheet."
        )

    snap = snapshots[today_str]

    if snap.get("closed") and "players" not in snap:
        # Sheet marked closed before any players were ever recorded --
        # treat as zero signups rather than erroring.
        return 0, snap.get("last_checked")

    players = snap.get("players", [])
    return len(players), snap.get("last_checked")


def record_no_shootout(date_obj, reason=None, source="auto"):
    NO_SHOOTOUT_LOG.parent.mkdir(parents=True, exist_ok=True)

    if NO_SHOOTOUT_LOG.exists():
        existing = pd.read_csv(NO_SHOOTOUT_LOG, dtype=str)
    else:
        existing = pd.DataFrame(columns=["date", "source"])
    if "source" not in existing.columns:
        existing["source"] = ""

    date_str = date_obj.strftime("%Y-%m-%d")
    if date_str in existing["date"].astype(str).values:
        print(f"{date_str} already recorded as a no-shootout date -- nothing to do.")
        return

    # Tagged "auto" (distinct from the admin panel's "manual" entries)
    # so remove_stale_no_shootout_entry() below only ever removes its
    # own kind of entry, never a deliberate manual cancellation.
    existing = pd.concat(
        [existing, pd.DataFrame([{"date": date_str, "source": source}])], ignore_index=True
    )
    existing.to_csv(NO_SHOOTOUT_LOG, index=False)
    print(f"✓ Recorded {date_str} in {NO_SHOOTOUT_LOG} ("
          f"{reason or f'fewer than {MIN_PLAYERS_FOR_SHOOTOUT} players signed up, past cutoff'}).")


def remove_stale_no_shootout_entry(date_obj):
    """
    Self-correction: if today was previously (and, as of this run,
    incorrectly) marked no-shootout -- most likely an early-morning
    snapshot that has since recovered to the real minimum, or a shootout
    got manually launched anyway -- remove the stale entry rather than
    leaving today permanently blocked for the rest of the day.
    """
    if not NO_SHOOTOUT_LOG.exists():
        return
    existing = pd.read_csv(NO_SHOOTOUT_LOG, dtype=str)
    if "source" not in existing.columns:
        existing["source"] = ""
    date_str = date_obj.strftime("%Y-%m-%d")
    row = existing[existing["date"].astype(str) == date_str]
    if row.empty:
        return
    if (row["source"] == "manual").any():
        print(f"{date_str} is a manually-recorded no-shootout date -- "
              f"leaving it alone (not auto-removing).")
        return
    existing = existing[existing["date"].astype(str) != date_str]
    existing.to_csv(NO_SHOOTOUT_LOG, index=False)
    print(f"✓ Removed stale no-shootout entry for {date_str} -- "
          f"signup count has recovered to the real minimum.")


def main():
    today = todays_date()
    today_str = today.strftime("%Y-%m-%d")
    now = now_mt()
    print(f"\n=== No-Shootout Check: {today.strftime('%A, %B %d, %Y')} MST ===\n")

    if today.weekday() >= 5:
        # Weekends are never play days (the launcher and the viewer already skip
        # them), so never record one. Without this guard the "no sheet exists" rule
        # added 2026-12-23 recorded every Saturday and Sunday as an auto date.
        print("Weekend -- not a play day; nothing to check or record.")
        return

    try:
        try:
            count, last_checked = get_todays_signup_count(today_str)
        except NoSnapshotForToday as e:
            # No sheet for today in the monitor's state. Before the cutoff, or if
            # the monitor looks dead/stale, or a launch already succeeded, record
            # nothing. Otherwise (monitor is alive, past 6:40 AM MST, no launch) the
            # sheet genuinely doesn't exist -- e.g. a holiday -- so record it.
            # --no-sheet-now (passed by the launcher poller after the launcher itself
            # found no sheet on Den): skip the 6:40 AM wait, since a weekday with no
            # sheet is intentional. The monitor-alive and not-launched checks below
            # still apply as corroboration.
            if now.time() < CUTOFF and "--no-sheet-now" not in sys.argv:
                print(f"No sheet snapshot yet for {today_str}, before the cutoff -- not recording anything yet.")
            elif launched_today(today_str):
                print(f"No snapshot for {today_str}, but a launch already succeeded today -- nothing to record.")
            elif not monitor_state_is_fresh():
                print(f"No snapshot for {today_str}, but the signup monitor's state is stale -- "
                      f"can't tell whether the sheet is missing; not recording anything.")
            else:
                record_no_shootout(today, reason="no signup sheet exists for today", source="auto_nosheet")
                print(f"\nResult: NO SHOOTOUT (no signup sheet for {today_str}; monitor is running).")
            return
        checked_note = f" (as of monitor's last check: {last_checked})" if last_checked else ""
        print(f"Current signup count for {today_str}: {count}{checked_note}")

        if count >= MIN_PLAYERS_FOR_SHOOTOUT:
            remove_stale_no_shootout_entry(today)
            print(f"\nResult: shootout expected to run ({count} >= "
                  f"{MIN_PLAYERS_FOR_SHOOTOUT} minimum). No action needed.")
        elif now.time() < CUTOFF:
            print(f"\nResult: only {count} signed up so far, but it's before "
                  f"{CUTOFF.strftime('%-I:%M %p')} MST -- too early to judge. "
                  f"Not recording anything yet; will re-check on the next cycle.")
        else:
            record_no_shootout(today)
            print(f"\nResult: NO SHOOTOUT ({count} < {MIN_PLAYERS_FOR_SHOOTOUT} "
                  f"minimum, and the {CUTOFF.strftime('%-I:%M %p')} MST cutoff has passed).")

    except Exception as e:
        # Fail soft: if the state file is missing/stale/malformed, don't
        # block the rest of run_all.sh -- just proceed without recording
        # anything, exactly as if this check didn't exist.
        print(f"⚠ No-shootout check failed, proceeding without recording "
              f"anything for today: {e}")


if __name__ == "__main__":
    main()
