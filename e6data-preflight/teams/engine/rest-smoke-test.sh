#!/usr/bin/env bash
# e6data REST smoke test.
#
# Uses only curl and jq against the e6data REST API: authenticates, runs SELECT 1, lists the tables of the
# catalog/database, runs SELECT * ... LIMIT 1 on one table (the first non-view in alphabetical order, or --table),
# then writes report.md and report.json.
#
# Usage:
#   run_smoke_test.sh --host <host> --cluster <name> --catalog <c> --database <d> --username <user> \
#                     --password-file <file> [options]
#
# Options:
#   --host HOST           e6data host, e.g. e6data.example.com (https:// and a port are optional)
#   --cluster NAME        cluster name (sent as the cluster-name header)
#   --catalog NAME        catalog
#   --database NAME       database (schema)
#   --username USER       user the personal access token belongs to
#   --password-file FILE  file holding the personal access token (else $E6_PASSWORD, else prompt)
#   --table NAME          table to query (default: first non-view table in alphabetical order)
#   --timeout SECONDS     per-query timeout (default 300)
#   --resume-wait SECONDS how long to keep retrying while a suspended cluster resumes (default 600)
#   --out DIR             report directory (default ./e6data-rest-smoke-report-<UTC timestamp>)
#
# Exit codes: 0 all passed, 1 the table query failed, 2 authentication, SELECT 1 or listing failed or nothing to
#             query (database missing or empty, table not found, or only views), 3 bad input, 4 setup failed
#             (curl or jq missing, or report not writable).
#
# Runs on bash 3.2 (macOS) and later.
set -uo pipefail

HOST=""; CLUSTER=""; CATALOG=""; DATABASE=""; USERNAME=""; PASSWORD_FILE=""; TABLE=""
TIMEOUT=300; RESUME_WAIT=600; OUT_DIR=""
POLL_SECONDS=2
MAX_VIEW_CHECKS=20

die_setup() { echo "SETUP ERROR: $*" >&2; exit 4; }
die_input() { echo "INPUT ERROR: $*" >&2; exit 3; }
need_value() { [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || die_input "$1 needs a value (see --help)"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --host) need_value "$@"; HOST="$2"; shift 2 ;;
    --cluster) need_value "$@"; CLUSTER="$2"; shift 2 ;;
    --catalog) need_value "$@"; CATALOG="$2"; shift 2 ;;
    --database) need_value "$@"; DATABASE="$2"; shift 2 ;;
    --username) need_value "$@"; USERNAME="$2"; shift 2 ;;
    --password-file) need_value "$@"; PASSWORD_FILE="$2"; shift 2 ;;
    --table) need_value "$@"; TABLE="$2"; shift 2 ;;
    --timeout) need_value "$@"; TIMEOUT="$2"; shift 2 ;;
    --resume-wait) need_value "$@"; RESUME_WAIT="$2"; shift 2 ;;
    --out) need_value "$@"; OUT_DIR="$2"; shift 2 ;;
    -h|--help) sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die_input "unknown argument: $1 (see --help)" ;;
  esac
done

command -v curl >/dev/null || die_setup "curl is not installed"
command -v jq >/dev/null || die_setup "jq is not installed (macOS 15+ has it; else brew install jq, apt install jq, dnf install jq)"

# Minimum versions: curl 7.55 for -H @file (the session header), jq 1.6 for --rawfile (the token). jq is tested
# by the feature itself; curl by its version, and an unreadable version is let through.
CURL_VERSION="$(curl --version 2>/dev/null | awk 'NR == 1 { print $2 }')"
if [[ "$CURL_VERSION" =~ ^([0-9]+)\.([0-9]+) ]]; then
  if (( BASH_REMATCH[1] < 7 || (BASH_REMATCH[1] == 7 && BASH_REMATCH[2] < 55) )); then
    die_setup "curl $CURL_VERSION is too old; 7.55 or later is needed"
  fi
fi
jq -n --rawfile x /dev/null 1 >/dev/null 2>&1 \
  || die_setup "$(jq --version 2>/dev/null || echo jq) is too old; jq 1.6 or later is needed (brew install jq, apt install jq, dnf install jq)"

# https://host[:port]; port 443 is the default and dropped.
HOST="${HOST#https://}"; HOST="${HOST#http://}"; HOST="${HOST%%/*}"; HOST="${HOST%:443}"
BASE="https://$HOST"

