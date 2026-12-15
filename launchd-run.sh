#!/bin/bash
# launchd wrapper (macOS): runs keepalive.sh, appends its output to state/launchd.log
# and shows a macOS notification (best effort) when a run reports a problem.
# The token comes from SUPABASE_ACCESS_TOKEN or, if unset, from the keychain:
#   security add-generic-password -s supabase-keepalive -a "$USER" -w
# Take it out of the environment before any subprocess starts.
TOKEN="${SUPABASE_ACCESS_TOKEN:-}"
export -n TOKEN
unset SUPABASE_ACCESS_TOKEN
umask 077
D="$(cd "$(dirname "$0")" && pwd)"
STATE_DIR="${SUPABASE_KEEPALIVE_STATE_DIR:-$D/state}"
LOG="$STATE_DIR/launchd.log"
notify() {
  /usr/bin/osascript -e "display notification \"$(printf '%s' "$1" | tr -d '"\134')\" with title \"Supabase keepalive\" sound name \"Basso\"" >/dev/null 2>&1 \
    || echo "notification failed" >&2
}
mkdir -p "$STATE_DIR" || { notify "cannot create $STATE_DIR"; exit 2; }
[ -n "$TOKEN" ] || TOKEN="$(security find-generic-password -s supabase-keepalive -a "$USER" -w 2>/dev/null)"

OUT="$(SUPABASE_ACCESS_TOKEN="$TOKEN" "$D/keepalive.sh" 2>&1)"; RC=$?
unset TOKEN
printf '%s\n' "$OUT" >> "$LOG" || { [ $RC -ne 0 ] || RC=1; OUT="cannot write $LOG"; }
python3 "$D/cleanup.py" "$LOG"

if [ $RC -ne 0 ]; then
  MSG="$(printf '%s' "$OUT" | grep -E 'PAUSED|FAILED|CRITICAL|FATAL|RESULT|cannot' | head -3 | tr '\n' ' ')"
  notify "exit $RC: ${MSG:-see launchd.log}"
fi
exit $RC
