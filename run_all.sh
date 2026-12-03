#!/bin/bash
set -e

# --- Overlap guard -----------------------------------------------------
# mkdir is atomic on POSIX filesystems, so this is safe against two cron
# invocations racing each other -- unlike flock, which isn't reliably
# available on macOS by default. Self-heals if a prior run crashed and
# left a stale lock behind (checks whether the recorded PID is still
# alive before deciding to steal the lock).
LOCKDIR="/tmp/sam_pickleball_run_all.lockdir"
LOCKPID="$LOCKDIR/pid"

acquire_lock() {
  mkdir "$LOCKDIR"
  echo $$ > "$LOCKPID"
  trap 'rm -rf "$LOCKDIR"' EXIT
}

if ! mkdir "$LOCKDIR" 2>/dev/null; then
  if [ -f "$LOCKPID" ] && kill -0 "$(cat "$LOCKPID")" 2>/dev/null; then
    echo "Another run_all.sh (PID $(cat "$LOCKPID")) is already running -- exiting."
    python3 - "$(cd "$(dirname "$0")" && pwd)/launcher/cycle_log.jsonl" "$(cat "$LOCKPID")" <<'PY' >/dev/null 2>&1 || true
import json, sys
from datetime import datetime
from zoneinfo import ZoneInfo
ts = datetime.now(ZoneInfo("America/Phoenix")).strftime("%Y-%m-%d %H:%M:%S MST")
with open(sys.argv[1], "a") as f:
    f.write(json.dumps({"run_id": "busy-" + ts.replace(" ", "T").replace(":", ""), "event": "end",
                        "timestamp": ts, "status": "busy", "exit_code": 0, "duration_s": 0,
                        "blocked_by_pid": sys.argv[2]}) + "\n")
PY
    exit 0
  fi
  echo "Stale lock found -- removing and continuing."
  rm -rf "$LOCKDIR"
  acquire_lock
else
  echo $$ > "$LOCKPID"
  trap 'rm -rf "$LOCKDIR"' EXIT
fi
# -------------------------------------------------------------------------

# --- Stale git index.lock guard ------------------------------------------
# A crashed git process (this repo's own commit steps below, or an
# interrupted manual command) can leave .git/index.lock behind, which
# silently blocks EVERY future git operation -- confirmed real incident
# 2026-09-21: blocked 5.5+ hours of scheduled runs with no visible
# failure until someone noticed the published site showing stale data.
# Only removed if no other git process for this repo is actually running
# right now (checked via lsof on the lock file itself, not just a
# process-name match, since "git" alone is too broad a pgrep pattern).
GIT_LOCK=".git/index.lock"
if [ -f "$GIT_LOCK" ]; then
  if ! lsof "$GIT_LOCK" >/dev/null 2>&1; then
    echo "⚠ Found stale $GIT_LOCK with nothing holding it open -- removing."
    rm -f "$GIT_LOCK"
  else
    echo "⚠ Found $GIT_LOCK and something has it open -- leaving it alone and exiting."
    exit 1
  fi
fi
# -------------------------------------------------------------------------

echo ""
echo "=== Pickleball full update started ==="

# --- Cycle log (feeds the admin panel's "Cycle Log" card) ------------------
# "start" / "progress" / "end" records joined by CYCLE_RUN_ID. A start with no
# end means the pass was killed mid-run (e.g. the Mac went to sleep). Records
# whether a scrape was attempted, the target date and how many shootouts it
# expected (2 normally, 1 on a day marked single-shootout), how many it found,
# the outcome, the actual error on failures, and every step that ran or was
# skipped with its duration (cycle_step / cycle_note). Logging can never fail
# the cycle itself: every write is best-effort.
CYCLE_LOG_FILE="$(cd "$(dirname "$0")" && pwd)/launcher/cycle_log.jsonl"
CYCLE_RUN_ID="$(date +%Y%m%d%H%M%S)-$$"
CYCLE_START_EPOCH=$(date +%s)
CYCLE_CTX_FILE="/tmp/sam_cycle_ctx_${CYCLE_RUN_ID}.json"
CYCLE_STEPS_FILE="/tmp/sam_cycle_steps_${CYCLE_RUN_ID}.tsv"
export CYCLE_CTX_FILE
CYCLE_STEP="starting"
CYCLE_ATTEMPTED=""
CYCLE_WINDOW=""
CYCLE_RESULT="unknown"
CYCLE_FOUND=""
CYCLE_ROWS=""
CYCLE_ERROR=""
CYCLE_SCRAPE="unknown"
CYCLE_PUBLISH="unknown"

