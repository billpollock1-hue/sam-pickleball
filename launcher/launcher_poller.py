#!/usr/bin/env python3
"""
launcher_poller.py

Invoked every 5 minutes by launchd (StartInterval=300). Checks
launcher_config.json; if mode is "step_percent" or "elo_autolaunch" and
current MST time has reached autolaunch_time_mst and we haven't already
auto-launched today, fires the corresponding shootout creation script and
logs the result.

This intentionally does NOT run as a long-lived sleeping process — polling
is resilient to the Mac sleeping/waking or the process being killed, matching
the hash-based skip-logic approach already used in run_all.sh (recompute
"should I act?" from state on disk every time, rather than trusting an
in-memory timer).

Log retention: launch_log.jsonl is trimmed to the last LOG_RETENTION_DAYS
days on every append, oldest entries first (matching the file's own
chronological write order) -- the control panel's own display already
reverses this to newest-first, so trimming the old end of the file never
disturbs what's currently visible without scrolling.

Play-date eligibility: mirrors run_all.sh's SHOULD_SKIP_SCRAPE /
check_no_shootout.py's own weekday + no_shootout_dates.csv awareness.
Without this, the poller had no concept of weekends or known no-shootout
days at all -- confirmed live on 2026-07-19 (a Sunday): it retried every
5 minutes for ~18 hours straight against a signup sheet that was never
going to behave like a real play day, all failing with the identical
"Could not open View Players" timeout, until the calendar rolled over to
Monday and a real attempt finally succeeded.
"""

import csv
import json
import re
import subprocess
import time
from datetime import datetime, timedelta
from pathlib import Path
from zoneinfo import ZoneInfo

BASE_DIR = Path(__file__).resolve().parent
CONFIG_PATH = BASE_DIR / "launcher_config.json"
LOG_PATH = BASE_DIR / "launch_log.jsonl"
MST = ZoneInfo("America/Phoenix")  # Arizona, no DST — matches "MST" label used everywhere else

LOG_RETENTION_DAYS = 30

# Last launch-failure detail, so main() can log a crash the launch script
# itself never got to log (see main()).
_LAST_FAILURE_DETAIL = {"msg": ""}

# Absolute path -- this script always runs from the same fixed location
# (~/sam-pickleball/launcher/), unlike the
# assignments/signup-monitor scripts that run from two different
# locations, so a single hardcoded path is safe here (matches the
# existing SCRIPT_PATHS convention below).
NO_SHOOTOUT_LOG = Path.home() / "sam-pickleball/data/no_shootout_dates.csv"

SCRIPT_PATHS = {
    "step_percent": str(Path.home() / "sam-pickleball/assignments/create_shootout.py"),
    "elo_autolaunch": str(Path.home() / "sam-pickleball/assignments/create_shootout_rating_seeded.py"),
}

SEEDING_LABELS = {
    "step_percent": "DEN Step/%",
    "elo_autolaunch": "Modified ELO",
}

# Matches Den's actual field text (confirmed via live screenshot, not the
# earlier "1-up/1-back/2-stay" terminology used elsewhere in the codebase
# before that correction).
SHUFFLE_LABELS = {
    "2u2b": "Two-up / Two-down",
    "1u1b2s": "One-up / One-down",
}


def is_eligible_play_date(date_obj):
    """
    False on weekends or any date logged in no_shootout_dates.csv (e.g.
    a weather cancellation) -- days that were never going to have a real
    signup sheet to launch against. Fails open (returns True) if the log
    can't be read, so a broken/missing file never silently blocks a
    legitimate launch attempt.
    """
    if date_obj.weekday() >= 5:  # Saturday=5, Sunday=6
        return False
    if NO_SHOOTOUT_LOG.exists():
        try:
            with NO_SHOOTOUT_LOG.open(newline="", encoding="utf-8") as f:
                reader = csv.DictReader(f)
                no_shootout_dates = {row["date"] for row in reader if row.get("date")}
            if date_obj.isoformat() in no_shootout_dates:
                return False
        except Exception:
            pass
    return True


