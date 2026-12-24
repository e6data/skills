#!/usr/bin/env bash
#
# Laminar CloudPrem Preflight Checks — Azure (AKS)
#
# Read-only checks (except storage write tests which create+delete a test file)
# to validate a customer's Azure environment is ready for Laminar before deploy.
#
# Output format: VERDICT|section|message
#   VERDICT is one of: PASS, FAIL, WARN, INFO
#
# Usage:
#   preflight-azure.sh <namespace> [context]
#
# Auto-detected from laminar-config ConfigMap (env vars override if set):
#   STORAGE_ACCOUNT          — Azure Storage account name
#   CHECKPOINT_CONTAINER     — ADLS container for SlateDB + operator checkpoints
#   CHECKPOINT_PREFIX        — blob prefix inside checkpoint container
#   DATA_CONTAINER           — ADLS container for Iceberg data files
#   DATA_PREFIX              — blob prefix inside data container
#
# Optional env vars (enable connector-specific checks):
#   CREDENTIAL_VENDING       — "true" if REST catalog vends storage credentials (remote-signing)
#                              When true: S3 write failures become WARN instead of FAIL.
#   CATALOG_TYPE             — "rest" (omit to skip catalog checks)
#   CATALOG_URL              — REST catalog endpoint (required if CATALOG_TYPE=rest)
#   CATALOG_WAREHOUSE        — warehouse name for GET /v1/config (some catalogs require it)
#   CATALOG_CLIENT_ID        — OAuth client ID
#   CATALOG_CLIENT_SECRET    — OAuth client secret
#   CATALOG_CREDENTIAL       — "client_id:client_secret" format (alternative to separate ID/SECRET)
#   SOURCE_TYPE              — "kafka" (default: skip source checks)
#   KAFKA_BROKERS            — bootstrap servers (required if SOURCE_TYPE=kafka)
#   KAFKA_SECURITY_PROTOCOL  — PLAINTEXT, SSL, SASL_SSL, SASL_PLAINTEXT (default: PLAINTEXT)
#   KAFKA_SASL_MECHANISM     — PLAIN, SCRAM-SHA-256, SCRAM-SHA-512 (required for SASL auth)
#   KAFKA_SASL_USERNAME      — SASL username (required for SASL auth)
#   KAFKA_SASL_PASSWORD      — SASL password (required for SASL auth)
#   KAFKA_TOPIC              — topic name (required if SOURCE_TYPE=kafka)
#   DLQ_TOPIC                — DLQ topic name (optional)
#   CONTROLLER_SA            — controller service account name (default: laminar-controller)
#   RUN_MODE                 — "local" (default) or "remote"
#                              local:  all checks run from your machine (uses your Azure creds)
#                              remote: sections 1-5 run inside an ephemeral pod in the namespace
#                                      using the controller's SA (gets Workload Identity creds).
#                                      Section 6 (K8s RBAC) always runs locally.
#   RESULTS_FILE             — write verdicts to this file (for CI integration)
#
# Prerequisites: bash, kubectl, az CLI, jq, curl, openssl (for TLS checks)
#   Remote mode uses mcr.microsoft.com/azure-cli image

set -u

# --- Load env file if present (same directory as script) ---
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [[ -f "${SCRIPT_DIR}/preflight-azure.env" ]]; then
    # shellcheck disable=SC1091
    source "${SCRIPT_DIR}/preflight-azure.env"
fi

