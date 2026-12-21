#!/usr/bin/env bash
#
# Laminar Post-Deployment Health Check
# Validates controller health endpoints after deployment.
#
# Output format: VERDICT|check_name|message
#   VERDICT is one of: PASS, FAIL, WARN, INFO
#   Pipe to grep/awk for automated report integration.
#
# Usage:
#   ./health-check.sh <namespace> [context]
#
# Examples:
#   ./health-check.sh laminar-laminar-d-2c527ec7
#   ./health-check.sh my-workspace-ns my-aks-context

set -euo pipefail

# --- Config ---
COMPONENT="controller"
SERVICE="laminar-${COMPONENT}"
REMOTE_API_PORT=8000
REMOTE_ADMIN_PORT=8004
TIMEOUT=5

# --- Colors (disabled when stdout is not a terminal) ---
if [[ -t 1 ]]; then
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    YELLOW='\033[0;33m'
    CYAN='\033[0;36m'
    BOLD='\033[1m'
    NC='\033[0m'
else
    RED='' GREEN='' YELLOW='' CYAN='' BOLD='' NC=''
fi

# --- Helpers ---
ROW=0
verdict() {
    local level="$1" name="$2" msg="$3"
    ROW=$((ROW + 1))
    case "$level" in
        PASS) echo -e "  ${GREEN}PASS${NC}|${name}|${msg}" ;;
        FAIL) echo -e "  ${RED}FAIL${NC}|${name}|${msg}"; FAILURES=$((FAILURES + 1)) ;;
        WARN) echo -e "  ${YELLOW}WARN${NC}|${name}|${msg}" ;;
        INFO) echo -e "  ${CYAN}INFO${NC}|${name}|${msg}" ;;
    esac
}
header() { echo -e "\n${BOLD}── $1 ──${NC}"; }

# --- Find a free local port ---
free_port() {
    python3 -c 'import socket; s=socket.socket(); s.bind(("",0)); print(s.getsockname()[1]); s.close()'
}