# cycle_step "title" ["skipped: why"]  -- starts a step (ends the previous one)
cycle_step() {
  CYCLE_STEP="$1"
  printf 'S\t%s\t%s\t%s\n' "$(date +%s)" "${1//$'\t'/ }" "${2//$'\t'/ }" >> "$CYCLE_STEPS_FILE" 2>/dev/null || true
}
# cycle_note "text"  -- attaches a note to the current step
cycle_note() {
  printf 'N\t%s\n' "${1//$'\t'/ }" >> "$CYCLE_STEPS_FILE" 2>/dev/null || true
}

cycle_log_event() {
  CYCLE_EVENT="$1" CYCLE_EXIT="${2:-}" CYCLE_LOG_FILE="$CYCLE_LOG_FILE" \
  CYCLE_RUN_ID="$CYCLE_RUN_ID" CYCLE_START_EPOCH="$CYCLE_START_EPOCH" \
  CYCLE_CTX_FILE="$CYCLE_CTX_FILE" CYCLE_STEPS_FILE="$CYCLE_STEPS_FILE" CYCLE_STEP="$CYCLE_STEP" \
  CYCLE_ATTEMPTED="$CYCLE_ATTEMPTED" CYCLE_WINDOW="$CYCLE_WINDOW" \
  CYCLE_RESULT="$CYCLE_RESULT" CYCLE_FOUND="$CYCLE_FOUND" CYCLE_ROWS="$CYCLE_ROWS" \
  CYCLE_ERROR="$CYCLE_ERROR" CYCLE_SCRAPE="$CYCLE_SCRAPE" CYCLE_PUBLISH="$CYCLE_PUBLISH" \
  python3 - <<'PY' >/dev/null 2>&1 || true
import json, os, time
from datetime import datetime
from zoneinfo import ZoneInfo
E = os.environ.get
now = datetime.now(ZoneInfo("America/Phoenix"))
ev = E("CYCLE_EVENT")
rec = {"run_id": E("CYCLE_RUN_ID"), "event": ev,
       "timestamp": now.strftime("%Y-%m-%d %H:%M:%S MST")}

def toint(x):
    try:
        return int(x)
    except (TypeError, ValueError):
        return None

def iso(d):
    try:
        return datetime.strptime(d, "%m%d%y").strftime("%Y-%m-%d")
    except ValueError:
        return None

def classify(msg):
    m = msg.lower()
    if any(k in m for k in ("err_internet_disconnected", "err_name_not_resolved", "err_network_changed",
                            "err_connection", "err_address_unreachable", "err_timed_out",
                            "enotfound", "econnreset", "etimedout", "net::err")):
        return "Network problem \u2014 Mac offline, asleep, or Den unreachable"
    if "auto-login failed" in m or "credentials" in m or "not logged in" in m:
        return "Den login failed \u2014 session expired and auto-login did not work"
    if "timeout" in m or "timed out" in m:
        return "Timed out waiting for a Den page to load"
    if "browser" in m and ("closed" in m or "crash" in m):
        return "Browser crashed or was closed mid-scrape"
    return "Unexpected scraper error"

if ev != "start":
    ctx = {}
    try:
        with open(E("CYCLE_CTX_FILE", "")) as f:
            ctx = json.load(f)
    except Exception:
        pass
    code = toint(E("CYCLE_EXIT")) or 0
    attempted = {"yes": True, "no": False}.get(E("CYCLE_ATTEMPTED", ""))
    window = None
    w = E("CYCLE_WINDOW", "")
    if "-" in w:
        a, b = (iso(x) for x in w.split("-", 1))
        if a and b:
            window = a if a == b else f"{a} to {b}"
    required, expected = ctx.get("required_date"), ctx.get("expected")
    present = ctx.get("in_history")
    reason = None
    if required and present is not None and expected:
        if attempted is False:
            reason = (f"History already complete for {required} ({len(present)} of {expected} "
                      f"shootouts); newest data {ctx.get('latest_date')}")
        elif attempted:
            reason = (f"History has {len(present)} of {expected} shootouts for {required}, "
                      f"so it scraped {window or 'the latest window'}")
    err = E("CYCLE_ERROR", "")
    steps = []
    try:
        rows = []
        with open(E("CYCLE_STEPS_FILE", "")) as f:
            for line in f:
                parts = line.rstrip("\n").split("\t")
                if parts[0] == "S" and len(parts) >= 3:
                    rows.append({"t": int(parts[1]), "step": parts[2], "note": parts[3] if len(parts) > 3 else ""})
                elif parts[0] == "N" and rows and len(parts) >= 2:
                    rows[-1]["note"] = (rows[-1]["note"] + "; " if rows[-1]["note"] else "") + parts[1]
        nowt = int(time.time())
        for i, r in enumerate(rows):
            t_end = rows[i + 1]["t"] if i + 1 < len(rows) else nowt
            skipped = r["note"].startswith("skipped")
            status = "skipped" if skipped else "ran"
            if i == len(rows) - 1 and not skipped:
                if ev == "end" and code != 0:
                    status = "failed"
                elif ev == "progress":
                    status = "running"
            steps.append({"step": r["step"], "status": status,
                          "duration_s": max(0, t_end - r["t"]), "note": r["note"] or None})
    except Exception:
        pass
    rec.update({
        "attempted": attempted, "window": window, "target_date": required, "expected": expected,
        "in_history": len(present) if present is not None else None,
        "found": toint(E("CYCLE_FOUND")), "rows": toint(E("CYCLE_ROWS")),
        "result": E("CYCLE_RESULT", "unknown"), "reason": reason,
        "error": err or None, "error_kind": classify(err) if err else None,
        "step": E("CYCLE_STEP"), "scrape": E("CYCLE_SCRAPE"), "publish": E("CYCLE_PUBLISH"),
        "steps": steps or None,
    })
    if ev == "end":
        rec["exit_code"] = code
        rec["status"] = "completed" if code == 0 else "failed"
        rec["duration_s"] = int(time.time()) - int(E("CYCLE_START_EPOCH"))
with open(E("CYCLE_LOG_FILE"), "a") as f:
    f.write(json.dumps(rec) + "\n")
PY
}