for pair in "host:$HOST" "cluster:$CLUSTER" "catalog:$CATALOG" "database:$DATABASE" "username:$USERNAME"; do
  [[ -n "${pair#*:}" ]] || die_input "--${pair%%:*} is required"
done
# A <PLACEHOLDER> left from the template: < and > around capitals, digits, _ or -. Other uses of < or > pass.
PLACEHOLDER_RE='<[A-Z][A-Z0-9_-]*>'
for v in "$HOST" "$CLUSTER" "$CATALOG" "$DATABASE" "$USERNAME" "$TABLE"; do
  [[ "$v" =~ $PLACEHOLDER_RE ]] && die_input "an input still contains a placeholder (${BASH_REMATCH[0]}); fill in the real value"
done
[[ "$TIMEOUT" =~ ^[0-9]{1,6}$ && "$TIMEOUT" -ge 1 ]] || die_input "--timeout must be a number of seconds from 1 to 999999"
[[ "$RESUME_WAIT" =~ ^[0-9]{1,6}$ ]] || die_input "--resume-wait must be a number of seconds from 0 to 999999"

# Private scratch space for the token, the session and responses; removed on exit.
umask 077
WORK="$(mktemp -d 2>/dev/null || mktemp -d -t e6rest)" || die_setup "cannot create a temp directory"
trap 'rm -rf "$WORK"' EXIT

# Token: file, then environment, then an interactive prompt. Never on a command line: it goes from the file to
# jq with --rawfile, and the session goes to curl as a header file (-H @file).
if [[ -n "$PASSWORD_FILE" ]]; then
  [[ -r "$PASSWORD_FILE" ]] || die_input "cannot read --password-file $PASSWORD_FILE"
  tr -d '\r\n' < "$PASSWORD_FILE" > "$WORK/token"
elif [[ -n "${E6_PASSWORD:-}" ]]; then
  printf '%s' "$E6_PASSWORD" > "$WORK/token"
elif [[ -t 0 ]]; then
  read -r -s -p "Personal access token for $USERNAME: " E6_PASSWORD; echo
  printf '%s' "$E6_PASSWORD" > "$WORK/token"
else
  die_input "no token: pass --password-file or set E6_PASSWORD"
fi
unset E6_PASSWORD
[[ -s "$WORK/token" ]] || die_input "the personal access token is empty"
SECRET_TOKEN="$(cat "$WORK/token")"
SECRET_SESSION=""