# --- Cleanup: only kill our own port-forward ---
PF_PID=""
cleanup() {
    if [[ -n "${PF_PID:-}" ]]; then
        kill "$PF_PID" 2>/dev/null || true
        wait "$PF_PID" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# --- Validation ---
if [[ $# -lt 1 ]]; then
    echo "Usage: $0 <namespace> [context]"
    echo "Examples:"
    echo "  $0 laminar-laminar-d-2c527ec7"
    echo "  $0 my-workspace-ns my-aks-context"
    exit 1
fi

NAMESPACE="$1"
CONTEXT_FLAG=""
if [[ $# -ge 2 ]]; then
    CONTEXT_FLAG="--context $2"
fi
FAILURES=0

echo -e "${BOLD}Laminar Health Check${NC}"
echo "Namespace: ${NAMESPACE}"
[[ -n "$CONTEXT_FLAG" ]] && echo "Context:   $2"
echo "Service:   ${SERVICE}"

# --- Pre-flight: check controller service exists ---
header "Environment"

if kubectl $CONTEXT_FLAG get svc "$SERVICE" -n "$NAMESPACE" &>/dev/null; then
    verdict PASS "service" "Service ${SERVICE} exists"
else
    verdict FAIL "service" "Service ${SERVICE} not found in ${NAMESPACE}"
    echo -e "\n${RED}Controller service does not exist. Check the Helm release and namespace.${NC}"
    exit 1
fi

# --- Check pod status ---
header "Pod Status"

POD_STATUS=$(kubectl $CONTEXT_FLAG get pods -n "$NAMESPACE" -l app.kubernetes.io/component="$COMPONENT" -o jsonpath='{.items[0].status.phase}' 2>/dev/null || echo "NotFound")
POD_NAME=$(kubectl $CONTEXT_FLAG get pods -n "$NAMESPACE" -l app.kubernetes.io/component="$COMPONENT" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "unknown")

if [[ "$POD_STATUS" == "Running" ]]; then
    verdict PASS "pod_status" "Pod ${POD_NAME} is Running"
else
    verdict FAIL "pod_status" "Pod ${POD_NAME} is ${POD_STATUS}"
    echo -e "\n${RED}Controller pod is not running. Cannot proceed with health checks.${NC}"
    exit 1
fi

# --- Port forward (dynamic local ports) ---
header "Setting up port-forward"

LOCAL_API_PORT=$(free_port)
LOCAL_ADMIN_PORT=$(free_port)

kubectl $CONTEXT_FLAG port-forward "svc/${SERVICE}" "${LOCAL_API_PORT}:${REMOTE_API_PORT}" "${LOCAL_ADMIN_PORT}:${REMOTE_ADMIN_PORT}" -n "$NAMESPACE" &>/dev/null &
PF_PID=$!
sleep 5

if ! kill -0 "$PF_PID" 2>/dev/null; then
    verdict FAIL "port_forward" "Port-forward failed to start"
    exit 1
fi
verdict PASS "port_forward" "Port-forward active (localhost:${LOCAL_API_PORT}→${REMOTE_API_PORT}, localhost:${LOCAL_ADMIN_PORT}→${REMOTE_ADMIN_PORT})"

API="http://localhost:${LOCAL_API_PORT}"
ADMIN="http://localhost:${LOCAL_ADMIN_PORT}"

# --- Check 1: Ping ---
header "Controller API"

PING=$(curl -sf --max-time "$TIMEOUT" "${API}/api/v1/ping" 2>/dev/null || echo "ERROR")
if [[ "$PING" == *"Pong"* ]]; then
    verdict PASS "ping" "/api/v1/ping → Pong"
else
    verdict FAIL "ping" "/api/v1/ping → ${PING}"
fi

# --- Check 2: Runtime Capabilities ---
CAPS=$(curl -sf --max-time "$TIMEOUT" "${API}/api/v1/runtime-capabilities" 2>/dev/null || echo "ERROR")
if [[ "$CAPS" == "ERROR" ]]; then
    verdict FAIL "runtime_capabilities" "/api/v1/runtime-capabilities → unreachable"
else
    STREAMING=$(echo "$CAPS" | jq -r '.streaming // empty' 2>/dev/null)
    UNIFIED=$(echo "$CAPS" | jq -r '.unified // empty' 2>/dev/null)

    if [[ "$STREAMING" == "true" ]]; then
        verdict PASS "streaming" "/api/v1/runtime-capabilities → streaming: true"
    else
        verdict FAIL "streaming" "/api/v1/runtime-capabilities → streaming: ${STREAMING:-missing}"
    fi

    if [[ "$UNIFIED" == "true" ]]; then
        verdict PASS "unified" "/api/v1/runtime-capabilities → unified: true"
    else
        verdict WARN "unified" "/api/v1/runtime-capabilities → unified: ${UNIFIED:-missing} (OK if streaming-only deployment)"
    fi
fi

# --- Check 3: Controller Monitoring ---
MONITORING=$(curl -sf --max-time "$TIMEOUT" "${API}/api/v1/controller/monitoring" 2>/dev/null || echo "ERROR")
if [[ "$MONITORING" == "ERROR" ]]; then
    verdict FAIL "monitoring" "/api/v1/controller/monitoring → unreachable"
else
    DB_HEALTHY=$(echo "$MONITORING" | jq -r '.database.healthy // empty' 2>/dev/null)
    FAILED_JOBS=$(echo "$MONITORING" | jq -r '.summary.failedJobs // empty' 2>/dev/null)
    OVERDUE_CKP=$(echo "$MONITORING" | jq -r '.summary.overdueCheckpoints // empty' 2>/dev/null)
    WARNINGS=$(echo "$MONITORING" | jq -r '.warnings | length' 2>/dev/null)

    if [[ "$DB_HEALTHY" == "true" ]]; then
        verdict PASS "db_healthy" "/api/v1/controller/monitoring → database.healthy: true"
    else
        verdict FAIL "db_healthy" "/api/v1/controller/monitoring → database.healthy: ${DB_HEALTHY:-missing}"
    fi

    if [[ "$FAILED_JOBS" == "0" ]]; then
        verdict INFO "failed_jobs" "/api/v1/controller/monitoring → failedJobs: 0"
    else
        verdict INFO "failed_jobs" "/api/v1/controller/monitoring → failedJobs: ${FAILED_JOBS}"
    fi

    if [[ "$OVERDUE_CKP" == "0" ]]; then
        verdict INFO "overdue_checkpoints" "/api/v1/controller/monitoring → overdueCheckpoints: 0"
    else
        verdict INFO "overdue_checkpoints" "/api/v1/controller/monitoring → overdueCheckpoints: ${OVERDUE_CKP}"
    fi

    if [[ "$WARNINGS" == "0" ]]; then
        verdict PASS "controller_warnings" "/api/v1/controller/monitoring → warnings: none"
    else
        verdict WARN "controller_warnings" "/api/v1/controller/monitoring → ${WARNINGS} warning(s)"
        echo "$MONITORING" | jq -r '.warnings[]' 2>/dev/null | while read -r w; do
            echo "         → $w"
        done
    fi
fi

# --- Check 4: Admin Status ---
header "Controller Admin"

STATUS=$(curl -sf --max-time "$TIMEOUT" "${ADMIN}/status" 2>/dev/null || echo "ERROR")
if [[ "$STATUS" == "ok" ]]; then
    verdict PASS "admin_status" "/status → ok"
else
    verdict FAIL "admin_status" "/status → ${STATUS}"
fi

# --- Summary ---
header "Summary"

if [[ $FAILURES -eq 0 ]]; then
    echo -e "${GREEN}All checks passed.${NC}"
    exit 0
else
    echo -e "${RED}${FAILURES} check(s) failed.${NC}"
    exit 1
fi