cycle_finish() {
  local code=$?
  cycle_log_event end "$code"
  rm -rf "$LOCKDIR" "$CYCLE_CTX_FILE" "$CYCLE_STEPS_FILE"
}
trap cycle_finish EXIT
cycle_log_event start
# -------------------------------------------------------------------------

MASTER_FILE="data/master_history_raw.csv"
LATEST_FILE="data/latest_scrape.csv"
STATE_FILE="data/.last_successful_rebuild_hash"
FINAL_OUTPUT="output/pickleball_model_latest.xlsx"
TEMP_OUTPUT="output/pickleball_model_latest_tmp.xlsx"
NO_SHOOTOUT_LOG="data/no_shootout_dates.csv"

echo ""
echo "0. Checking today's signup count (minimum 8 players required for a shootout)..."
cycle_step "0. Checking today's signup count (minimum 8 players required for a shootout)"
set +e
CHECK_OUT=$(cd assignments && python3 check_no_shootout.py 2>&1)
CHECK_EXIT=$?
set -e
echo "$CHECK_OUT"
cycle_note "$(printf '%s\n' "$CHECK_OUT" | grep -a -E '^(Current signup count|Result:)' | sed -E 's/^Current signup count for [0-9-]+: //' | tr '\n' ' ' | cut -c1-220)"
if [ $CHECK_EXIT -ne 0 ]; then exit $CHECK_EXIT; fi

# Hash master history before any scrape/merge attempt. Steps 3-5c (summary
# workbook, rating engine, session viewer, storybook, leaderboard) are gated
# on this actually changing -- previously they ran unconditionally every
# time run_all.sh executed, even when the scrape found nothing and merge
# was skipped. The old guard ("single day AND fewer than 2 shootouts found")
# also missed the case where a stale multi-day window (e.g. spanning a
# weekend with no shootouts) legitimately found zero results but wasn't a
# literal single-day window, so it fell through and ran the full rebuild
# for no reason.
HASH_BEFORE=$(shasum -a 256 "$MASTER_FILE" | awk '{print $1}')