# --- Args ---
if [[ $# -lt 1 ]]; then
    echo "Usage: $0 <namespace> [context]"
    echo "Example: $0 laminar-lmnr-prod"
    exit 1
fi

NAMESPACE="$1"
CONTEXT_FLAG=""
[[ $# -ge 2 ]] && CONTEXT_FLAG="--context $2"

K="kubectl $CONTEXT_FLAG"

# --- Auto-detect from laminar-config ConfigMap ---
# Parses checkpoint-url and object-store-url to extract account, container, and prefix.
# URL format: abfss://container@account.dfs.core.windows.net/prefix/
# Env vars override auto-detected values.
CONTROLLER_SA="${CONTROLLER_SA:-laminar-controller}"

LAMINAR_CM=$($K get configmap laminar-config -n "$NAMESPACE" -o yaml 2>/dev/null || true)
if [[ -n "$LAMINAR_CM" ]]; then
    # checkpoint-url: abfss://container@account.dfs.core.windows.net/prefix/
    _CKPT_URL=$(echo "$LAMINAR_CM" | grep 'checkpoint-url:' | sed 's/^[^:]*: *//' | head -1)
    if [[ -n "$_CKPT_URL" ]]; then
        # Parse abfss://container@account.dfs.core.windows.net/prefix/
        _CKPT_CONTAINER=$(echo "$_CKPT_URL" | sed -E 's|abfss://([^@]+)@.*|\1|')
        _CKPT_ACCOUNT=$(echo "$_CKPT_URL" | sed -E 's|abfss://[^@]+@([^.]+)\..*|\1|')
        _CKPT_PREFIX=$(echo "$_CKPT_URL" | sed -E 's|abfss://[^@]+@[^/]+/(.*)|\1|' | sed 's|/$||')
        STORAGE_ACCOUNT="${STORAGE_ACCOUNT:-$_CKPT_ACCOUNT}"
        CHECKPOINT_CONTAINER="${CHECKPOINT_CONTAINER:-$_CKPT_CONTAINER}"
        CHECKPOINT_PREFIX="${CHECKPOINT_PREFIX:-$_CKPT_PREFIX}"
    fi

    # Iceberg data from object-store-url
    _OBJ_URL=$(echo "$LAMINAR_CM" | grep 'object-store-url:' | sed 's/^[^:]*: *//' | head -1)
    if [[ -n "$_OBJ_URL" ]]; then
        _DATA_CONTAINER=$(echo "$_OBJ_URL" | sed -E 's|abfss://([^@]+)@.*|\1|')
        _DATA_ACCOUNT=$(echo "$_OBJ_URL" | sed -E 's|abfss://[^@]+@([^.]+)\..*|\1|')
        _DATA_PREFIX=$(echo "$_OBJ_URL" | sed -E 's|abfss://[^@]+@[^/]+/(.*)|\1|' | sed 's|/$||')
        STORAGE_ACCOUNT="${STORAGE_ACCOUNT:-$_DATA_ACCOUNT}"
        DATA_CONTAINER="${DATA_CONTAINER:-$_DATA_CONTAINER}"
        DATA_PREFIX="${DATA_PREFIX:-$_DATA_PREFIX}"
    fi
fi

# --- e6data addition: before Laminar is enabled there is no laminar-config, so use the storage the operator
# will give Laminar by default: the workspace storageBackend (NamespaceConfig) + laminar/checkpoints/ and
# laminar/control-plane/ (e6-operator laminar_controller.go resolveStorageURLs). Values set by the user win.
if [[ -z "$LAMINAR_CM" && -z "${STORAGE_ACCOUNT:-}" ]]; then
    _SB=$($K get namespaceconfigs.e6data.io -n "$NAMESPACE" -o jsonpath='{.items[0].spec.storageBackend}' 2>/dev/null || true)
    if [[ "$_SB" =~ ^(wasbs?|abfss?)://([^@]+)@([^./]+)\.[^/]+/?(.*)$ ]]; then
        _SB_CONTAINER="${BASH_REMATCH[2]}"; STORAGE_ACCOUNT="${BASH_REMATCH[3]}"; _SB_PREFIX="${BASH_REMATCH[4]%/}"
        CHECKPOINT_CONTAINER="${CHECKPOINT_CONTAINER:-$_SB_CONTAINER}"; CHECKPOINT_PREFIX="${CHECKPOINT_PREFIX:-${_SB_PREFIX:+$_SB_PREFIX/}laminar/checkpoints}"
        DATA_CONTAINER="${DATA_CONTAINER:-$_SB_CONTAINER}";             DATA_PREFIX="${DATA_PREFIX:-${_SB_PREFIX:+$_SB_PREFIX/}laminar/control-plane}"
        STORAGE_FROM_WORKSPACE="${STORAGE_ACCOUNT}/${CHECKPOINT_CONTAINER}/${CHECKPOINT_PREFIX}/ and ${STORAGE_ACCOUNT}/${DATA_CONTAINER}/${DATA_PREFIX}/"
    fi
fi

CHECKPOINT_PREFIX="${CHECKPOINT_PREFIX:-}"
DATA_PREFIX="${DATA_PREFIX:-}"

# --- Auto-detect controller SA (naming convention: <cluster-id>-laminar) ---
if [[ "$CONTROLLER_SA" == "laminar-controller" ]]; then
    DETECTED_SA=$($K get serviceaccounts -n "$NAMESPACE" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null \
        | tr ' ' '\n' | grep -E '^.+-laminar$' | head -1)
    [[ -n "$DETECTED_SA" ]] && CONTROLLER_SA="$DETECTED_SA"
fi

# --- Colors (disabled when stdout is not a terminal) ---
if [[ -t 1 ]]; then
    RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
else
    RED='' GREEN='' YELLOW='' CYAN='' BOLD='' NC=''
fi

# --- Find a free local port ---
free_port() {
    python3 -c 'import socket; s=socket.socket(); s.bind(("",0)); print(s.getsockname()[1]); s.close()'
}

# --- Cleanup: kill any port-forwards we started ---
PF_PIDS=()
cleanup() {
    for pid in "${PF_PIDS[@]+"${PF_PIDS[@]}"}"; do
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    done
}
trap cleanup EXIT

# --- Verdict system ---
SUM=()
hr(){ printf '\n%b===== %s =====%b\n' "$BOLD" "$1" "$NC"; }
v(){
    local level="$1" section="$2" msg="$3"
    SUM+=("$level|$section|$msg")
    case "$level" in
        PASS) printf '  %bPASS%b|%s|%s\n' "$GREEN" "$NC" "$section" "$msg" ;;
        FAIL) printf '  %bFAIL%b|%s|%s\n' "$RED" "$NC" "$section" "$msg" ;;
        WARN) printf '  %bWARN%b|%s|%s\n' "$YELLOW" "$NC" "$section" "$msg" ;;
        INFO) printf '  %bINFO%b|%s|%s\n' "$CYAN" "$NC" "$section" "$msg" ;;
    esac
}

# --- Azure storage helper ---
# Uses az storage blob commands with --auth-mode login (uses Azure AD / Workload Identity)
AZ_STORAGE_ARGS=""
_az_storage() {
    az storage blob "$@" --account-name "${STORAGE_ACCOUNT}" --auth-mode login 2>&1
}

# ============================================================
# REMOTE MODE LAUNCHER
# ============================================================
# When RUN_MODE=remote (and we're on the host, not inside the pod),
# launch an ephemeral pod in the namespace with the controller's SA,
# run sections 1-5 inside it, then run section 6 locally.
#
# The pod uses mcr.microsoft.com/azure-cli image (has bash, az, curl)
# and installs jq + nmap-ncat at startup for catalog and Kafka checks.

RUN_MODE="${RUN_MODE:-local}"

if [[ "$RUN_MODE" == "remote" && -z "${_PREFLIGHT_REMOTE:-}" ]]; then
    # Auto-detect controller SA if not set explicitly (naming convention: <cluster-id>-laminar)
    if [[ "$CONTROLLER_SA" == "laminar-controller" ]]; then
        DETECTED_SA=$($K get serviceaccounts -n "$NAMESPACE" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null \
            | tr ' ' '\n' | grep -E '^.+-laminar$' | head -1)
        [[ -n "$DETECTED_SA" ]] && CONTROLLER_SA="$DETECTED_SA"
    fi

    echo -e "${BOLD}Laminar CloudPrem Preflight — Azure (REMOTE MODE)${NC}"
    echo "Namespace: ${NAMESPACE}"
    [[ -n "$CONTEXT_FLAG" ]] && echo "Context:   $2"
    echo ""
    echo "Sections 1-5 will run inside namespace ${NAMESPACE} using SA ${CONTROLLER_SA}"
    echo "Section 6 (K8s RBAC) will run locally"
    echo ""

    # Create ConfigMap from this script
    SCRIPT_CM="preflight-script-$(date +%s)"
    $K create configmap "$SCRIPT_CM" -n "$NAMESPACE" \
        --from-file=preflight.sh="$(realpath "$0")" >/dev/null 2>&1
    if [[ $? -ne 0 ]]; then
        v FAIL remote "Cannot create ConfigMap in ${NAMESPACE} — check kubectl access"
        exit 1
    fi

    # Build env var JSON for the pod
    ENV_VARS='['
    for var in STORAGE_ACCOUNT CHECKPOINT_CONTAINER CHECKPOINT_PREFIX DATA_CONTAINER DATA_PREFIX \
               CATALOG_TYPE CATALOG_URL CATALOG_WAREHOUSE CATALOG_CLIENT_ID CATALOG_CLIENT_SECRET CATALOG_CREDENTIAL \
               SOURCE_TYPE KAFKA_BROKERS KAFKA_SECURITY_PROTOCOL KAFKA_SASL_MECHANISM KAFKA_SASL_USERNAME KAFKA_SASL_PASSWORD \
               KAFKA_TOPIC DLQ_TOPIC \
               CREDENTIAL_VENDING CONTROLLER_SA; do
        val="${!var:-}"
        if [[ -n "$val" ]]; then
            escaped_val=$(printf '%s' "$val" | sed 's/"/\\"/g')
            ENV_VARS="${ENV_VARS}{\"name\":\"${var}\",\"value\":\"${escaped_val}\"},"
        fi
    done
    # Marker: tells the script it's running inside the pod
    ENV_VARS="${ENV_VARS}{\"name\":\"_PREFLIGHT_REMOTE\",\"value\":\"1\"}]"

    POD_NAME="preflight-remote-$(date +%s)"

    # Auto-detect tolerations from existing pods in the namespace
    # (nodes often have taints like workspace-name, e6data-node-type)
    TOLERATIONS=$($K get pods -n "$NAMESPACE" -o jsonpath='{.items[0].spec.tolerations}' 2>/dev/null || echo '[]')
    [[ -z "$TOLERATIONS" || "$TOLERATIONS" == "null" ]] && TOLERATIONS='[]'

    # Build pod manifest as JSON (kubectl run --overrides doesn't apply tolerations or labels reliably)
    # The azure.workload.identity/use label triggers the WI webhook to inject federated token volume + env vars
    POD_JSON=$(cat <<ENDJSON
{
  "apiVersion": "v1",
  "kind": "Pod",
  "metadata": {
    "name": "${POD_NAME}",
    "namespace": "${NAMESPACE}",
    "labels": {
      "azure.workload.identity/use": "true"
    }
  },
  "spec": {
    "serviceAccountName": "${CONTROLLER_SA}",
    "tolerations": ${TOLERATIONS},
    "containers": [{
      "name": "preflight",
      "image": "mcr.microsoft.com/azure-cli:latest",
      "command": ["bash", "-c", "if [ -f \"\$AZURE_FEDERATED_TOKEN_FILE\" ]; then az login --service-principal -u \"\$AZURE_CLIENT_ID\" -t \"\$AZURE_TENANT_ID\" --federated-token \$(cat \"\$AZURE_FEDERATED_TOKEN_FILE\") --allow-no-subscriptions >/dev/null 2>&1; else az login --identity --allow-no-subscriptions >/dev/null 2>&1; fi; apk add --quiet jq nmap-ncat 2>/dev/null || yum install -y -q jq nmap-ncat >/dev/null 2>&1; bash /scripts/preflight.sh ${NAMESPACE}"],
      "env": ${ENV_VARS},
      "volumeMounts": [{"name": "script", "mountPath": "/scripts", "readOnly": true}]
    }],
    "volumes": [{"name": "script", "configMap": {"name": "${SCRIPT_CM}"}}],
    "restartPolicy": "Never"
  }
}
ENDJSON
)

    echo "Launching preflight pod ${POD_NAME}..."
    echo "(installing deps: ~15s, then checks run)"
    echo ""

    # Create pod via kubectl apply (ensures tolerations + WI labels are applied)
    echo "$POD_JSON" | $K apply -f - >/dev/null 2>&1

    # Wait for pod to complete, then capture logs
    $K wait --for=condition=Ready pod/"$POD_NAME" -n "$NAMESPACE" --timeout=60s >/dev/null 2>&1 || true
    # Stream logs until pod completes (restartPolicy=Never means it won't restart)
    REMOTE_OUTPUT=$($K logs -f "$POD_NAME" -n "$NAMESPACE" 2>&1) || true

    # Wait for pod to finish
    $K wait --for=jsonpath='{.status.phase}'=Succeeded pod/"$POD_NAME" -n "$NAMESPACE" --timeout=120s >/dev/null 2>&1 || \
    $K wait --for=jsonpath='{.status.phase}'=Failed pod/"$POD_NAME" -n "$NAMESPACE" --timeout=120s >/dev/null 2>&1 || true

    # Print remote output (sections 1-5)
    echo "$REMOTE_OUTPUT"

    # Cleanup pod
    $K delete pod "$POD_NAME" -n "$NAMESPACE" >/dev/null 2>&1 || true

    # Parse remote verdicts into SUM array
    while IFS= read -r line; do
        clean=$(echo "$line" | sed 's/\x1b\[[0-9;]*m//g' | sed 's/^  //')
        if echo "$clean" | grep -qE '^(PASS|FAIL|WARN|INFO)\|'; then
            SUM+=("$clean")
        fi
    done <<< "$REMOTE_OUTPUT"

    # --- Section 6: K8s RBAC (always runs locally) ---
    hr "6. Kubernetes RBAC (local)"

    if ! $K get namespace "$NAMESPACE" >/dev/null 2>&1; then
        v FAIL 6.0 "Cannot reach cluster or namespace '${NAMESPACE}' does not exist"
    else
        v PASS 6.0 "Namespace '${NAMESPACE}' exists"

        if [[ "$CONTROLLER_SA" == "laminar-controller" ]]; then
            DETECTED_SA=$($K get serviceaccounts -n "$NAMESPACE" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null \
                | tr ' ' '\n' | grep -E '^.+-laminar$' | head -1)
            if [[ -n "$DETECTED_SA" ]]; then
                CONTROLLER_SA="$DETECTED_SA"
                v INFO 6.1 "Auto-detected controller SA: ${CONTROLLER_SA}"
            fi
        fi

        if $K get serviceaccount "$CONTROLLER_SA" -n "$NAMESPACE" >/dev/null 2>&1; then
            v PASS 6.1 "Service account '${CONTROLLER_SA}' exists in namespace"
        else
            v FAIL 6.1 "Service account '${CONTROLLER_SA}' not found in '${NAMESPACE}'"
        fi

        SA_REF="system:serviceaccount:${NAMESPACE}:${CONTROLLER_SA}"

        # 6.2-6.4 ask "can the controller do X" (kubectl auth can-i --as), which needs permission to
        # impersonate service accounts here. Without it the answer is an error, not "no": report "not
        # checked" instead of a false FAIL (for example the read-only in-cluster Job).
        if ! $K auth can-i impersonate serviceaccounts -n "$NAMESPACE" >/dev/null 2>&1; then
            for c in 6.2 6.3 6.4; do
                v WARN $c "controller RBAC not checked: this identity can't impersonate service accounts in '${NAMESPACE}' (run as an identity that can, for example cluster-admin, before changing the controller's permissions)"
            done
        else
            MISSING_POD=""
            for verb in get list create delete deletecollection; do
                if [[ "$($K auth can-i $verb pod -n "$NAMESPACE" --as="$SA_REF" 2>/dev/null)" != "yes" ]]; then
                    MISSING_POD="$MISSING_POD $verb"
                fi
            done
            if [[ -z "$MISSING_POD" ]]; then
                v PASS 6.2 "Pod RBAC — controller SA can get/list/create/delete/deletecollection Pods"
            else
                v FAIL 6.2 "Pod RBAC — controller SA missing:${MISSING_POD}"
            fi

            MISSING_SVC=""
            for verb in get create patch delete; do
                if [[ "$($K auth can-i $verb service -n "$NAMESPACE" --as="$SA_REF" 2>/dev/null)" != "yes" ]]; then
                    MISSING_SVC="$MISSING_SVC $verb"
                fi
            done
            if [[ -z "$MISSING_SVC" ]]; then
                v PASS 6.3 "Service RBAC — controller SA can get/create/patch/delete Services"
            else
                v FAIL 6.3 "Service RBAC — controller SA missing:${MISSING_SVC}"
            fi

            MISSING_CM=""
            for verb in get create delete; do
                if [[ "$($K auth can-i $verb configmap -n "$NAMESPACE" --as="$SA_REF" 2>/dev/null)" != "yes" ]]; then
                    MISSING_CM="$MISSING_CM $verb"
                fi
            done
            if [[ -z "$MISSING_CM" ]]; then
                v PASS 6.4 "ConfigMap RBAC — controller SA can get/create/delete ConfigMaps"
            else
                v FAIL 6.4 "ConfigMap RBAC — controller SA missing:${MISSING_CM}"
            fi
        fi
    fi

    # Cleanup ConfigMap
    $K delete configmap "$SCRIPT_CM" -n "$NAMESPACE" >/dev/null 2>&1

    # --- Combined summary ---
    hr "SUMMARY"
    printf '%s\n' "${SUM[@]}" | while IFS='|' read -r lev sec msg; do printf "%-5s %-4s %s\n" "$lev" "$sec" "$msg"; done

    PASS_N=$(printf '%s\n' "${SUM[@]}" | grep -c '^PASS' || true)
    WARN_N=$(printf '%s\n' "${SUM[@]}" | grep -c '^WARN' || true)
    FAIL_N=$(printf '%s\n' "${SUM[@]}" | grep -c '^FAIL' || true)
    INFO_N=$(printf '%s\n' "${SUM[@]}" | grep -c '^INFO' || true)

    printf '\nPASS=%s WARN=%s FAIL=%s INFO=%s\n' "$PASS_N" "$WARN_N" "$FAIL_N" "$INFO_N"

    [[ -n "${RESULTS_FILE:-}" ]] && printf "%s\n" "${SUM[@]}" >"$RESULTS_FILE"

    printf '%s\n' "${SUM[@]}" | grep -q '^FAIL' && exit 1
    exit 0
fi

# ============================================================
# LOCAL MODE (default) — all checks run from this machine
# ============================================================

echo -e "${BOLD}Laminar CloudPrem Preflight — Azure${NC}"
echo "Namespace: ${NAMESPACE}"
[[ -n "$CONTEXT_FLAG" ]] && echo "Context:   $2"
echo "Mode:      ${RUN_MODE}"
echo ""


# ============================================================
# 1. Checkpoint Storage (SlateDB + Operator State)
# ============================================================
# Azure equivalent of S3 checkpoint bucket.
# Uses ADLS Gen2 (Azure Blob Storage with hierarchical namespace).
#
# Required Azure Storage actions (via RBAC role "Storage Blob Data Contributor"):
#   Microsoft.Storage/storageAccounts/blobServices/containers/blobs/read
#   Microsoft.Storage/storageAccounts/blobServices/containers/blobs/write
#   Microsoft.Storage/storageAccounts/blobServices/containers/blobs/delete
#   Microsoft.Storage/storageAccounts/blobServices/containers/blobs/move/action
#   Microsoft.Storage/storageAccounts/blobServices/containers/blobs/tags/read
#   Microsoft.Storage/storageAccounts/blobServices/containers/blobs/tags/write

hr "1. Checkpoint Storage"
[[ -n "${STORAGE_FROM_WORKSPACE:-}" ]] && v INFO 1.0 "storage not set and Laminar not enabled yet: testing the workspace storage Laminar uses by default (${STORAGE_FROM_WORKSPACE})"

if [[ -z "${STORAGE_ACCOUNT:-}" ]]; then
    v INFO 1.0 "STORAGE_ACCOUNT not set — skipping checkpoint storage checks"
elif [[ -z "${CHECKPOINT_CONTAINER:-}" ]]; then
    v INFO 1.0 "CHECKPOINT_CONTAINER not set — skipping checkpoint storage checks"
else
    # 1.1 Container exists and is accessible
    if az storage container show --name "$CHECKPOINT_CONTAINER" --account-name "$STORAGE_ACCOUNT" --auth-mode login >/dev/null 2>&1; then
        v PASS 1.1 "Container '${CHECKPOINT_CONTAINER}' in account '${STORAGE_ACCOUNT}' exists and is accessible"
    else
        v FAIL 1.1 "Container '${CHECKPOINT_CONTAINER}' in account '${STORAGE_ACCOUNT}' not accessible — check container name and RBAC role assignments"
    fi

    # Create a small test blob
    TEST_BODY=$(mktemp)
    echo "laminar-preflight-test" > "$TEST_BODY"
    TEST_BLOB="${CHECKPOINT_PREFIX}/preflight-test-$(date +%s).txt"

    # 1.2 Upload blob (PutBlob)
    if az storage blob upload --container-name "$CHECKPOINT_CONTAINER" --account-name "$STORAGE_ACCOUNT" \
        --name "$TEST_BLOB" --file "$TEST_BODY" --auth-mode login --overwrite >/dev/null 2>&1; then
        v PASS 1.2 "Blob upload on ${STORAGE_ACCOUNT}/${CHECKPOINT_CONTAINER}/${CHECKPOINT_PREFIX}/"
    else
        v FAIL 1.2 "Blob upload DENIED on ${STORAGE_ACCOUNT}/${CHECKPOINT_CONTAINER}/${CHECKPOINT_PREFIX}/ — SlateDB cannot write WAL, SST, or state files"
    fi

    # 1.3 Show blob (HeadBlob / GetProperties)
    if az storage blob show --container-name "$CHECKPOINT_CONTAINER" --account-name "$STORAGE_ACCOUNT" \
        --name "$TEST_BLOB" --auth-mode login >/dev/null 2>&1; then
        v PASS 1.3 "Blob properties on ${STORAGE_ACCOUNT}/${CHECKPOINT_CONTAINER}/${CHECKPOINT_PREFIX}/"
    else
        v FAIL 1.3 "Blob properties DENIED — SlateDB ownership check will fail"
    fi

    # 1.4 Download blob (GetBlob)
    GET_BODY=$(mktemp)
    if az storage blob download --container-name "$CHECKPOINT_CONTAINER" --account-name "$STORAGE_ACCOUNT" \
        --name "$TEST_BLOB" --file "$GET_BODY" --auth-mode login >/dev/null 2>&1; then
        v PASS 1.4 "Blob download on ${STORAGE_ACCOUNT}/${CHECKPOINT_CONTAINER}/${CHECKPOINT_PREFIX}/"
    else
        v FAIL 1.4 "Blob download DENIED — pipeline cannot recover state on restart"
    fi
    rm -f "$GET_BODY"

    # 1.5 List blobs (ListBlobs)
    if az storage blob list --container-name "$CHECKPOINT_CONTAINER" --account-name "$STORAGE_ACCOUNT" \
        --prefix "${CHECKPOINT_PREFIX}/" --num-results 1 --auth-mode login >/dev/null 2>&1; then
        v PASS 1.5 "Blob list on ${STORAGE_ACCOUNT}/${CHECKPOINT_CONTAINER}/${CHECKPOINT_PREFIX}/"
    else
        v FAIL 1.5 "Blob list DENIED — SlateDB cannot discover SST files or manifests"
    fi

    # 1.6 Delete blob
    if az storage blob delete --container-name "$CHECKPOINT_CONTAINER" --account-name "$STORAGE_ACCOUNT" \
        --name "$TEST_BLOB" --auth-mode login >/dev/null 2>&1; then
        v PASS 1.6 "Blob delete on ${STORAGE_ACCOUNT}/${CHECKPOINT_CONTAINER}/${CHECKPOINT_PREFIX}/"
    else
        v FAIL 1.6 "Blob delete DENIED — old checkpoint files will accumulate indefinitely"
    fi

    # 1.7 Block blob upload (multipart equivalent — Azure uses block blobs with staged blocks)
    BLOCK_BLOB="${CHECKPOINT_PREFIX}/preflight-block-test-$(date +%s).bin"
    # Create a small file and upload as block blob (az storage blob upload uses block blobs by default for files)
    BLOCK_BODY=$(mktemp)
    dd if=/dev/zero of="$BLOCK_BODY" bs=1024 count=64 2>/dev/null
    if az storage blob upload --container-name "$CHECKPOINT_CONTAINER" --account-name "$STORAGE_ACCOUNT" \
        --name "$BLOCK_BLOB" --file "$BLOCK_BODY" --type block --auth-mode login --overwrite >/dev/null 2>&1; then
        v PASS 1.7 "Block blob upload — large SST and state files can be written"
        az storage blob delete --container-name "$CHECKPOINT_CONTAINER" --account-name "$STORAGE_ACCOUNT" \
            --name "$BLOCK_BLOB" --auth-mode login >/dev/null 2>&1 || true
    else
        v FAIL 1.7 "Block blob upload DENIED — large SST files cannot be written"
    fi
    rm -f "$BLOCK_BODY"

    # 1.8 Conditional put (If-None-Match) — SlateDB leader election
    COND_BLOB="${CHECKPOINT_PREFIX}/preflight-conditional-test-$(date +%s).txt"
    COND_RESULT=$(az storage blob upload --container-name "$CHECKPOINT_CONTAINER" --account-name "$STORAGE_ACCOUNT" \
        --name "$COND_BLOB" --file "$TEST_BODY" --auth-mode login --if-none-match '*' 2>&1)
    COND_EXIT=$?
    if [[ $COND_EXIT -eq 0 ]]; then
        v PASS 1.8 "Conditional put (If-None-Match) supported — SlateDB leader election will work"
        az storage blob delete --container-name "$CHECKPOINT_CONTAINER" --account-name "$STORAGE_ACCOUNT" \
            --name "$COND_BLOB" --auth-mode login >/dev/null 2>&1 || true
    elif echo "$COND_RESULT" | grep -qi "BlobAlreadyExists\|ConditionNotMet\|412"; then
        v PASS 1.8 "Conditional put (If-None-Match) supported — SlateDB leader election will work"
    else
        v FAIL 1.8 "Conditional put (If-None-Match: *) not supported or denied — SlateDB leader election requires conditional writes. Error: $(echo "$COND_RESULT" | head -1 | cut -c1-200)"
    fi

    rm -f "$TEST_BODY"
fi


# ============================================================
# 2. Iceberg Data Storage
# ============================================================
# Azure ADLS Gen2 for Iceberg data files (Parquet, metadata, manifests).
# Same operations as section 1.
#
# Note: If using a REST catalog with credential vending / remote-signing,
# the engine role needs ZERO storage permissions on the data container —
# all writes use catalog-vended credentials. Failures become WARN.

hr "2. Iceberg Data Storage"

if [[ -z "${STORAGE_ACCOUNT:-}" ]]; then
    v INFO 2.0 "STORAGE_ACCOUNT not set — skipping Iceberg data storage checks"
elif [[ -z "${DATA_CONTAINER:-}" ]]; then
    v INFO 2.0 "DATA_CONTAINER not set — skipping Iceberg data storage checks"
else
    # When CREDENTIAL_VENDING=true, failures are WARN not FAIL
    DFAIL="FAIL"
    [[ "${CREDENTIAL_VENDING:-false}" == "true" ]] && DFAIL="WARN"

    # 2.1 Container exists
    if az storage container show --name "$DATA_CONTAINER" --account-name "$STORAGE_ACCOUNT" --auth-mode login >/dev/null 2>&1; then
        v PASS 2.1 "Container '${DATA_CONTAINER}' in account '${STORAGE_ACCOUNT}' exists and is accessible"
    else
        v FAIL 2.1 "Container '${DATA_CONTAINER}' in account '${STORAGE_ACCOUNT}' not accessible"
    fi

    # Create test blob
    DATA_TEST_BODY=$(mktemp)
    echo "laminar-preflight-data-test" > "$DATA_TEST_BODY"
    TEST_BLOB="${DATA_PREFIX}/preflight-test-$(date +%s).txt"

    # 2.2 Upload blob
    if az storage blob upload --container-name "$DATA_CONTAINER" --account-name "$STORAGE_ACCOUNT" \
        --name "$TEST_BLOB" --file "$DATA_TEST_BODY" --auth-mode login --overwrite >/dev/null 2>&1; then
        v PASS 2.2 "Blob upload on ${STORAGE_ACCOUNT}/${DATA_CONTAINER}/${DATA_PREFIX}/"
    else
        v $DFAIL 2.2 "Blob upload DENIED on ${STORAGE_ACCOUNT}/${DATA_CONTAINER}/${DATA_PREFIX}/$(
            [[ "$DFAIL" == "WARN" ]] && echo ' — OK if catalog handles writes via remote-signing' || echo ' — Iceberg data files cannot be written')"
    fi

    # 2.3 Show blob
    if az storage blob show --container-name "$DATA_CONTAINER" --account-name "$STORAGE_ACCOUNT" \
        --name "$TEST_BLOB" --auth-mode login >/dev/null 2>&1; then
        v PASS 2.3 "Blob properties on ${STORAGE_ACCOUNT}/${DATA_CONTAINER}/${DATA_PREFIX}/"
    else
        v $DFAIL 2.3 "Blob properties DENIED on ${STORAGE_ACCOUNT}/${DATA_CONTAINER}/${DATA_PREFIX}/$(
            [[ "$DFAIL" == "WARN" ]] && echo ' — OK if catalog handles writes via remote-signing' || echo ' — write confirmation after Iceberg commit will fail')"
    fi

    # 2.4 Download blob
    DATA_GET_BODY=$(mktemp)
    if az storage blob download --container-name "$DATA_CONTAINER" --account-name "$STORAGE_ACCOUNT" \
        --name "$TEST_BLOB" --file "$DATA_GET_BODY" --auth-mode login >/dev/null 2>&1; then
        v PASS 2.4 "Blob download on ${STORAGE_ACCOUNT}/${DATA_CONTAINER}/${DATA_PREFIX}/"
    else
        v $DFAIL 2.4 "Blob download DENIED on ${STORAGE_ACCOUNT}/${DATA_CONTAINER}/${DATA_PREFIX}/$(
            [[ "$DFAIL" == "WARN" ]] && echo ' — OK if catalog handles reads via remote-signing' || echo ' — table maintenance cannot read source files')"
    fi
    rm -f "$DATA_GET_BODY"

    # 2.5 List blobs
    if az storage blob list --container-name "$DATA_CONTAINER" --account-name "$STORAGE_ACCOUNT" \
        --prefix "${DATA_PREFIX}/" --num-results 1 --auth-mode login >/dev/null 2>&1; then
        v PASS 2.5 "Blob list on ${STORAGE_ACCOUNT}/${DATA_CONTAINER}/${DATA_PREFIX}/"
    else
        v $DFAIL 2.5 "Blob list DENIED on ${STORAGE_ACCOUNT}/${DATA_CONTAINER}/${DATA_PREFIX}/$(
            [[ "$DFAIL" == "WARN" ]] && echo ' — OK if catalog handles listing via remote-signing' || echo ' — orphan file scan will fail')"
    fi

    # 2.6 Delete blob
    if az storage blob delete --container-name "$DATA_CONTAINER" --account-name "$STORAGE_ACCOUNT" \
        --name "$TEST_BLOB" --auth-mode login >/dev/null 2>&1; then
        v PASS 2.6 "Blob delete on ${STORAGE_ACCOUNT}/${DATA_CONTAINER}/${DATA_PREFIX}/"
    else
        v $DFAIL 2.6 "Blob delete DENIED on ${STORAGE_ACCOUNT}/${DATA_CONTAINER}/${DATA_PREFIX}/$(
            [[ "$DFAIL" == "WARN" ]] && echo ' — OK if catalog handles deletes via remote-signing' || echo ' — expire_snapshots cannot clean up old files')"
    fi

    # 2.7 Block blob upload (multipart equivalent)
    BLOCK_BLOB="${DATA_PREFIX}/preflight-block-test-$(date +%s).bin"
    BLOCK_BODY=$(mktemp)
    dd if=/dev/zero of="$BLOCK_BODY" bs=1024 count=64 2>/dev/null
    if az storage blob upload --container-name "$DATA_CONTAINER" --account-name "$STORAGE_ACCOUNT" \
        --name "$BLOCK_BLOB" --file "$BLOCK_BODY" --type block --auth-mode login --overwrite >/dev/null 2>&1; then
        v PASS 2.7 "Block blob upload — Parquet data files can be written"
        az storage blob delete --container-name "$DATA_CONTAINER" --account-name "$STORAGE_ACCOUNT" \
            --name "$BLOCK_BLOB" --auth-mode login >/dev/null 2>&1 || true
    else
        v $DFAIL 2.7 "Block blob upload DENIED$(
            [[ "$DFAIL" == "WARN" ]] && echo ' — OK if catalog handles writes via remote-signing' || echo ' — Parquet data files cannot be written')"
    fi
    rm -f "$BLOCK_BODY"

    rm -f "$DATA_TEST_BODY"