# Never let a secret reach the console or the report, even if a server echoes it back.
redact() {
  local s="$1"
  [[ -n "$SECRET_TOKEN" ]] && s="${s//"$SECRET_TOKEN"/<redacted>}"
  [[ -n "$SECRET_SESSION" ]] && s="${s//"$SECRET_SESSION"/<redacted>}"
  printf '%s' "$s" | tr '\r\n' '  ' | sed 's/  */ /g; s/^ //; s/ $//'
}
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
ident() { printf '"%s"' "$(printf '%s' "$1" | sed 's/"/""/g')"; }
ms_add() { awk -v a="$1" -v b="$2" 'BEGIN { printf "%d", a + b * 1000 }'; }

# curl wrapper. Sets HTTP_CODE, CURL_RC, CURL_ERR, CURL_SECS; the body is in $WORK/resp.json.
call() {
  local method="$1" path="$2" maxtime="$3" body="${4:-}"
  local args=(-sS --max-time "$maxtime" -o "$WORK/resp.json" -D "$WORK/resp_headers.txt"
              -w '%{http_code} %{time_total}'
              -X "$method" "$BASE$path" -H "cluster-name: $CLUSTER")
  [[ -s "$WORK/auth_header" ]] && args+=(-H "@$WORK/auth_header")
  [[ -n "$body" ]] && args+=(-H 'Content-Type: application/json' --data-binary "@$body")
  : > "$WORK/resp.json"; : > "$WORK/resp_headers.txt"
  local out
  out="$(curl "${args[@]}" 2>"$WORK/curl.err")"; CURL_RC=$?
  HTTP_CODE="${out%% *}"; CURL_SECS="${out##* }"
  [[ "$CURL_SECS" =~ ^[0-9.]+$ ]] || CURL_SECS=0
  CURL_ERR="$(redact "$(cat "$WORK/curl.err")")"
}

# A header of the last response (the last one, if curl saw several header blocks), without the line ending.
resp_header() {
  grep -i "^$1:" "$WORK/resp_headers.txt" 2>/dev/null | tail -1 | cut -d: -f2- | tr -d '\r' | sed 's/^ *//; s/ *$//'
}

# Error text from a response body, whatever its shape.
body_error() {
  local s
  # Bodies seen: {"status":{"error":{"message":..}}}, {"error":{"error_code":..,"message":..}},
  # {"error":"cluster_suspended","message":..}. Gives "message (code)".
  s="$(jq -r '
    [ (.status.error.message? // .error.message? // .message? // empty),
      (.error | strings), (.error.error_code? // empty | strings) ]
    | map(select(. != "")) | reduce .[] as $x ([]; if any(.[]; . == $x) then . else . + [$x] end)
    | if length == 0 then empty elif length == 1 then .[0] else "\(.[0]) (\(.[1:] | join(", ")))" end
  ' "$WORK/resp.json" 2>/dev/null)"
  [[ -n "$s" ]] || s="$(head -c 500 "$WORK/resp.json" 2>/dev/null)"
  redact "$s"
}

hint() {
  local s; s="$(lower "$1")"
  case "$s" in
    *"invalid credentials"*)
      echo "The token was rejected. Check that the username is the account the personal access token was created for, and that the token has not expired or been revoked." ;;
    *"auto-resume is disabled"*)
      echo "The cluster is suspended and auto-resume is turned off for it, so a request cannot wake it. Resume it in the e6data console, wait until it is Active, and run again." ;;
    *"suspended while this request waited"*)
      echo "The cluster was suspended again (by a user or auto-suspend) while the script waited for it to resume. The script does not retry, so as not to wake a cluster someone stopped on purpose. Resume it in the console, or run again to resume it." ;;
    *cluster_suspending*)
      echo "The cluster is being stopped on purpose (a manual stop), so it is not resumed automatically. Wait until it shows Suspended, then resume it in the console or run again." ;;
    *resume_failed*)
      echo "The cluster could not be resumed, and retrying will not help. Give the error above (and its X-E6-Error-Code, if shown) to your e6data administrator or support." ;;
    *resume_timeout*)
      echo "The cluster did not finish resuming while the script waited. It may still be starting: wait until it is Active in the e6data console and run again, or raise --resume-wait." ;;
    *cluster_deleting*)
      echo "The cluster is being deleted and cannot be resumed. Check the cluster name, or use another cluster." ;;
    *cluster_not_found*)
      echo "No cluster with this name exists in the workspace. Check the cluster name against the e6data console, and the host." ;;
    *permission_denied*)
      echo "Your user is not allowed to use this cluster. Ask your e6data administrator for access, or check the cluster name." ;;
    *"authentication required"*)
      echo "The server did not accept the request for this cluster. Check cluster-name against the e6data console (an unknown cluster name gives this error), and the host." ;;
    *workspace_suspended*|*"workspace is suspended"*)
      echo "The workspace is suspended. Resume it in the e6data console, wait until the cluster is Active, and run again." ;;
    *cluster_suspended*|*suspend*)
      echo "The cluster is suspended or still resuming. Wait until it is Active in the e6data console and run again, or raise --resume-wait." ;;
    *"doesn't exist in catalog"*)
      echo "The database does not exist in this catalog. Check the spelling against the e6data console." ;;
    *"not found within"*|*"not found"*|*"does not exist"*|*"doesn't exist"*)
      echo "An object was not found. If it is a name you gave, check the spelling against the e6data console. If the failing object is a view, its definition refers to something missing in this workspace." ;;
    *"could not resolve"*|*"connection refused"*|*"failed to connect"*|*"ssl"*|*"certificate"*)
      echo "The host could not be reached. Check the host name, and that your network or VPN allows HTTPS (port 443) to it." ;;
    *"http 401"*)
      echo "The session was rejected (HTTP 401): it may have expired during a long run. Run again; if it keeps happening, check the token and username." ;;
    *"timed out"*|*timeout*)
      echo "No answer in time. The cluster may be busy or still starting; retry, or raise --timeout." ;;
  esac
}

# POST /api/v2/sql/statements/<id>/clearOrCancel: cancels a statement that is still running and frees the server's
# memory for one that has finished (otherwise kept for an hour). Called after every statement, so the run leaves
# nothing behind. Best effort: prints what happened. 404 means the server has already let it go.
printf '{}' > "$WORK/empty.json"
close_statement() {
  call POST "/api/v2/sql/statements/$1/clearOrCancel" 15 "$WORK/empty.json"
  if [[ $CURL_RC -eq 0 && ( "$HTTP_CODE" == 2* || "$HTTP_CODE" == 404 ) ]]; then
    echo "statement canceled"
  elif [[ $CURL_RC -ne 0 ]]; then
    echo "cancel request failed ($CURL_ERR); the statement may still be running"
  else
    echo "cancel request failed (HTTP $HTTP_CODE: $(body_error)); the statement may still be running"
  fi
}