START_DATE=$(python3 - <<'PY'
import pandas as pd
from pathlib import Path

df = pd.read_csv(Path("data/master_history_raw.csv"))
dates = pd.to_datetime(df["posted"], errors="coerce").dropna()

if dates.empty:
    raise SystemExit("Could not find any valid posted dates in master history.")

latest_date = dates.max().normalize()
latest_date_d = latest_date.date()

partial_shootout_dates = set()
partial_path = Path("data/partial_shootout_dates.csv")
if partial_path.exists():
    psd = pd.read_csv(partial_path)
    partial_shootout_dates = set(pd.to_datetime(psd["date"], errors="coerce").dt.date.dropna())

# Only advance past the latest date if it's actually complete (both
# shootouts present, or explicitly logged as a genuine single-shootout
# day) -- otherwise re-scrape that same date to catch what's missing.
# Fixes a real bug (2026-09-14): always advancing to latest+1 regardless
# of completeness produced an inverted START_DATE > END_DATE window
# whenever today's own data was already partially present, which the
# scraper silently reported as "0 shootouts found" every single cycle.
if latest_date_d in partial_shootout_dates:
    latest_is_complete = True
else:
    day_mask = dates.dt.date == latest_date_d
    shootouts_present = {int(x) for x in df.loc[day_mask, "shootout"].dropna().unique()}
    latest_is_complete = {1, 2}.issubset(shootouts_present)

start = (latest_date + pd.Timedelta(days=1)) if latest_is_complete else latest_date
print(start.strftime("%m%d%y"))
PY
)

END_DATE=$(TZ=America/Phoenix date +"%m%d%y")

SHOULD_SKIP_SCRAPE=$(python3 - <<'PY'
import pandas as pd
from pathlib import Path
from datetime import datetime, timedelta, time
from zoneinfo import ZoneInfo

df = pd.read_csv(Path("data/master_history_raw.csv"))
dates = pd.to_datetime(df["posted"], errors="coerce").dropna()
latest_date = dates.max().date()

partial_shootout_dates = set()
partial_path = Path("data/partial_shootout_dates.csv")
if partial_path.exists():
    psd = pd.read_csv(partial_path)
    partial_shootout_dates = set(pd.to_datetime(psd["date"], errors="coerce").dt.date.dropna())

def required_date_is_complete(d):
    """A date only counts as caught-up if both shootouts are present,
    unless it's explicitly logged as a genuine single-shootout day."""
    if d in partial_shootout_dates:
        return True
    day_mask = dates.dt.date == d
    shootouts_present = {int(x) for x in df.loc[day_mask, "shootout"].dropna().unique()}
    return {1, 2}.issubset(shootouts_present)

no_shootout_dates = set()
no_shootout_path = Path("data/no_shootout_dates.csv")
if no_shootout_path.exists():
    nsd = pd.read_csv(no_shootout_path)
    no_shootout_dates = set(pd.to_datetime(nsd["date"], errors="coerce").dt.date.dropna())

now_mtn  = datetime.now(ZoneInfo("America/Phoenix"))
today    = now_mtn.date()
CUTOFF   = time(7, 50)

if today.weekday() < 5:                        # weekday
    if now_mtn.time() >= CUTOFF:
        required_date = today                  # session data should be available by 8:15 AM MT
    else:
        required_date = today - timedelta(days=1)
        while required_date.weekday() >= 5 or required_date in no_shootout_dates:
            required_date -= timedelta(days=1)
else:                                          # weekend — use prior Friday
    required_date = today - timedelta(days=1)
    while required_date.weekday() >= 5 or required_date in no_shootout_dates:
        required_date -= timedelta(days=1)

# If today itself is a logged no-shootout date, there's nothing to wait for
# today either -- fall straight back to the prior real play date.
if today in no_shootout_dates:
    required_date = today - timedelta(days=1)
    while required_date.weekday() >= 5 or required_date in no_shootout_dates:
        required_date -= timedelta(days=1)

# A date only counts as "caught up" if it's strictly past the required
# date, or if it IS the required date AND that date's own data is
# actually complete (both shootouts present, or explicitly logged as a
# genuine single-shootout day). Fixes a real bug (2026-09-04): checking
# date presence alone let a partial day (only 1 of 2 shootouts scraped)
# permanently block every later cycle that day from re-checking, even
# though the missing shootout was sitting on Den's site all along.
# --- cycle log context (best-effort; never affects the decision) ---
try:
    import json, os
    _present = sorted({int(x) for x in df.loc[dates.dt.date == required_date, "shootout"].dropna().unique()})
    with open(os.environ["CYCLE_CTX_FILE"], "w") as _f:
        json.dump({"latest_date": str(latest_date), "required_date": str(required_date),
                   "expected": 1 if required_date in partial_shootout_dates else 2,
                   "in_history": _present}, _f)
except Exception:
    pass
# ---------------------------------------------------------------------
if latest_date > required_date:
    print("YES")
elif latest_date == required_date and required_date_is_complete(required_date):
    print("YES")
else:
    print("NO")
PY
)

