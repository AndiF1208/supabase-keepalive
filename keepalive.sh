#!/usr/bin/env bash
# supabase-keepalive: keeps free-tier Supabase projects from being paused.
#
# Discovers every project the access token can see (or only SUPABASE_PROJECT_REFS),
# requests a restore for paused projects and sends one real PostgREST read per
# active project. Management API calls and /auth/v1/health do not count as project
# activity; a read of a real table under https://<ref>.supabase.co/rest/v1/ does.
#
# Environment:
#   SUPABASE_ACCESS_TOKEN        personal access token (required)
#   SUPABASE_PROJECT_REFS        optional, comma- or space-separated project refs
#   SUPABASE_KEEPALIVE_STATE_DIR optional, default: ./state next to this script
#
# Exit 0 = no problems, 1 = at least one problem, 2 = setup error.
set -uo pipefail
# Take the token out of the environment before any subprocess starts.
TOKEN="${SUPABASE_ACCESS_TOKEN:-}"
export -n TOKEN
unset SUPABASE_ACCESS_TOKEN

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE_DIR="${SUPABASE_KEEPALIVE_STATE_DIR:-$DIR/state}"
REPORT="$STATE_DIR/last-run.txt"
JSONL="$STATE_DIR/history.jsonl"
API="https://api.supabase.com"
TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

umask 077
fatal() { echo "FATAL: $1" >&2; exit 2; }
for tool in curl jq python3; do
  command -v "$tool" >/dev/null || fatal "$tool not found"
done
[[ -n "$TOKEN" ]] || fatal "SUPABASE_ACCESS_TOKEN is not set"
[[ "$TOKEN" != *[$'"\\\n\r']* ]] || fatal "SUPABASE_ACCESS_TOKEN contains invalid characters"

REFS=()
if [[ -n "${SUPABASE_PROJECT_REFS+set}" ]]; then
  read -r -a REFS <<< "${SUPABASE_PROJECT_REFS//,/ }"
  [[ ${#REFS[@]} -gt 0 ]] || fatal "SUPABASE_PROJECT_REFS is set but lists no project ref"
fi

mkdir -p "$STATE_DIR" || fatal "cannot create $STATE_DIR"
TMP="$(mktemp -d)" || fatal "cannot create a temporary directory"
trap 'rm -rf "$TMP"; python3 "$DIR/cleanup.py" "$JSONL" || true' EXIT
BODY="$TMP/body"

# Secrets travel in a curl config read from stdin, never in the argument list.
# -q ignores ~/.curlrc; redirects are not followed; a transport error yields 000.
request() { # request HEADER_LINES CURL_ARGS... -> HTTP code, body in $BODY
  local headers="$1" code; shift
  rm -f "$BODY"
  code="$(printf '%s' "$headers" | curl -q -sS -g -m 45 --proto =https -K - -o "$BODY" -w '%{http_code}' "$@" 2>/dev/null)" || { code=000; rm -f "$BODY"; }
  printf '%s' "$code"
}
api() { # api METHOD PATH [curl args...]
  local m="$1" p="$2"; shift 2
  request "header = \"Authorization: Bearer $TOKEN\"
header = \"Content-Type: application/json\"
" -X "$m" "$API$p" "$@"
}
sql() { # sql REF QUERY
  api POST "/v1/projects/$1/database/query" --data-binary "$(jq -n --arg q "$2" '{query:$q}')"
}
key() { # key JQ_FILTER -> first non-empty api_key matching the filter in $BODY
  jq -r "[.[]|select($1)|.api_key|select(type==\"string\" and length>0)][0] // empty" "$BODY" 2>/dev/null
}

HTTP="$(api GET /v1/projects)"
if [[ "$HTTP" != "200" ]] || ! PROJECTS="$(jq -r 'if type=="array" then (.[] | [(.ref // ""), (.status // ""), (.name // "")] | map(tostring) | join("\u001f")) else error("not an array") end' "$BODY" 2>/dev/null)"; then
  printf '%s  FATAL: GET /v1/projects returned HTTP %s or invalid JSON\n' "$TS" "$HTTP" | tee "$REPORT"
  exit 1
fi
# Every requested ref must exist before anything is restored.
for r in ${REFS[@]+"${REFS[@]}"}; do
  if [[ ! "$r" =~ ^[a-z0-9]+$ ]] || ! grep -q "^$r"$'\x1f' <<< "$PROJECTS"; then
    printf '%s  FATAL: project ref %s not found for this token\n' "$TS" "$r" | tee "$REPORT"; exit 1
  fi
done

problems=0; awake=0; skipped=0; count=0
out=("Supabase keepalive  $TS")
say() { out+=("$(jq -rn --arg line "$1" '$line | gsub("(?<c>[\\p{Cc}\\\\])"; "\\x" + (.c | @uri | .[-2:]))')"); }  # Escape controls and backslashes as \xNN.

while IFS=$'\x1f' read -r ref status name; do
  [[ -n "$ref$status$name" ]] || continue  # no projects at all
  [[ "$ref" =~ ^[a-z0-9]+$ ]] || { say "  invalid project ref in API response -> FAILED"; problems=$((problems+1)); continue; }
  [[ ${#REFS[@]} -eq 0 || " ${REFS[*]} " == *" $ref "* ]] || continue
  count=$((count+1))
  line="  $name ($ref) status=$status"

  case "$status" in
    ACTIVE_HEALTHY) ;;
    INACTIVE|PAUSE_FAILED)
      HTTP="$(api POST "/v1/projects/$ref/restore" -d '{}')"
      if [[ "$HTTP" =~ ^2 ]]; then say "$line -> PAUSED, restore requested (HTTP $HTTP)"
      else say "$line -> PAUSED, restore FAILED (HTTP $HTTP)"; fi
      problems=$((problems+1)); continue ;;
    RESTORING|COMING_UP|UPGRADING|RESTARTING|RESIZING)
      say "$line -> in transition, skipped"; skipped=$((skipped+1)); continue ;;
    *)
      say "$line -> CRITICAL state, no ping"; problems=$((problems+1)); continue ;;
  esac

  # One public base table, preferring one the anon role can read.
  HTTP="$(sql "$ref" "select c.relname as table_name from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'public' and c.relkind in ('r', 'p') order by has_table_privilege('anon', c.oid, 'SELECT') desc, c.relname limit 1")"
  if [[ ! "$HTTP" =~ ^2 ]] || ! jq -e 'type=="array"' "$BODY" >/dev/null 2>&1; then
    say "$line -> table lookup FAILED (HTTP $HTTP)"; problems=$((problems+1)); continue
  fi
  IFS= read -r -d '' tbl < <(jq -j '.[0].table_name // empty' "$BODY")
  if [[ -z "$tbl" ]]; then
    say "$line -> FAILED: no table in the public schema to read (see README)"; problems=$((problems+1)); continue
  fi
  url="https://$ref.supabase.co/rest/v1/$(jq -rn --arg t "$tbl" '$t|@uri')?select=*&limit=1"

  # Keys, weakest first. The secret key is only revealed if the public keys fail.
  anon=""; pub=""
  if [[ "$(api GET "/v1/projects/$ref/api-keys")" == "200" ]]; then
    anon="$(key '.type=="legacy" and .name=="anon"')"
    pub="$(key '.type=="publishable"')"
  fi

  # Success = 2xx, or a Postgres error of SQLSTATE class 42 such as 42501
  # (permission denied): the table query ran in the database. Connection errors
  # (e.g. 57P03) and PGRST* errors stop in front of it and count as failures.
  result=""
  for kind in anon pub sec; do
    case "$kind" in
      anon) k="$anon" ;;
      pub) k="$pub" ;;
      sec) k=""
        [[ "$(api GET "/v1/projects/$ref/api-keys?reveal=true")" == "200" ]] && k="$(key '.type=="secret"')" ;;
    esac
    [[ -n "$k" ]] || continue
    [[ "$k" != *[$'"\\\n\r']* ]] || continue
    headers="header = \"apikey: $k\"