# Runs one SQL statement: submits it, then polls until it reaches a terminal state or the timeout.
# Sets SQL_STATE (SUCCEEDED, FAILED, CANCELED, TIMEOUT...), SQL_ERROR, SQL_MS; the last response is in
# $WORK/sql.json.
run_sql() {
  local statement="$1" catalog="${2:-$CATALOG}" schema="${3-$DATABASE}"
  jq -n --arg s "$statement" --arg c "$catalog" --arg d "$schema" \
    'if $d == "" then {statement: $s, catalog: $c} else {statement: $s, catalog: $c, schema: $d} end' \
    > "$WORK/sql_body.json"
  SQL_STATE=""; SQL_ERROR=""; SQL_MS=0
  # The timeout is wall-clock time from here, the submit and every poll included.
  local started; started="$(date +%s)"
  # The server holds the submit for up to wait_timeout (10 s by default) and only then returns the statement id.
  # Ask it to answer well inside --timeout, so the id always arrives and a slow statement can be canceled.
  local wait=$(( TIMEOUT - 2 ))
  [[ $wait -le 10 ]] || wait=10
  [[ $wait -ge 0 ]] || wait=0
  call POST "/api/v2/sql/statements/?wait_timeout=${wait}s" $(( wait + 30 )) "$WORK/sql_body.json"
  SQL_MS="$(ms_add "$SQL_MS" "$CURL_SECS")"
  if [[ $CURL_RC -ne 0 ]]; then
    SQL_STATE="ERROR"
    SQL_ERROR="$CURL_ERR (no statement id came back, so it could not be canceled; it may still be running)"
    return
  fi
  cp "$WORK/resp.json" "$WORK/sql.json"
  if [[ "$HTTP_CODE" != 2* ]]; then
    SQL_STATE="ERROR"; SQL_ERROR="HTTP $HTTP_CODE: $(body_error)"; return
  fi
  SQL_STATE="$(jq -r '.status.state // empty' "$WORK/sql.json")"
  local id; id="$(jq -r '.statement_id // empty' "$WORK/sql.json")"
  local elapsed left
  while :; do
    case "$SQL_STATE" in
      SUCCEEDED|FAILED|CANCELED|CANCELLED|CLOSED|ERROR) break ;;
    esac
    if [[ -z "$id" ]]; then
      SQL_STATE="ERROR"; SQL_ERROR="unexpected response: $(body_error)"; return
    fi
    elapsed=$(( $(date +%s) - started ))
    if [[ $elapsed -ge $TIMEOUT ]]; then
      SQL_ERROR="still ${SQL_STATE:-pending} after ${elapsed}s (statement $id); the query timed out; $(close_statement "$id")"
      SQL_STATE="TIMEOUT"; return
    fi
    sleep "$POLL_SECONDS"
    SQL_MS="$(ms_add "$SQL_MS" "$POLL_SECONDS")"
    # Never let one poll run past the timeout.
    left=$(( TIMEOUT - $(date +%s) + started ))
    [[ $left -ge 1 ]] || left=1
    [[ $left -le 60 ]] || left=60
    call GET "/api/v2/sql/statements/$id" "$left"
    SQL_MS="$(ms_add "$SQL_MS" "$CURL_SECS")"
    # A network error is retried until the timeout. 502/503/504 are a gateway hiccup: retry too. Any other non-2xx
    # (401 when the session expired, 404 for an unknown statement...) is the answer: report it.
    if [[ $CURL_RC -ne 0 ]]; then
      continue
    fi
    case "$HTTP_CODE" in
      2*) ;;
      502|503|504) continue ;;
      *) SQL_STATE="ERROR"; SQL_ERROR="HTTP $HTTP_CODE while polling statement $id: $(body_error)"; return ;;
    esac
    cp "$WORK/resp.json" "$WORK/sql.json"
    SQL_STATE="$(jq -r '.status.state // empty' "$WORK/sql.json")"
  done
  if [[ "$SQL_STATE" != "SUCCEEDED" ]]; then
    SQL_ERROR="$(jq -r '.status.error.message // empty' "$WORK/sql.json")"
    SQL_ERROR="$(redact "${SQL_ERROR:-statement ended in state $SQL_STATE}")"
  fi
  # Finished: free it on the server. Quietly; the result is already in $WORK/sql.json.
  [[ -n "$id" ]] && close_statement "$id" >/dev/null
  return 0
}