if [ "$SHOULD_SKIP_SCRAPE" = "YES" ]; then
  echo ""
  echo "1. Skipping scrape and merge."
  CYCLE_SCRAPE="skipped (history current)"
  cycle_step "1. Scrape Den" "skipped: history already complete"
  CYCLE_ATTEMPTED="no"
  CYCLE_RESULT="skipped"
  echo "Master history is already current through the most recent possible play date."
else
  echo ""
  echo "1. Scraping latest shootout data..."
  cycle_step "1. Scraping latest shootout data"
  CYCLE_ATTEMPTED="yes"
  echo "Date window: $START_DATE through $END_DATE"
  CYCLE_WINDOW="$START_DATE-$END_DATE"
  cycle_log_event progress
  echo "Update rule: scrape only when master history is behind the most recent possible play date."

  set +e
  SCRAPE_OUTPUT=$(node scraper/scrape.js --start "$START_DATE" --end "$END_DATE" --output "$LATEST_FILE" 2>&1)
  SCRAPE_EXIT=$?
  set -e
  echo "$SCRAPE_OUTPUT"
  if [ $SCRAPE_EXIT -ne 0 ]; then
    CYCLE_RESULT="scrape_failed"
    CYCLE_ERROR="$(printf '%s\n' "$SCRAPE_OUTPUT" | grep -a 'Script failed' | tail -1 | cut -c1-400)"
    if [ -z "$CYCLE_ERROR" ]; then
      CYCLE_ERROR="exit code $SCRAPE_EXIT: $(printf '%s\n' "$SCRAPE_OUTPUT" | tail -3 | tr '\n' ' ' | cut -c1-300)"
    fi
    echo "⚠ Scraper exited with code $SCRAPE_EXIT — see output above for the actual error."
    exit $SCRAPE_EXIT
  fi

  SHOOTOUT_COUNT=$(echo "$SCRAPE_OUTPUT" | grep -o "Collected [0-9]* shootout" | grep -o "[0-9]*" || echo "0")
  CYCLE_FOUND="${SHOOTOUT_COUNT:-0}"
  CYCLE_ROWS="$(printf '%s\n' "$SCRAPE_OUTPUT" | grep -ao 'Wrote [0-9]* rows' | grep -o '[0-9]*' | head -1 || true)"
  cycle_note "found ${CYCLE_FOUND:-0} shootout(s), ${CYCLE_ROWS:-0} rows"

  # No automatic "give up and accept a partial day" logic. Recording a
  # date as no-shootout or single-shootout is always Bill's own manual
  # call (weather, etc.), made via the admin panel's Record a Date
  # feature -- never inferred automatically from a shootout count and
  # time of day. Removed 2026-09-14 after that automatic inference
  # never actually fired the day it mattered (see START_DATE fix above
  # for why) -- simpler and safer to just keep retrying every cycle
  # until either the data appears or Bill records the date manually.
  # Newest-day guard (added 2026-12-03): the wait-for-both check used to apply only when
  # START_DATE = END_DATE. On 12-03 the window was 12-02..12-03 (12-02 had no shootout), so a
  # lone shootout 1 (shootout 2 not yet "Completed" in Den) was merged and published.
  # Now: if the newest date in the scrape has fewer than the expected shootouts, hold.
  NEWEST_DAY_INFO=$(LATEST_FILE="$LATEST_FILE" python3 - <<'PY'
import os
import pandas as pd
from pathlib import Path
try:
    df = pd.read_csv(os.environ["LATEST_FILE"])
    d = pd.to_datetime(df["posted"], errors="coerce")
    df = df.assign(_d=d.dt.date).dropna(subset=["_d"])
    newest = df["_d"].max()
    n = df.loc[df["_d"] == newest, "shootout"].dropna().astype(int).nunique()
    partial = set()
    pp = Path("data/partial_shootout_dates.csv")
    if pp.exists():
        partial = set(pd.to_datetime(pd.read_csv(pp)["date"], errors="coerce").dt.date.dropna())
    expected = 1 if newest in partial else 2
    print(("YES" if n < expected else "NO"), n, expected, newest)
except Exception:
    print("NO 0 2 unknown")
PY
)
  NEWEST_DAY_INCOMPLETE=$(echo "$NEWEST_DAY_INFO" | awk '{print $1}')
  NEWEST_DAY_COUNT=$(echo "$NEWEST_DAY_INFO" | awk '{print $2}')
  NEWEST_DAY_DATE=$(echo "$NEWEST_DAY_INFO" | awk '{print $4}')
  echo ""
  if [ "${SHOOTOUT_COUNT:-0}" -eq 0 ]; then
    echo "2. Skipping merge — no shootouts found in $START_DATE through $END_DATE."
    CYCLE_SCRAPE="no results posted yet"
    CYCLE_RESULT="no_results"
    cycle_step "2. Merge into history" "skipped: no results posted yet"
    cycle_log_event progress
    echo "   Nothing new to merge; master history stays as-is. Will retry on next"
    echo "   scheduled run. If today was cancelled or ran as a single shootout,"
    echo "   record it via the admin panel's Record a Date feature."
  elif [ "$NEWEST_DAY_INCOMPLETE" = "YES" ]; then
    echo "2. Skipping merge — only ${NEWEST_DAY_COUNT:-0} shootout(s) found for ${NEWEST_DAY_DATE} (need the full set)."
    CYCLE_SCRAPE="partial results, waiting"
    CYCLE_RESULT="partial"
    cycle_step "2. Merge into history" "skipped: only ${NEWEST_DAY_COUNT:-0} shootout(s) posted for ${NEWEST_DAY_DATE}"
    cycle_log_event progress
    echo "   Results may not be fully posted yet. Will retry on next scheduled run."
    echo "   If today ran as a genuine single-shootout day, record it via the"
    echo "   admin panel's Record a Date feature."
  else
    echo "2. Cleaning/deduping master history..."
    cycle_step "2. Cleaning/deduping master history"
    CYCLE_SCRAPE="merged new results"
    CYCLE_RESULT="merged"
    cycle_log_event progress
    python3 scraper/merge_csv.py
  fi