header = \"Accept-Profile: public\"
"
    # Legacy JWT keys also go in Authorization; new-style keys must not.
    [[ "$kind" == anon ]] && headers+="header = \"Authorization: Bearer $k\"
"
    HTTP="$(request "$headers" "$url")"
    if [[ "$HTTP" =~ ^2 ]]; then result="read ok via $kind, HTTP $HTTP"; break; fi
    code="$(jq -r '.code // empty' "$BODY" 2>/dev/null)"
    if [[ "$code" =~ ^42[0-9A-Z]{3}$ ]]; then
      result="reached database via $kind, HTTP $HTTP, Postgres error $code"; break
    fi
  done

  if [[ -n "$result" ]]; then
    say "$line -> OK ($result, table=$tbl)"; awake=$((awake+1))
  else
    say "$line -> ping FAILED (last HTTP ${HTTP:-n/a}, table=$tbl)"; problems=$((problems+1))
  fi
done <<< "$PROJECTS"

if [[ $problems -eq 0 ]]; then say "RESULT: OK, $awake pinged, $skipped skipped of $count projects."
else say "RESULT: $problems PROBLEM(S), $awake pinged, $skipped skipped of $count projects."; fi

if ! { printf '%s\n' "${out[@]}" > "$REPORT.tmp" && mv "$REPORT.tmp" "$REPORT"; }; then
  echo "FATAL: cannot write $REPORT" >&2; problems=$((problems+1))
fi
printf '%s\n' "${out[@]}"
printf '{"ts":"%s","projects":%s,"pinged":%s,"skipped":%s,"problems":%s}\n' "$TS" "$count" "$awake" "$skipped" "$problems" >> "$JSONL" \
  || { echo "FATAL: cannot write $JSONL" >&2; problems=$((problems+1)); }
[[ $problems -eq 0 ]]