def load_config():
    if not CONFIG_PATH.exists():
        return {"mode": "none", "autolaunch_time_mst": "05:45", "last_autolaunch_date": None}
    return json.loads(CONFIG_PATH.read_text())


def save_config(cfg):
    CONFIG_PATH.write_text(json.dumps(cfg, indent=2))


def append_log(status, seeding_basis, players_removed, message="", court_assignments=None, shootout2_shuffle_mode=None):
    entry = {
        "timestamp": datetime.now(MST).strftime("%Y-%m-%d %H:%M:%S MST"),
        "status": status,
        "seeding_basis": seeding_basis,
        "players_removed": players_removed or [],
        "message": message,
        "court_assignments": court_assignments or [],
        "shootout2_shuffle_mode": shootout2_shuffle_mode,
    }
    with LOG_PATH.open("a") as f:
        f.write(json.dumps(entry) + "\n")
    _trim_old_entries()
    return entry


def _trim_old_entries():
    """
    Keep only the last LOG_RETENTION_DAYS days of entries. Reads the whole
    file, drops anything older than the cutoff, rewrites it. Malformed
    lines (shouldn't happen, but defensive) are dropped rather than
    crashing the trim.
    """
    if not LOG_PATH.exists():
        return
    cutoff = datetime.now(MST) - timedelta(days=LOG_RETENTION_DAYS)
    try:
        lines = LOG_PATH.read_text().splitlines()
    except Exception:
        return

    kept = []
    for line in lines:
        if not line.strip():
            continue
        try:
            entry = json.loads(line)
            ts = datetime.strptime(entry["timestamp"], "%Y-%m-%d %H:%M:%S MST").replace(tzinfo=MST)
            if ts >= cutoff:
                kept.append(line)
        except Exception:
            continue  # drop unparseable lines rather than erroring the whole trim

    if len(kept) != len(lines):
        LOG_PATH.write_text("\n".join(kept) + ("\n" if kept else ""))


SKIP_EXIT_CODE = 3  # must match create_shootout_rating_seeded.py
NO_SHEET_EXIT_CODE = 4  # launcher found no sign-up sheet for today (intentional, e.g. a holiday)

# When a launch is skipped for fewer than 8 signups, re-check the sheet every
# SKIP_RECHECK_SECONDS and launch as soon as the 8th signup appears. Stop at
# 6:40 AM MST -- the same cutoff check_no_shootout.py uses to record the day
# as a no-shootout date.
SKIP_RECHECK_SECONDS = 180
SKIP_RECHECK_UNTIL = (6, 40)  # (hour, minute) MST