fi

HASH_AFTER=$(shasum -a 256 "$MASTER_FILE" | awk '{print $1}')

# Compare against the hash recorded the last time the rebuild block
# below actually COMPLETED successfully -- not just this run's own
# before/after snapshot (see STATE_FILE comment above for why).
LAST_SUCCESSFUL_HASH=""
if [ -f "$STATE_FILE" ]; then
  LAST_SUCCESSFUL_HASH=$(cat "$STATE_FILE")
fi

if [ "$HASH_AFTER" = "$LAST_SUCCESSFUL_HASH" ]; then
  DATA_CHANGED="NO"
else
  DATA_CHANGED="YES"
fi

if [ "$DATA_CHANGED" = "NO" ]; then
  echo ""
  cycle_step "4-5c3. Rebuild ratings and pages" "skipped: history unchanged"
  echo "4-5c3. Status quo -- master history unchanged, skipping rating engine,"
  echo "      session viewer, storybook, leaderboard, and Ratings Change page rebuild."
else
  echo ""
  # Step 3 (2026 summary workbook: engine/build_2026_summaries.py) retired 2026-10-26.
  # Nothing read output/pickleball_2026_summary_report.xlsx (not published, not copied,
  # no other script uses it). The script is kept in engine/ in case it is wanted again.

  echo ""
  echo "4. Running rating engine..."
  cycle_step "4. Running rating engine"
  rm -f "$TEMP_OUTPUT"

  python3 engine/pickleball_engine_v2.py \
    --input "$MASTER_FILE" \
    --output "$TEMP_OUTPUT"

  mv "$TEMP_OUTPUT" "$FINAL_OUTPUT"

  # Sync model inputs to the monitor runtime so the launchd agent can refresh
  # court assignments headlessly (it cannot read ~/Documents)
  PBM="$HOME/Library/Application Support/PBMonitor"
  if [ -d "$PBM" ]; then
    cp "$FINAL_OUTPUT" "$PBM/pickleball_model_latest.xlsx"
    cp "$MASTER_FILE" "$PBM/master_history_raw.csv"
    echo "Synced model workbook + history to monitor runtime."
  fi

  echo ""
  echo "5. Building session viewer..."
  cycle_step "5. Building session viewer"
  python3 engine/build_session_viewer.py

  echo ""
  echo "5a2. Building player history..."
  cycle_step "5a2. Building player history"
  python3 engine/build_player_history.py

  echo ""
  echo "5b. Building storybook..."
  cycle_step "5b. Building storybook"
  python3 engine/build_storybook.py

  echo ""
  echo "5c. Building slim leaderboard..."
  cycle_step "5c. Building slim leaderboard"
  python3 engine/build_leaderboard_html.py

  echo ""
  echo "5c1. Building Bear Count..."
  cycle_step "5c1. Building Bear Count"
  python3 engine/build_bear_count.py

  echo ""
  echo "5c3. Updating Format Change Tracker data..."
  cycle_step "5c3. Updating Format Change Tracker data"
  python3 compute_format_tracker_data.py

  echo ""
  echo "5c2. Building Ratings Change page..."
  cycle_step "5c2. Building Ratings Change page"
  python3 engine/build_compare_ratings_html.py

  echo ""
  echo "5c4. Building History File Adjustments page..."
  cycle_step "5c4. Building History File Adjustments page"
  python3 engine/build_history_adjustments.py

  # Only record success now that every rebuild step above has
  # actually completed -- if any step above failed, the script
  # would have already exited (set -e) before reaching this line,
  # so STATE_FILE never gets the stale/incomplete hash.
  echo "$HASH_AFTER" > "$STATE_FILE"