# Step records, kept as JSON lines for the report.
: > "$WORK/steps.jsonl"
add_step() { # name status ms detail error hint
  jq -cn --arg n "$1" --arg s "$2" --argjson ms "$3" --arg d "$4" --arg e "$5" --arg h "$6" \
    '{name: $n, status: $s, millis: $ms, detail: $d, error: $e, hint: $h}' >> "$WORK/steps.jsonl"
  if [[ "$2" == PASS ]]; then
    printf '%s: PASS (%s ms) %s\n' "$1" "$3" "$4"
  else
    printf '%s: %s (%s ms) %s\n' "$1" "$2" "$3" "$(printf '%s' "$5" | cut -c1-300)"
  fi
}

# Lists the catalog's databases, for hints.
database_list() {
  run_sql "SHOW DATABASES" "$CATALOG" ""
  [[ "$SQL_STATE" == SUCCEEDED ]] || return
  jq -r '[.result.data_array[]?[0]] | map(select(ascii_downcase != "information_schema")) | join(", ")' \
    "$WORK/sql.json"
}

RUN_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
OUT_DIR="${OUT_DIR:-$PWD/e6data-rest-smoke-report-$(date -u +%Y%m%dT%H%M%SZ)}"
EXIT=0
QUERY_TABLE=""; QUERY_SQL=""; QUERY_STATUS=""; QUERY_MS=0; QUERY_COLS=-1; QUERY_ROWS=-1; QUERY_ERROR=""; QUERY_HINT=""
TABLES_FOUND=-1; VIEWS_SKIPPED=""

write_reports() {
  local overall="FAIL"
  [[ $EXIT -eq 0 ]] && overall="PASS"
  mkdir -p "$OUT_DIR" || return 1
  local curl_version; curl_version="$(curl --version 2>/dev/null | head -1 | awk '{print $2}')"
  local os; os="$(uname -sm 2>/dev/null)"

  jq -n --arg overall "$overall" --arg run "$RUN_AT" --arg base "$BASE" --arg cluster "$CLUSTER" \
    --arg catalog "$CATALOG" --arg database "$DATABASE" --arg user "$USERNAME" --arg curl "$curl_version" \
    --arg os "$os" --arg views "$VIEWS_SKIPPED" --argjson found "$TABLES_FOUND" \
    --slurpfile steps "$WORK/steps.jsonl" \
    --arg qt "$QUERY_TABLE" --arg qsql "$QUERY_SQL" --arg qs "$QUERY_STATUS" --argjson qms "$QUERY_MS" \
    --argjson qc "$QUERY_COLS" --argjson qr "$QUERY_ROWS" --arg qe "$QUERY_ERROR" --arg qh "$QUERY_HINT" \
    '{overall: $overall,
      context: ({"Run at (UTC)": $run, "Endpoint": $base, "Cluster": $cluster, "Catalog": $catalog,
                 "Database": $database, "Username": $user, "Client": ("curl " + $curl), "OS": $os}
                + (if $views == "" then {} else {"Views skipped": $views} end)),
      steps: $steps, tablesFound: $found,
      query: (if $qt == "" then null else
               {table: $qt, sql: $qsql, status: $qs, millis: $qms, columns: $qc, rows: $qr, error: $qe, hint: $qh}
             end)}' > "$OUT_DIR/report.json" || return 1

  jq -r '
    def cell: tostring | gsub("\\|"; "\\|") | gsub("\n"; " ");
    "# e6data REST smoke test report\n",
    "**Overall: \(.overall)**\n",
    "## Environment\n", "| | |", "|---|---|",
    (.context | to_entries[] | "| \(.key) | \(.value | cell) |"),
    "", "## Steps\n", "| Step | Status | Time | Detail |", "|---|---|---|---|",
    (.steps[] | "| \(.name) | \(.status) | \(.millis) ms | \((if .status == "PASS" then .detail else .error end) | cell) |"),
    (.steps[] | select(.hint != "") | "\n> **\(.name):** \(.hint)"),
    (if .query == null then empty else
      "\n## Table query\n",
      "| Table | Status | Time | Columns | Rows |", "|---|---|---|---|---|",
      "| `\(.query.table)` | \(.query.status) | \(.query.millis) ms | \(if .query.columns < 0 then "" else .query.columns end) | \(if .query.rows < 0 then "" else .query.rows end) |",
      "\n```sql\n\(.query.sql)\n```",
      (if .query.error == "" then empty else "\n```\n\(.query.error)\n```" end),
      (if .query.hint == "" then empty else "\n> \(.query.hint)" end),
      "\nA table that returns 0 rows is a pass: the query ran; the table is empty."
    end)
  ' "$OUT_DIR/report.json" > "$OUT_DIR/report.md" || return 1

  echo
  echo "OVERALL: $overall"
  echo "Report: $OUT_DIR/report.md"
  echo "JSON:   $OUT_DIR/report.json"
}