def run_launch(mode):
    seeding_basis = SEEDING_LABELS[mode]
    script_path = SCRIPT_PATHS.get(mode)
    shuffle_code = load_config().get("shuffle_mode", "2u2b")
    shuffle_label = SHUFFLE_LABELS.get(shuffle_code, shuffle_code)

    if script_path is None:
        append_log("error", seeding_basis, [],
                    message=f"SCRIPT_PATHS['{mode}'] not configured — see TODO in launcher_poller.py",
                    shootout2_shuffle_mode=shuffle_label)
        return False

    try:
        result = subprocess.run(
            ["python3", str(script_path)],
            capture_output=True, text=True, timeout=600,
            cwd=str(Path(script_path).parent),
        )
        players_removed = []
        court_assignments = []
        actual_shuffle_mode = None
        match = re.search(r"LAUNCH_RESULT:\s*(\{.*\})", result.stdout)
        if match:
            try:
                launch_result = json.loads(match.group(1))
                players_removed = launch_result.get("players_removed", [])
                court_assignments = launch_result.get("court_assignments", [])
                actual_shuffle_mode = launch_result.get("shootout2_shuffle_mode")
            except json.JSONDecodeError:
                pass

        # create_shootout_rating_seeded.py (elo_autolaunch) now logs its
        # own results directly -- confirmed 2026-08-25 this closes a real
        # gap where any direct/manual run of that script never got
        # logged at all. Logging here too would double-log every normal
        # poller-triggered run. create_shootout.py (step_percent) does
        # NOT yet have self-logging, so this script still logs for that
        # mode, same as before.
        already_self_logs = (mode == "elo_autolaunch")

        if result.returncode == NO_SHEET_EXIT_CODE:
            return "no_sheet"

        if result.returncode == SKIP_EXIT_CODE:
            # Deliberate skip (fewer than 8 signups): the script already
            # logged it (once per day). Not a failure, not a launch --
            # leave last_autolaunch_date unset and try again next pass.
            return None

        if result.returncode == 0:
            if not already_self_logs:
                append_log("success", seeding_basis, players_removed,
                            court_assignments=court_assignments,
                            shootout2_shuffle_mode=actual_shuffle_mode or shuffle_label)
            return True
        else:
            if not already_self_logs:
                append_log("error", seeding_basis, players_removed, shootout2_shuffle_mode=shuffle_label,
                            message=result.stderr[-500:] if result.stderr else "non-zero exit")
            _LAST_FAILURE_DETAIL["msg"] = (result.stderr[-500:] if result.stderr else "non-zero exit")
            return False
    except Exception as e:
        _LAST_FAILURE_DETAIL["msg"] = str(e)
        append_log("error", seeding_basis, [], message=str(e))
        return False


def write_launch_status(today_str, status="launched"):
    """Publish docs/launch_status.json = {"date": today} once today's launch is done (added
    2026-12-10). A scheduled cloud check reads it from the public site at 3:37 AM MST and sends a
    push notification if today's date is missing. run_all.sh's `git add docs/` publishes it."""
    try:
        path = BASE_DIR.parent / "docs" / "launch_status.json"
        if path.exists():
            try:
                if json.loads(path.read_text()).get("date") == today_str:
                    return
            except Exception:
                pass
        tmp = path.with_suffix(".json.tmp")
        tmp.write_text(json.dumps({"date": today_str, "status": status,
                                   "recorded_at": datetime.now(MST).isoformat()}))
        tmp.replace(path)
    except Exception:
        pass


def record_auto_no_shootout(no_sheet_now=False):
    """The 6:40 AM MST cutoff passed with fewer than 8 signups: run
    check_no_shootout.py right now (instead of waiting for the next 15-minute
    pass) so today is recorded in data/no_shootout_dates.csv with source
    'auto' -- the 'Override 2 Shootouts Assumption' page shows it as an
    automatic entry. check_no_shootout.py re-verifies the signup count itself
    and never overwrites a manual entry."""
    try:
        script = Path(SCRIPT_PATHS["elo_autolaunch"]).parent / "check_no_shootout.py"
        cmd = ["python3", str(script)] + (["--no-sheet-now"] if no_sheet_now else [])
        subprocess.run(cmd, capture_output=True, text=True,
                       timeout=120, cwd=str(script.parent))
    except Exception:
        pass  # run_all.sh's own step 0 will record it on its next pass


def recheck_until_launch(mode, today_str):
    """Called after a skip (fewer than 8 signups). Sleeps, then re-attempts the
    launch every SKIP_RECHECK_SECONDS. Returns True/False for a real launch
    result, or None if it gave up (cutoff reached, day changed, mode changed,
    a launch was recorded elsewhere, or the day became a no-shootout day)."""
    while True:
        # Sleep SKIP_RECHECK_SECONDS, but wake just after the cutoff rather than
        # overshooting it by up to 3 minutes.
        _n = datetime.now(MST)
        _cut = _n.replace(hour=SKIP_RECHECK_UNTIL[0], minute=SKIP_RECHECK_UNTIL[1],
                          second=0, microsecond=0)
        _to_cut = (_cut - _n).total_seconds()
        time.sleep(min(SKIP_RECHECK_SECONDS, max(1, _to_cut + 5)) if _to_cut > -60 else SKIP_RECHECK_SECONDS)
        now = datetime.now(MST)
        if now.date().isoformat() != today_str:
            return None
        if (now.hour, now.minute) >= SKIP_RECHECK_UNTIL:
            record_auto_no_shootout()
            return None
        cfg = load_config()
        if cfg.get("mode") != mode:
            return None
        if cfg.get("last_autolaunch_date") == today_str:
            return None
        if not is_eligible_play_date(now.date()):
            return None
        result = run_launch(mode)
        if result == "no_sheet":
            record_auto_no_shootout(no_sheet_now=True)
            return None  # recorded (or declined); main re-evaluates on the next pass
        if result is None:
            continue
        return result