fi

echo ""
echo "5d. Refreshing court assignment snapshots..."
cycle_step "5d. Refreshing court assignment snapshots"
(cd assignments && python3 refresh_assignments.py)

echo ""
echo "5e. Building court assignments viewer..."
cycle_step "5e. Building court assignments viewer"
(cd assignments && python3 generate_assignments_viewer.py)

echo ""
echo "6. Updating docs/ for GitHub Pages..."
cycle_step "6. Updating docs/ for GitHub Pages"
mkdir -p docs
cp output/session_viewer.html docs/
cp output/player_history.html docs/
cp output/leaderboard.html docs/
cp output/data_status.json docs/
cp output/compare_ratings.html docs/
cp output/bear_count.html docs/
cp output/history_adjustments.html docs/
cp assignments/output/court_assignments_viewer.html docs/court_assignments.html
# storybook.html intentionally excluded from docs/ sync while still in development

echo ""
echo "7. Committing and pushing docs/ to GitHub Pages..."
cycle_step "7. Committing and pushing docs/ to GitHub Pages"
if [ -n "$(git status --porcelain docs/)" ]; then
  git add docs/
  git commit -m "Auto-update GitHub Pages docs ($(TZ=America/Phoenix date '+%Y-%m-%d %H:%M') MST)"
  if git push origin main; then
    echo "Pushed docs/ updates to GitHub."
    CYCLE_PUBLISH="pushed to GitHub"
  else
    echo "⚠ git push failed — docs/ changes committed locally but NOT pushed. Manual attention needed."
    CYCLE_PUBLISH="push FAILED"
  fi
else
  echo "No changes in docs/ — skipping commit."
  CYCLE_PUBLISH="no changes"
fi

echo ""
echo "=== Done ==="
echo "Outputs are in: output/"
echo "Main ratings workbook: $FINAL_OUTPUT"
echo "GitHub Pages files updated in: docs/"