finish() {
  EXIT="$1"
  if ! write_reports; then
    echo "SETUP ERROR: cannot write the report to $OUT_DIR" >&2
    exit 4
  fi
  exit "$EXIT"
}

echo "Endpoint: $BASE  cluster: $CLUSTER  catalog: $CATALOG  database: $DATABASE"
echo

# Step 1: authenticate. A suspended cluster answers 503 cluster_suspended and resumes when asked again; a
# resuming one may hold the request. Keep retrying until --resume-wait runs out: the first try may take up to
# 120 s, later tries and waits are cut short at the --resume-wait deadline. A suspended workspace does not resume
# on its own, so that fails at once.
STEP="Authenticate (POST /api/v1/authenticate)"
jq -n --arg u "$USERNAME" --rawfile p "$WORK/token" '{user: $u, password: $p}' > "$WORK/auth_body.json"
AUTH_MS=0; AUTH_TRIES=0; AUTH_ERROR=""; AUTH_START="$(date +%s)"; AUTH_DEADLINE=$((AUTH_START + RESUME_WAIT))
while :; do
  AUTH_MAXTIME=120
  if [[ $AUTH_TRIES -gt 0 ]]; then
    LEFT=$(( AUTH_DEADLINE - $(date +%s) ))
    [[ $LEFT -ge 1 ]] || break                                       # out of time: keep the last error
    [[ $LEFT -lt 120 ]] && AUTH_MAXTIME=$LEFT
  fi
  AUTH_TRIES=$((AUTH_TRIES + 1))
  call POST /api/v1/authenticate "$AUTH_MAXTIME" "$WORK/auth_body.json"
  AUTH_MS="$(ms_add "$AUTH_MS" "$CURL_SECS")"
  if [[ $CURL_RC -eq 0 && "$HTTP_CODE" == 200 ]]; then
    SECRET_SESSION="$(jq -r '.sessionId // empty' "$WORK/resp.json")"
    if [[ -n "$SECRET_SESSION" ]]; then
      jq -r '"Authorization: Bearer " + .sessionId' "$WORK/resp.json" > "$WORK/auth_header"
      AUTH_ERROR=""
      break
    fi
    AUTH_ERROR="HTTP 200 without a sessionId: $(body_error)"
    break
  fi
  if [[ $CURL_RC -ne 0 ]]; then
    AUTH_ERROR="$CURL_ERR"
  else
    AUTH_ERROR="HTTP $HTTP_CODE: $(body_error)"
  fi
  ERROR_CODE=""; [[ $CURL_RC -eq 0 ]] && ERROR_CODE="$(jq -r '.error | strings' "$WORK/resp.json" 2>/dev/null)"
  E6_CODE="$(resp_header X-E6-Error-Code)"
  [[ -n "$E6_CODE" ]] && AUTH_ERROR="$AUTH_ERROR [X-E6-Error-Code: $(redact "$E6_CODE")]"
  # Answers that waiting will not fix fail at once. The suspended-cluster handler (e6 operator) uses these codes:
  # a suspended workspace, a manual stop, auto-resume turned off, a cluster suspended again while the request
  # waited (retrying would wake a cluster someone stopped on purpose), and a resume that cannot start.
  case "$(lower "$AUTH_ERROR")" in
    *workspace_suspended*|*cluster_suspending*|*"auto-resume is disabled"*|*"suspended while this request waited"*) break ;;
  esac
  [[ "$ERROR_CODE" == resume_failed ]] && break
  retry=0
  [[ $CURL_RC -eq 28 ]] && retry=1                                   # held while the cluster resumes
  [[ $CURL_RC -eq 0 && ( "$HTTP_CODE" == 502 || "$HTTP_CODE" == 503 || "$HTTP_CODE" == 504 ) ]] && retry=1
  NOW="$(date +%s)"; ELAPSED=$(( NOW - AUTH_START )); LEFT=$(( AUTH_DEADLINE - NOW ))
  if [[ $retry -eq 1 && $LEFT -gt 0 ]]; then
    # Wait as long as the server's Retry-After says (1 to 60 s), else 15 s; never past --resume-wait.
    PAUSE=15
    RETRY_AFTER="$(resp_header Retry-After)"
    if [[ "$RETRY_AFTER" =~ ^[0-9]+$ ]]; then
      PAUSE=$RETRY_AFTER; [[ $PAUSE -ge 1 ]] || PAUSE=1; [[ $PAUSE -le 60 ]] || PAUSE=60
    fi
    [[ $PAUSE -le $LEFT ]] || PAUSE=$LEFT
    echo "  waiting for the cluster (try $AUTH_TRIES, ${ELAPSED}s, next in ${PAUSE}s): $(printf '%s' "$AUTH_ERROR" | cut -c1-120)"
    sleep "$PAUSE"
    continue
  fi
  break