def main():
    cfg = load_config()
    mode = cfg.get("mode")
    if mode not in ("step_percent", "elo_autolaunch"):
        return

    now = datetime.now(MST)
    today_str = now.date().isoformat()

    if not is_eligible_play_date(now.date()):
        if now.weekday() < 5:
            # A weekday on the recorded no-shootout list: publish that, so the
            # 3:37 AM MST cloud check reports "no shootout today" instead of a
            # false "launch not recorded" warning.
            write_launch_status(today_str, "no_shootout")
        return  # weekend or a logged no-shootout date -- nothing to do today

    if cfg.get("last_autolaunch_date") == today_str:
        write_launch_status(today_str)
        return  # already launched today

    target_str = cfg.get("autolaunch_time_mst", "05:45")
    target_h, target_m = (int(x) for x in target_str.split(":"))
    target_dt = now.replace(hour=target_h, minute=target_m, second=0, microsecond=0)

    # Guard against firing immediately on a fresh launchd load (or right after
    # hitting Save) just because today's target time already passed earlier
    # today. Only auto-fire "late" if the config was actually in place before
    # the target time -- otherwise wait for tomorrow's natural crossing.
    updated_at_str = cfg.get("updated_at")
    if updated_at_str:
        try:
            updated_at = datetime.fromisoformat(updated_at_str)
            if updated_at.tzinfo is None:
                updated_at = updated_at.replace(tzinfo=MST)
            updated_at_mst = updated_at.astimezone(MST)
            if updated_at_mst.date() == now.date() and updated_at_mst > target_dt:
                return  # enabled/saved after today's target already passed
        except Exception:
            pass

    if now >= target_dt:
        size_before = LOG_PATH.stat().st_size if LOG_PATH.exists() else 0
        succeeded = run_launch(mode)
        if succeeded == "no_sheet":
            # The launcher found no sign-up sheet for today. On a weekday that is
            # intentional (e.g. a holiday), so record an auto no-shootout date now
            # rather than re-checking from 3:00 to 6:40 AM MST. check_no_shootout.py
            # corroborates (signup monitor alive, no snapshot for today, nothing
            # launched yet); if it declines, fall back to the normal 3-minute re-check.
            record_auto_no_shootout(no_sheet_now=True)
            if not is_eligible_play_date(now.date()):
                write_launch_status(today_str, "no_shootout")
                return
            succeeded = None
        if succeeded is None:
            # Fewer than 8 signups -- skipped on purpose. Keep re-checking every
            # 3 minutes (until 6:40 AM MST) and launch once 8 have signed up.
            succeeded = recheck_until_launch(mode, today_str)
            if succeeded is None:
                return
        if not succeeded and mode == "elo_autolaunch":
            size_after = LOG_PATH.stat().st_size if LOG_PATH.exists() else 0
            if size_after == size_before:
                # The launch script failed without logging anything itself.
                append_log("error", SEEDING_LABELS[mode], [],
                           message="launch script failed before logging: "
                                   + (_LAST_FAILURE_DETAIL["msg"] or "no error output"))
        if succeeded:
            cfg["last_autolaunch_date"] = today_str
            save_config(cfg)
            write_launch_status(today_str)


if __name__ == "__main__":
    main()