fi


# ============================================================
# 3. Catalog Connectivity
# ============================================================

hr "3. Catalog Connectivity"

CATALOG_TYPE="${CATALOG_TYPE:-}"

if [[ -z "$CATALOG_TYPE" ]]; then
    v INFO 3.0 "CATALOG_TYPE not set — skipping catalog checks. Set to 'rest'"

elif [[ "$CATALOG_TYPE" == "rest" ]]; then
    if [[ -z "${CATALOG_URL:-}" ]]; then
        v FAIL 3.1 "CATALOG_URL not set — required for REST catalog checks"
    else
        # Auto port-forward for K8s-internal catalog URLs
        CATALOG_PF_PID=""
        ORIG_CATALOG_URL="$CATALOG_URL"
        if [[ -z "${_PREFLIGHT_REMOTE:-}" ]]; then
            CATALOG_HOST=$(echo "$CATALOG_URL" | sed -E 's|https?://([^/]+).*|\1|')
            CATALOG_HOST_NAME="${CATALOG_HOST%%:*}"
            CATALOG_HOST_PORT="${CATALOG_HOST##*:}"
            [[ "$CATALOG_HOST_PORT" == "$CATALOG_HOST_NAME" ]] && CATALOG_HOST_PORT="80"

            if echo "$CATALOG_HOST_NAME" | grep -qE '\.svc(\.cluster\.local)?$' || \
               ! echo "$CATALOG_HOST_NAME" | grep -q '\.'; then
                SVC_NAME="${CATALOG_HOST_NAME%%.*}"
                LOCAL_PORT=$(free_port)

                $K port-forward "svc/${SVC_NAME}" "${LOCAL_PORT}:${CATALOG_HOST_PORT}" -n "$NAMESPACE" &>/dev/null &
                CATALOG_PF_PID=$!
                PF_PIDS+=("$CATALOG_PF_PID")

                URL_PATH=$(echo "$CATALOG_URL" | sed -E 's|https?://[^/]+(.*)|\1|')
                PF_READY=false
                for _i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
                    if curl -sf --max-time 1 "http://localhost:${LOCAL_PORT}${URL_PATH}/v1/config" >/dev/null 2>&1; then
                        PF_READY=true
                        break
                    fi
                    sleep 1
                done

                if [[ "$PF_READY" == "true" ]]; then
                    CATALOG_URL="http://localhost:${LOCAL_PORT}${URL_PATH}"
                    v PASS 3.0 "Port-forward active: ${SVC_NAME}:${CATALOG_HOST_PORT} → localhost:${LOCAL_PORT}"
                elif kill -0 "$CATALOG_PF_PID" 2>/dev/null; then
                    CATALOG_URL="http://localhost:${LOCAL_PORT}${URL_PATH}"
                    v WARN 3.0 "Port-forward started but catalog not responding yet: ${SVC_NAME}:${CATALOG_HOST_PORT} → localhost:${LOCAL_PORT}"
                else
                    v FAIL 3.0 "Port-forward to ${SVC_NAME}:${CATALOG_HOST_PORT} failed — check service exists in ${NAMESPACE}"
                fi
            fi
        fi

        # Build credential
        CRED="${CATALOG_CREDENTIAL:-}"
        if [[ -z "$CRED" ]] && [[ -n "${CATALOG_CLIENT_ID:-}" ]] && [[ -n "${CATALOG_CLIENT_SECRET:-}" ]]; then
            CRED="${CATALOG_CLIENT_ID}:${CATALOG_CLIENT_SECRET}"
        fi

        CONFIG_URL="${CATALOG_URL}/v1/config"
        [[ -n "${CATALOG_WAREHOUSE:-}" ]] && CONFIG_URL="${CONFIG_URL}?warehouse=${CATALOG_WAREHOUSE}"

        # 3.1 Endpoint reachable (GET /v1/config)
        CONFIG_TMPFILE=$(mktemp)
        HTTP_CODE=$(curl -s -o "$CONFIG_TMPFILE" -w '%{http_code}' --max-time 10 "$CONFIG_URL" 2>/dev/null) || HTTP_CODE="000"
        CONFIG_BODY=$(cat "$CONFIG_TMPFILE" 2>/dev/null)
        rm -f "$CONFIG_TMPFILE"

        PREFIX_PATH=""
        if [[ "$HTTP_CODE" == "200" ]]; then
            CATALOG_PREFIX=$(echo "$CONFIG_BODY" | jq -r '.defaults.prefix // empty' 2>/dev/null)
            [[ -n "$CATALOG_PREFIX" ]] && PREFIX_PATH="/${CATALOG_PREFIX}"
            v PASS 3.1 "REST catalog reachable (local): GET /v1/config → 200${CATALOG_PREFIX:+ (prefix: ${CATALOG_PREFIX})}"
        elif [[ "$HTTP_CODE" == "400" ]]; then
            v FAIL 3.1 "REST catalog returned 400 on GET /v1/config — may need CATALOG_WAREHOUSE set"
        elif [[ "$HTTP_CODE" == "401" || "$HTTP_CODE" == "403" ]]; then
            v PASS 3.1 "REST catalog reachable (local, auth required): GET /v1/config → ${HTTP_CODE}"
        elif [[ "$HTTP_CODE" == "000" ]]; then
            v FAIL 3.1 "REST catalog unreachable (local): ${CATALOG_URL} — connection timeout or DNS failure"
        else
            v WARN 3.1 "REST catalog returned unexpected ${HTTP_CODE} on GET /v1/config"
        fi

        # 3.2 OAuth token exchange
        AUTH_HEADER=""
        ACCESS_TOKEN=""
        if [[ -z "$CRED" ]]; then
            v INFO 3.2 "No catalog credentials provided — testing without auth (OK for open catalogs like Lakekeeper)"
        else
            TOKEN_ENDPOINT=""
            if [[ -n "$CONFIG_BODY" ]]; then
                TOKEN_ENDPOINT=$(echo "$CONFIG_BODY" | jq -r '.overrides["oauth2-server-uri"] // empty' 2>/dev/null)
            fi
            [[ -z "$TOKEN_ENDPOINT" ]] && TOKEN_ENDPOINT="${CATALOG_URL}/v1/oauth/tokens"

            TOKEN_RESP=$(curl -sf --max-time 10 -X POST "$TOKEN_ENDPOINT" \
                -d "grant_type=client_credentials" \
                -d "client_id=${CRED%%:*}" \
                -d "client_secret=${CRED#*:}" \
                -H "Content-Type: application/x-www-form-urlencoded" 2>/dev/null || echo "ERROR")

            if echo "$TOKEN_RESP" | jq -e '.access_token' >/dev/null 2>&1; then
                ACCESS_TOKEN=$(echo "$TOKEN_RESP" | jq -r '.access_token')
                EXPIRES=$(echo "$TOKEN_RESP" | jq -r '.expires_in // "unknown"')
                AUTH_HEADER="Authorization: Bearer ${ACCESS_TOKEN}"
                v PASS 3.2 "OAuth token exchange succeeded (expires_in: ${EXPIRES}s)"
            elif [[ "$TOKEN_RESP" == "ERROR" ]]; then
                v FAIL 3.2 "OAuth token exchange failed — ${TOKEN_ENDPOINT} unreachable or rejected credentials"
            else
                v FAIL 3.2 "OAuth token exchange returned unexpected response: $(echo "$TOKEN_RESP" | head -1 | cut -c1-200)"
            fi
        fi

        CURL_AUTH_ARGS=()
        [[ -n "$AUTH_HEADER" ]] && CURL_AUTH_ARGS=(-H "$AUTH_HEADER")

        if [[ "$HTTP_CODE" == "000" ]]; then
            v INFO 3.3 "Skipping local CRUD checks — catalog not reachable from local machine (OK if using K8s-internal URL)"
        else
            # 3.3 List namespaces
            NS_URL="${CATALOG_URL}/v1${PREFIX_PATH}/namespaces"
            NS_RESP=$(curl -sf --max-time 10 "$NS_URL" ${CURL_AUTH_ARGS[@]+"${CURL_AUTH_ARGS[@]}"} 2>/dev/null || echo "ERROR")

            if echo "$NS_RESP" | jq -e '.namespaces' >/dev/null 2>&1; then
                NS_COUNT=$(echo "$NS_RESP" | jq '.namespaces | length')
                NS_NAMES=$(echo "$NS_RESP" | jq -r '[.namespaces[][0] // .namespaces[]] | .[0:5] | join(", ")' 2>/dev/null)
                v PASS 3.3 "List namespaces → ${NS_COUNT} namespace(s)${NS_NAMES:+ (${NS_NAMES})}"
            elif [[ "$NS_RESP" == "ERROR" ]]; then
                v FAIL 3.3 "List namespaces failed — ${AUTH_HEADER:+token may lack required scope}${AUTH_HEADER:-catalog may require auth (set CATALOG_CLIENT_ID/SECRET)}"
            else
                v FAIL 3.3 "List namespaces returned unexpected response: $(echo "$NS_RESP" | head -1 | cut -c1-150)"
            fi

            # 3.4 Create test namespace
            TEST_NS="laminar-preflight-$(date +%s)"
            CREATE_NS_RESP=$(curl -sf --max-time 10 -X POST "${CATALOG_URL}/v1${PREFIX_PATH}/namespaces" \
                ${CURL_AUTH_ARGS[@]+"${CURL_AUTH_ARGS[@]}"} \
                -H "Content-Type: application/json" \
                -d "{\"namespace\":[\"${TEST_NS}\"]}" 2>/dev/null || echo "ERROR")

            if echo "$CREATE_NS_RESP" | jq -e '.namespace' >/dev/null 2>&1; then
                v PASS 3.4 "Create namespace '${TEST_NS}' succeeded"
                NS_CREATED=true
            elif [[ "$CREATE_NS_RESP" == "ERROR" ]]; then
                v FAIL 3.4 "Create namespace failed — missing write permissions on catalog"
                NS_CREATED=false
            else
                v FAIL 3.4 "Create namespace returned unexpected response: $(echo "$CREATE_NS_RESP" | head -1 | cut -c1-150)"
                NS_CREATED=false
            fi

            # 3.5 List tables in test namespace
            if [[ "${NS_CREATED:-false}" == "true" ]]; then
                TBL_LIST_RESP=$(curl -sf --max-time 10 \
                    "${CATALOG_URL}/v1${PREFIX_PATH}/namespaces/${TEST_NS}/tables" \
                    ${CURL_AUTH_ARGS[@]+"${CURL_AUTH_ARGS[@]}"} 2>/dev/null || echo "ERROR")

                if echo "$TBL_LIST_RESP" | jq -e '.identifiers' >/dev/null 2>&1; then
                    v PASS 3.5 "List tables in '${TEST_NS}' succeeded"
                elif [[ "$TBL_LIST_RESP" == "ERROR" ]]; then
                    v FAIL 3.5 "List tables failed in '${TEST_NS}'"
                else
                    v FAIL 3.5 "List tables returned unexpected response: $(echo "$TBL_LIST_RESP" | head -1 | cut -c1-150)"
                fi

                # 3.6 Create test table
                TEST_TABLE="preflight_test"
                CREATE_TBL_RESP=$(curl -sf --max-time 10 -X POST \
                    "${CATALOG_URL}/v1${PREFIX_PATH}/namespaces/${TEST_NS}/tables" \
                    ${CURL_AUTH_ARGS[@]+"${CURL_AUTH_ARGS[@]}"} \
                    -H "Content-Type: application/json" \
                    -d '{"name":"preflight_test","schema":{"type":"struct","schema-id":0,"fields":[{"id":1,"name":"id","required":true,"type":"long"},{"id":2,"name":"data","required":false,"type":"string"}]}}' \
                    2>/dev/null || echo "ERROR")

                if echo "$CREATE_TBL_RESP" | jq -e '.metadata' >/dev/null 2>&1; then
                    v PASS 3.6 "Create table '${TEST_NS}.${TEST_TABLE}' succeeded"
                    TBL_CREATED=true
                elif [[ "$CREATE_TBL_RESP" == "ERROR" ]]; then
                    v FAIL 3.6 "Create table failed — may need storage permissions configured on the catalog side"
                    TBL_CREATED=false
                else
                    v FAIL 3.6 "Create table returned unexpected response: $(echo "$CREATE_TBL_RESP" | head -1 | cut -c1-150)"
                    TBL_CREATED=false
                fi

                # Cleanup
                if [[ "${TBL_CREATED:-false}" == "true" ]]; then
                    curl -sf --max-time 10 -X DELETE \
                        "${CATALOG_URL}/v1${PREFIX_PATH}/namespaces/${TEST_NS}/tables/${TEST_TABLE}" \
                        ${CURL_AUTH_ARGS[@]+"${CURL_AUTH_ARGS[@]}"} >/dev/null 2>&1 || true
                fi
                curl -sf --max-time 10 -X DELETE \
                    "${CATALOG_URL}/v1${PREFIX_PATH}/namespaces/${TEST_NS}" \
                    ${CURL_AUTH_ARGS[@]+"${CURL_AUTH_ARGS[@]}"} >/dev/null 2>&1 || true
                v INFO 3.9 "Cleaned up test namespace '${TEST_NS}'"
            else
                v INFO 3.5 "Skipping table checks — namespace creation failed"
            fi
        fi

        # Ephemeral pod probe — validates catalog reachable from inside the namespace
        if [[ -z "${_PREFLIGHT_REMOTE:-}" ]]; then
            PROBE_CONFIG_URL="${ORIG_CATALOG_URL}/v1/config"
            [[ -n "${CATALOG_WAREHOUSE:-}" ]] && PROBE_CONFIG_URL="${PROBE_CONFIG_URL}?warehouse=${CATALOG_WAREHOUSE}"

            PROBE_POD="preflight-catalog-probe-$(date +%s)"
            PROBE_RESULT=$($K run "$PROBE_POD" -n "$NAMESPACE" --rm -i --restart=Never \
                --image=docker.io/curlimages/curl:8.11.1@sha256:c1fe1679c34d9784c1b0d1e5f62ac0a79fca01fb6377cdd33e90473c6f9f9a69 --command -- \
                curl -s -o /dev/null -w '%{http_code}' --max-time 15 "$PROBE_CONFIG_URL" 2>/dev/null || echo "000")
            PROBE_HTTP=$(echo "$PROBE_RESULT" | grep -oE '^[0-9]{3}' | head -1)
            [[ -z "$PROBE_HTTP" ]] && PROBE_HTTP="000"

            if [[ "$PROBE_HTTP" == "200" ]]; then
                v PASS 3.10 "REST catalog reachable from namespace ${NAMESPACE} (ephemeral pod → ${PROBE_HTTP})"
            elif [[ "$PROBE_HTTP" == "401" || "$PROBE_HTTP" == "403" ]]; then
                v PASS 3.10 "REST catalog reachable from namespace ${NAMESPACE} (auth required, ${PROBE_HTTP})"
            elif [[ "$PROBE_HTTP" == "000" ]]; then
                v FAIL 3.10 "REST catalog unreachable from namespace ${NAMESPACE} — DNS, network policy, or egress rules blocking access"
            else
                v WARN 3.10 "REST catalog returned ${PROBE_HTTP} from namespace ${NAMESPACE}"
            fi
        fi
    fi