done
if [[ -z "$AUTH_ERROR" ]]; then
  AUTH_WAITED=$(( $(date +%s) - AUTH_START ))
  # A login on an active cluster takes about a second; a resume held it 14 to 54 s in testing.
  if [[ $AUTH_WAITED -ge 10 ]]; then
    add_step "$STEP" PASS "$AUTH_MS" "session created (try $AUTH_TRIES; waited ${AUTH_WAITED}s, the cluster was probably resuming)" "" ""
  else
    add_step "$STEP" PASS "$AUTH_MS" "session created (try $AUTH_TRIES)" "" ""
  fi
else
  TRIES_NOTE=""; [[ $AUTH_TRIES -gt 1 ]] && TRIES_NOTE=" (after $AUTH_TRIES tries)"
  add_step "$STEP" FAIL "$AUTH_MS" "" "$AUTH_ERROR$TRIES_NOTE" "$(hint "$AUTH_ERROR")"
  finish 2
fi

# Step 2: SELECT 1
STEP="Run SELECT 1"
run_sql "SELECT 1"
if [[ "$SQL_STATE" == SUCCEEDED ]]; then
  add_step "$STEP" PASS "$SQL_MS" "returned $(jq -r '.result.data_array[0][0] // "(no row)"' "$WORK/sql.json")" "" ""
else
  H="$(hint "$SQL_ERROR")"; ERR="$SQL_ERROR"; MS="$SQL_MS"
  if [[ "$(lower "$ERR")" == *"doesn't exist in catalog"* ]]; then
    DBS="$(database_list)"
    [[ -n "$DBS" ]] && H="Database '$DATABASE' does not exist in catalog '$CATALOG'. Databases in this catalog: $DBS. Check the spelling, fix the database and run again."
  fi
  add_step "$STEP" FAIL "$MS" "" "$ERR" "$H"
  finish 2
fi

# Step 3: list tables (views included; they are told apart in step 4)
STEP="List tables (SHOW TABLES)"
run_sql "SHOW TABLES"
if [[ "$SQL_STATE" != SUCCEEDED ]]; then
  add_step "$STEP" FAIL "$SQL_MS" "" "$SQL_ERROR" "$(hint "$SQL_ERROR")"
  finish 2