fi


# ============================================================
# 4. Kafka Source Connectivity
# ============================================================
# Identical to AWS — Kafka is cloud-agnostic.

hr "4. Kafka Source"

SOURCE_TYPE="${SOURCE_TYPE:-}"

if [[ "$SOURCE_TYPE" != "kafka" ]]; then
    v INFO 4.0 "SOURCE_TYPE not set to 'kafka' — skipping Kafka checks"
else
    # 4.0 Mandatory field validation
    MISSING_KAFKA=""
    [[ -z "${KAFKA_BROKERS:-}" ]] && MISSING_KAFKA="$MISSING_KAFKA KAFKA_BROKERS"
    [[ -z "${KAFKA_TOPIC:-}" ]] && MISSING_KAFKA="$MISSING_KAFKA KAFKA_TOPIC"
    if [[ -n "$MISSING_KAFKA" ]]; then
        v FAIL 4.0 "SOURCE_TYPE=kafka requires:${MISSING_KAFKA}"
    fi

    PROTO="${KAFKA_SECURITY_PROTOCOL:-PLAINTEXT}"
    if [[ "$PROTO" == "SASL_SSL" || "$PROTO" == "SASL_PLAINTEXT" ]]; then
        MISSING_SASL=""
        [[ -z "${KAFKA_SASL_MECHANISM:-}" ]] && MISSING_SASL="$MISSING_SASL KAFKA_SASL_MECHANISM"
        [[ -z "${KAFKA_SASL_USERNAME:-}" ]] && MISSING_SASL="$MISSING_SASL KAFKA_SASL_USERNAME"
        [[ -z "${KAFKA_SASL_PASSWORD:-}" ]] && MISSING_SASL="$MISSING_SASL KAFKA_SASL_PASSWORD"
        if [[ -n "$MISSING_SASL" ]]; then
            v FAIL 4.0 "SASL auth (${PROTO}) requires:${MISSING_SASL}"
        fi
    fi

    if [[ -n "${KAFKA_BROKERS:-}" ]]; then
        # 4.1 TLS/TCP connectivity to first broker
        FIRST_BROKER="${KAFKA_BROKERS%%,*}"
        BROKER_HOST="${FIRST_BROKER%%:*}"
        BROKER_PORT="${FIRST_BROKER##*:}"
        BROKER_PORT="${BROKER_PORT:-9092}"

        if [[ "$PROTO" == "SSL" || "$PROTO" == "SASL_SSL" ]]; then
            TLS_RESULT=$(echo | openssl s_client -connect "${BROKER_HOST}:${BROKER_PORT}" -servername "$BROKER_HOST" 2>&1 | head -20)
            if echo "$TLS_RESULT" | grep -q "BEGIN CERTIFICATE\|Verify return code: 0"; then
                v PASS 4.1 "TLS handshake to ${BROKER_HOST}:${BROKER_PORT} succeeded"
            elif echo "$TLS_RESULT" | grep -q "Connection refused\|connect:errno"; then
                v FAIL 4.1 "Cannot connect to ${BROKER_HOST}:${BROKER_PORT} — broker unreachable"
            else
                v FAIL 4.1 "TLS handshake to ${BROKER_HOST}:${BROKER_PORT} failed — $(echo "$TLS_RESULT" | grep -i 'error\|verify' | head -1 | cut -c1-150)"
            fi
        else
            if nc -z -w 5 "$BROKER_HOST" "$BROKER_PORT" 2>/dev/null; then
                v PASS 4.1 "TCP connectivity to ${BROKER_HOST}:${BROKER_PORT} succeeded"
            else
                v FAIL 4.1 "Cannot connect to ${BROKER_HOST}:${BROKER_PORT} — broker unreachable"
            fi
        fi

        # 4.2 Metadata fetch (requires kcat)
        if command -v kcat >/dev/null 2>&1 || command -v kafkacat >/dev/null 2>&1; then
            KCAT=$(command -v kcat 2>/dev/null || command -v kafkacat 2>/dev/null)
            KCAT_ARGS="-b ${KAFKA_BROKERS} -L -t __consumer_offsets -J"

            case "$PROTO" in
                SSL)        KCAT_ARGS="$KCAT_ARGS -X security.protocol=ssl" ;;
                SASL_SSL)   KCAT_ARGS="$KCAT_ARGS -X security.protocol=sasl_ssl -X sasl.mechanism=${KAFKA_SASL_MECHANISM:-PLAIN} -X sasl.username=${KAFKA_SASL_USERNAME:-} -X sasl.password=${KAFKA_SASL_PASSWORD:-}" ;;
                SASL_PLAINTEXT) KCAT_ARGS="$KCAT_ARGS -X security.protocol=sasl_plaintext -X sasl.mechanism=${KAFKA_SASL_MECHANISM:-PLAIN} -X sasl.username=${KAFKA_SASL_USERNAME:-} -X sasl.password=${KAFKA_SASL_PASSWORD:-}" ;;
            esac

            METADATA=$($KCAT $KCAT_ARGS 2>/dev/null | head -1)
            if echo "$METADATA" | jq -e '.brokers' >/dev/null 2>&1; then
                BROKER_COUNT=$(echo "$METADATA" | jq '.brokers | length')
                v PASS 4.2 "Kafka metadata fetch succeeded — ${BROKER_COUNT} broker(s)"
            else
                v FAIL 4.2 "Kafka metadata fetch failed — SASL/SSL handshake may have failed"
            fi
        else
            v INFO 4.2 "kcat/kafkacat not installed — skipping metadata fetch test. Install with: brew install kcat"
        fi

        # 4.3 Topic check
        if [[ -n "${KAFKA_TOPIC:-}" ]] && [[ -n "${KCAT:-}" ]]; then
            TOPIC_META=$($KCAT -b "${KAFKA_BROKERS}" -L -t "${KAFKA_TOPIC}" -J ${KCAT_ARGS##*-J} 2>/dev/null | head -1)
            if echo "$TOPIC_META" | jq -e ".topics[] | select(.topic==\"${KAFKA_TOPIC}\")" >/dev/null 2>&1; then
                PART_COUNT=$(echo "$TOPIC_META" | jq "[.topics[] | select(.topic==\"${KAFKA_TOPIC}\") | .partitions[]] | length")
                v PASS 4.3 "Topic '${KAFKA_TOPIC}' exists — ${PART_COUNT} partition(s)"
            else
                v FAIL 4.3 "Topic '${KAFKA_TOPIC}' not found or not readable"
            fi
        fi

        v INFO 4.4 "Note: broker advertised hostnames often differ from bootstrap addresses — verify they resolve from inside the pod"
    fi
fi


# ============================================================
# 5. Workload Identity
# ============================================================
# Azure doesn't have cross-account STS AssumeRole.
# Instead, verify Workload Identity federation is configured:
# the controller SA should have an azure.workload.identity/client-id annotation.

hr "5. Workload Identity"

if [[ -n "${_PREFLIGHT_REMOTE:-}" ]]; then
    # Inside the pod — check if we can get a token via Workload Identity
    if az account show >/dev/null 2>&1; then
        WI_ACCOUNT=$(az account show --query 'user.name' -o tsv 2>/dev/null)
        v PASS 5.1 "Workload Identity active — authenticated as ${WI_ACCOUNT}"
    else
        v FAIL 5.1 "Workload Identity not working — az login --identity failed. Check SA annotation and federated credential setup"
    fi
else
    # Local mode — check SA annotation
    WI_CLIENT_ID=$($K get serviceaccount "$CONTROLLER_SA" -n "$NAMESPACE" \
        -o jsonpath='{.metadata.annotations.azure\.workload\.identity/client-id}' 2>/dev/null)
    if [[ -n "$WI_CLIENT_ID" ]]; then
        v PASS 5.1 "Controller SA '${CONTROLLER_SA}' has Workload Identity annotation (client-id: ${WI_CLIENT_ID})"
    else
        v INFO 5.1 "Controller SA '${CONTROLLER_SA}' has no azure.workload.identity/client-id annotation — Workload Identity may not be configured (OK if using other auth)"
    fi
fi


# ============================================================
# 6. Kubernetes RBAC
# ============================================================
# Identical to AWS — K8s RBAC is cloud-agnostic.

hr "6. Kubernetes RBAC"

if [[ -n "${_PREFLIGHT_REMOTE:-}" ]]; then
    v INFO 6.0 "Skipping K8s RBAC inside remote pod — runs locally on host"

elif ! $K get namespace "$NAMESPACE" >/dev/null 2>&1; then
    v FAIL 6.0 "Cannot reach cluster or namespace '${NAMESPACE}' does not exist"
else
    v PASS 6.0 "Namespace '${NAMESPACE}' exists"

    # Auto-detect controller SA if not set explicitly (naming convention: <cluster-id>-laminar)
    if [[ "$CONTROLLER_SA" == "laminar-controller" ]]; then
        DETECTED_SA=$($K get serviceaccounts -n "$NAMESPACE" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null \
            | tr ' ' '\n' | grep -E '^.+-laminar$' | head -1)
        if [[ -n "$DETECTED_SA" ]]; then
            CONTROLLER_SA="$DETECTED_SA"
            v INFO 6.1 "Auto-detected controller SA: ${CONTROLLER_SA}"
        fi
    fi

    if $K get serviceaccount "$CONTROLLER_SA" -n "$NAMESPACE" >/dev/null 2>&1; then
        v PASS 6.1 "Service account '${CONTROLLER_SA}' exists in namespace"
    else
        v FAIL 6.1 "Service account '${CONTROLLER_SA}' not found in '${NAMESPACE}'"
    fi

    SA_REF="system:serviceaccount:${NAMESPACE}:${CONTROLLER_SA}"

    # 6.2-6.4 ask "can the controller do X" (kubectl auth can-i --as), which needs permission to
    # impersonate service accounts here. Without it the answer is an error, not "no": report "not
    # checked" instead of a false FAIL (for example the read-only in-cluster Job).
    if ! $K auth can-i impersonate serviceaccounts -n "$NAMESPACE" >/dev/null 2>&1; then
        for c in 6.2 6.3 6.4; do
            v WARN $c "controller RBAC not checked: this identity can't impersonate service accounts in '${NAMESPACE}' (run as an identity that can, for example cluster-admin, before changing the controller's permissions)"
        done
    else
        MISSING_POD=""
        for verb in get list create delete deletecollection; do
            if [[ "$($K auth can-i $verb pod -n "$NAMESPACE" --as="$SA_REF" 2>/dev/null)" != "yes" ]]; then
                MISSING_POD="$MISSING_POD $verb"
            fi
        done
        if [[ -z "$MISSING_POD" ]]; then
            v PASS 6.2 "Pod RBAC — controller SA can get/list/create/delete/deletecollection Pods"
        else
            v FAIL 6.2 "Pod RBAC — controller SA missing:${MISSING_POD}"
        fi

        MISSING_SVC=""
        for verb in get create patch delete; do
            if [[ "$($K auth can-i $verb service -n "$NAMESPACE" --as="$SA_REF" 2>/dev/null)" != "yes" ]]; then
                MISSING_SVC="$MISSING_SVC $verb"
            fi
        done
        if [[ -z "$MISSING_SVC" ]]; then
            v PASS 6.3 "Service RBAC — controller SA can get/create/patch/delete Services"
        else
            v FAIL 6.3 "Service RBAC — controller SA missing:${MISSING_SVC}"
        fi

        MISSING_CM=""
        for verb in get create delete; do
            if [[ "$($K auth can-i $verb configmap -n "$NAMESPACE" --as="$SA_REF" 2>/dev/null)" != "yes" ]]; then
                MISSING_CM="$MISSING_CM $verb"
            fi
        done
        if [[ -z "$MISSING_CM" ]]; then
            v PASS 6.4 "ConfigMap RBAC — controller SA can get/create/delete ConfigMaps"
        else
            v FAIL 6.4 "ConfigMap RBAC — controller SA missing:${MISSING_CM}"
        fi
    fi
fi


# ============================================================
# SUMMARY
# ============================================================
hr "SUMMARY"
printf '%s\n' "${SUM[@]}" | while IFS='|' read -r lev sec msg; do printf "%-5s %-4s %s\n" "$lev" "$sec" "$msg"; done

PASS_N=$(printf '%s\n' "${SUM[@]}" | grep -c '^PASS' || true)
WARN_N=$(printf '%s\n' "${SUM[@]}" | grep -c '^WARN' || true)
FAIL_N=$(printf '%s\n' "${SUM[@]}" | grep -c '^FAIL' || true)
INFO_N=$(printf '%s\n' "${SUM[@]}" | grep -c '^INFO' || true)

printf '\nPASS=%s WARN=%s FAIL=%s INFO=%s\n' "$PASS_N" "$WARN_N" "$FAIL_N" "$INFO_N"

[[ -n "${RESULTS_FILE:-}" ]] && printf "%s\n" "${SUM[@]}" >"$RESULTS_FILE"

printf '%s\n' "${SUM[@]}" | grep -q '^FAIL' && exit 1
exit 0