fi
jq -r '
  ([.manifest.schema.columns[]?.name | ascii_downcase] | index("tablename")) as $i
  | .result.data_array[]? | .[$i // 1] // .[0]' "$WORK/sql.json" | LC_ALL=C sort -f > "$WORK/tables.txt"
TABLES_FOUND="$(grep -c . "$WORK/tables.txt" | tr -d ' ')"
if [[ "$TABLES_FOUND" -eq 0 ]]; then
  MS="$SQL_MS"
  DBS="$(database_list)"
  add_step "$STEP" FAIL "$MS" "" "no tables found in $CATALOG.$DATABASE" \
    "Database '$DATABASE' has no tables or does not exist. Databases in this catalog: ${DBS:-(unknown)}. Check the spelling and run again."
  finish 2
fi
add_step "$STEP" PASS "$SQL_MS" "$TABLES_FOUND object(s) (tables and views) in $CATALOG.$DATABASE" "" ""

# Step 4: pick one table. With --table, that one (it must exist). Otherwise the first in alphabetical order that
# DESCRIBE TABLE does not report as format=VIEW; at most MAX_VIEW_CHECKS are checked.
is_view() {
  run_sql "DESCRIBE TABLE $(ident "$CATALOG").$(ident "$DATABASE").$(ident "$1")"
  PICK_MS=$((PICK_MS + SQL_MS))
  [[ "$SQL_STATE" == SUCCEEDED ]] || return 1   # DESCRIBE failed: query it, so the real error shows
  [[ "$(jq -r '[.result.data_array[]? | select((.[0] // "" | ascii_downcase) == "format")
                | (.[1] // "" | ascii_upcase)] | first // ""' "$WORK/sql.json")" == VIEW ]]
}
STEP="Pick a table (views skipped)"
PICK_MS=0
if [[ -n "$TABLE" ]]; then
  STEP="Check the given table"
  MATCH="$(awk -v t="$(lower "$TABLE")" 'tolower($0) == t { print; exit }' "$WORK/tables.txt")"
  if [[ -z "$MATCH" ]]; then
    add_step "$STEP" FAIL 0 "" "table '$TABLE' not found in $CATALOG.$DATABASE" \
      "Tables here include: $(head -20 "$WORK/tables.txt" | paste -sd, - | sed 's/,/, /g'). Check the spelling and run again."
    finish 2
  fi
  QUERY_TABLE="$MATCH"
  DETAIL="'$MATCH' exists"
  is_view "$MATCH" && DETAIL="$DETAIL (it is a view; querying it anyway, as asked)"
  add_step "$STEP" PASS "$PICK_MS" "$DETAIL" "" ""
else
  CHECKED=0
  while IFS= read -r T; do
    [[ -n "$T" ]] || continue
    [[ $CHECKED -lt $MAX_VIEW_CHECKS ]] || break
    CHECKED=$((CHECKED + 1))
    if is_view "$T"; then
      VIEWS_SKIPPED="${VIEWS_SKIPPED:+$VIEWS_SKIPPED, }$T"
    else
      QUERY_TABLE="$T"; break
    fi
  done < "$WORK/tables.txt"
  if [[ -z "$QUERY_TABLE" ]]; then
    MORE=""; [[ $CHECKED -lt $TABLES_FOUND ]] && MORE=" (stopped after $CHECKED of $TABLES_FOUND; name one with --table)"
    add_step "$STEP" FAIL "$PICK_MS" "" "no table to query: all $CHECKED object(s) checked are views$MORE" ""
    finish 2
  fi
  add_step "$STEP" PASS "$PICK_MS" "picked '$QUERY_TABLE'${VIEWS_SKIPPED:+; skipped view(s): $VIEWS_SKIPPED}" "" ""
fi

# Step 5: SELECT * ... LIMIT 1 on the table
QUERY_SQL="select * from $(ident "$CATALOG").$(ident "$DATABASE").$(ident "$QUERY_TABLE") limit 1"
run_sql "$QUERY_SQL"
QUERY_MS="$SQL_MS"
if [[ "$SQL_STATE" == SUCCEEDED ]]; then
  QUERY_STATUS="PASS"
  # -1 means unknown; anything that is not a whole number is treated as unknown, so the report still writes.
  QUERY_COLS="$(jq -r '.manifest.schema.column_count
    // (.manifest.schema.columns | if type == "array" then length else null end) // -1' "$WORK/sql.json")"
  QUERY_ROWS="$(jq -r '.manifest.total_row_count
    // (.result.data_array | if type == "array" then length else null end) // -1' "$WORK/sql.json")"
  [[ "$QUERY_COLS" =~ ^[0-9]+$ ]] || QUERY_COLS=-1
  [[ "$QUERY_ROWS" =~ ^[0-9]+$ ]] || QUERY_ROWS=-1
  COLS_TEXT="$QUERY_COLS"; [[ $QUERY_COLS -ge 0 ]] || COLS_TEXT="?"
  ROWS_TEXT="$QUERY_ROWS"; [[ $QUERY_ROWS -ge 0 ]] || ROWS_TEXT="?"
  echo "Query $QUERY_TABLE: PASS ($QUERY_MS ms) $COLS_TEXT column(s), $ROWS_TEXT row(s)"
  finish 0
else
  QUERY_STATUS="FAIL"; QUERY_ERROR="$SQL_ERROR"; QUERY_HINT="$(hint "$SQL_ERROR")"
  echo "Query $QUERY_TABLE: FAIL ($QUERY_MS ms) $(printf '%s' "$SQL_ERROR" | cut -c1-200)"
  finish 1
fi
