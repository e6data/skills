#!/usr/bin/env bash
#
# Laminar CloudPrem Preflight Checks — AWS
#
# Read-only checks (except S3 write tests which create+delete a test file)
# to validate a customer's AWS environment is ready for Laminar before deploy.
#
# Output format: VERDICT|section|message
#   VERDICT is one of: PASS, FAIL, WARN, INFO
#
# Usage:
#   preflight-aws.sh <namespace> <region> [context]
#
# Auto-detected from laminar-config ConfigMap (env vars override if set):
#   CHECKPOINT_BUCKET        — S3 bucket for SlateDB + operator checkpoints
#   CHECKPOINT_PREFIX        — key prefix inside checkpoint bucket
#   DATA_BUCKET              — S3 bucket for Iceberg data files
#   DATA_PREFIX              — key prefix inside data bucket
#
# Optional env vars (enable connector-specific checks):
#   CREDENTIAL_VENDING       — "true" if REST catalog vends S3 credentials (remote-signing/access_delegation)
#                              When true: skips DATA_BUCKET direct S3 checks (engine doesn't use its own IAM)
#                              and instead validates vended credentials via catalog write test.
#                              When false/unset: DATA_BUCKET checks run (engine's SA needs direct S3 access)
#   (DATA_BUCKET and DATA_PREFIX are auto-detected — see above)
#   CATALOG_TYPE             — "rest" or "glue" (default: skip catalog checks)
#   CATALOG_URL              — REST catalog endpoint (required if CATALOG_TYPE=rest)
#   CATALOG_WAREHOUSE        — warehouse name for GET /v1/config (some catalogs require it, e.g. Lakekeeper)
#   CATALOG_CLIENT_ID        — OAuth client ID (required if CATALOG_TYPE=rest)
#   CATALOG_CLIENT_SECRET    — OAuth client secret (required if CATALOG_TYPE=rest)
#   CATALOG_CREDENTIAL       — "client_id:client_secret" format (alternative to separate ID/SECRET)
#   GLUE_DATABASE            — Glue database name (required if CATALOG_TYPE=glue)
#   GLUE_TABLE               — Glue table name to probe (optional, skips table-level check if unset)
#   GLUE_CATALOG_ID          — target account ID for cross-account Glue (optional)
#   GLUE_SCHEMA_REGISTRY     — Glue Schema Registry name (optional, enables schema registry checks)
#   SOURCE_TYPE              — "kafka" or "http" (default: skip source checks)
#   KAFKA_BROKERS            — bootstrap servers (required if SOURCE_TYPE=kafka)
#   KAFKA_SECURITY_PROTOCOL  — PLAINTEXT, SSL, SASL_SSL, SASL_PLAINTEXT (default: PLAINTEXT)
#   KAFKA_SASL_MECHANISM     — PLAIN, SCRAM-SHA-256, SCRAM-SHA-512 (required for SASL auth)
#   KAFKA_SASL_USERNAME      — SASL username (required for SASL auth)
#   KAFKA_SASL_PASSWORD      — SASL password (required for SASL auth)
#   KAFKA_TOPIC              — topic name (required if SOURCE_TYPE=kafka)
#   DLQ_TOPIC                — DLQ topic name (optional, checks produce permissions)
#   ASSUME_ROLE_ARN          — cross-account role to test STS AssumeRole (optional)
#   ASSUME_ROLE_EXTERNAL_ID  — external ID for AssumeRole (optional)
#   CONTROLLER_SA            — controller service account name (default: laminar-controller)
#   RUN_MODE                 — "local" (default) or "remote"
#                              local:  all checks run from your machine (uses your AWS creds)
#                              remote: sections 1-5 run inside an ephemeral pod in the namespace
#                                      using the controller's SA (gets IRSA/Pod Identity creds).
#                                      Section 6 (K8s RBAC) always runs locally.
#   RESULTS_FILE             — write verdicts to this file (for CI integration)
#
# Prerequisites: bash, kubectl, aws CLI, jq, curl, openssl (for TLS checks)
#   Remote mode uses amazon/aws-cli image (installs jq, nmap-ncat at startup)

set -u

# --- Load env file if present (same directory as script) ---
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [[ -f "${SCRIPT_DIR}/preflight-aws.env" ]]; then
    # shellcheck disable=SC1091
    source "${SCRIPT_DIR}/preflight-aws.env"
fi

# --- Args ---
if [[ $# -lt 2 ]]; then
    echo "Usage: $0 <namespace> <region> [context]"
    echo "Example: $0 my-workspace-ns us-east-1"
    exit 1
fi

NAMESPACE="$1"
REGION="$2"
CONTEXT_FLAG=""
[[ $# -ge 3 ]] && CONTEXT_FLAG="--context $3"

A="aws --region $REGION --output json"
K="kubectl $CONTEXT_FLAG"

# --- Auto-detect from laminar-config ConfigMap ---
# Parses checkpoint-url and object-store-url to extract bucket and prefix.
# Env vars override auto-detected values.
CONTROLLER_SA="${CONTROLLER_SA:-laminar-controller}"

LAMINAR_CM=$($K get configmap laminar-config -n "$NAMESPACE" -o yaml 2>/dev/null || true)
if [[ -n "$LAMINAR_CM" ]]; then
    # checkpoint-url: s3://bucket/prefix/
    _CKPT_URL=$(echo "$LAMINAR_CM" | grep 'checkpoint-url:' | awk '{print $2}' | head -1)
    if [[ -n "$_CKPT_URL" ]]; then
        _CKPT_BUCKET=$(echo "$_CKPT_URL" | sed 's|s3://||' | cut -d'/' -f1)
        _CKPT_PREFIX=$(echo "$_CKPT_URL" | sed 's|s3://[^/]*/||' | sed 's|/$||')
        CHECKPOINT_BUCKET="${CHECKPOINT_BUCKET:-$_CKPT_BUCKET}"
        CHECKPOINT_PREFIX="${CHECKPOINT_PREFIX:-$_CKPT_PREFIX}"
    fi

    # Iceberg data bucket from Lakekeeper warehouse config or object-store-url
    _OBJ_URL=$(echo "$LAMINAR_CM" | grep 'object-store-url:' | awk '{print $2}' | head -1)
    if [[ -n "$_OBJ_URL" ]]; then
        _DATA_BUCKET=$(echo "$_OBJ_URL" | sed 's|s3://||' | cut -d'/' -f1)
        _DATA_PREFIX=$(echo "$_OBJ_URL" | sed 's|s3://[^/]*/||' | sed 's|/$||')
        DATA_BUCKET="${DATA_BUCKET:-$_DATA_BUCKET}"
        DATA_PREFIX="${DATA_PREFIX:-$_DATA_PREFIX}"
    fi
fi

# --- e6data addition: before Laminar is enabled there is no laminar-config, so use the storage the operator
# will give Laminar by default: the workspace storageBackend (NamespaceConfig) + laminar/checkpoints/ and
# laminar/control-plane/ (e6-operator laminar_controller.go resolveStorageURLs). Values set by the user win.
if [[ -z "$LAMINAR_CM" && -z "${CHECKPOINT_BUCKET:-}${DATA_BUCKET:-}" ]]; then
    _SB=$($K get namespaceconfigs.e6data.io -n "$NAMESPACE" -o jsonpath='{.items[0].spec.storageBackend}' 2>/dev/null || true)
    if [[ "$_SB" =~ ^s3a?://([^/]+)/?(.*)$ ]]; then
        _SB_BUCKET="${BASH_REMATCH[1]}"; _SB_PREFIX="${BASH_REMATCH[2]%/}"
        CHECKPOINT_BUCKET="$_SB_BUCKET"; CHECKPOINT_PREFIX="${CHECKPOINT_PREFIX:-${_SB_PREFIX:+$_SB_PREFIX/}laminar/checkpoints}"
        DATA_BUCKET="$_SB_BUCKET";       DATA_PREFIX="${DATA_PREFIX:-${_SB_PREFIX:+$_SB_PREFIX/}laminar/control-plane}"
        STORAGE_FROM_WORKSPACE="s3://${CHECKPOINT_BUCKET}/${CHECKPOINT_PREFIX}/ and s3://${DATA_BUCKET}/${DATA_PREFIX}/"
    fi
fi

CHECKPOINT_PREFIX="${CHECKPOINT_PREFIX:-}"
DATA_PREFIX="${DATA_PREFIX:-}"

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

# ============================================================
# REMOTE MODE LAUNCHER
# ============================================================
# When RUN_MODE=remote (and we're on the host, not inside the pod),
# launch an ephemeral pod in the namespace with the controller's SA,
# run sections 1-5 inside it, then run section 6 locally.
#
# The pod uses amazon/aws-cli image (has bash, aws, curl) and installs
# jq + nmap-ncat at startup for catalog and Kafka checks.

RUN_MODE="${RUN_MODE:-local}"

if [[ "$RUN_MODE" == "remote" && -z "${_PREFLIGHT_REMOTE:-}" ]]; then
    # Auto-detect controller SA if not set explicitly (naming convention: <cluster-id>-laminar)
    if [[ "$CONTROLLER_SA" == "laminar-controller" ]]; then
        DETECTED_SA=$($K get serviceaccounts -n "$NAMESPACE" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null \
            | tr ' ' '\n' | grep -E '^.+-laminar$' | head -1)
        [[ -n "$DETECTED_SA" ]] && CONTROLLER_SA="$DETECTED_SA"
    fi

    echo -e "${BOLD}Laminar CloudPrem Preflight — AWS (REMOTE MODE)${NC}"
    echo "Namespace: ${NAMESPACE}"
    echo "Region:    ${REGION}"
    [[ -n "$CONTEXT_FLAG" ]] && echo "Context:   $3"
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
    for var in CHECKPOINT_BUCKET CHECKPOINT_PREFIX DATA_BUCKET DATA_PREFIX \
               CATALOG_TYPE CATALOG_URL CATALOG_WAREHOUSE CATALOG_CLIENT_ID CATALOG_CLIENT_SECRET CATALOG_CREDENTIAL \
               GLUE_DATABASE GLUE_TABLE GLUE_CATALOG_ID GLUE_SCHEMA_REGISTRY \
               SOURCE_TYPE KAFKA_BROKERS KAFKA_SECURITY_PROTOCOL KAFKA_SASL_MECHANISM KAFKA_SASL_USERNAME KAFKA_SASL_PASSWORD \
               KAFKA_TOPIC DLQ_TOPIC \
               ASSUME_ROLE_ARN ASSUME_ROLE_EXTERNAL_ID \
               CREDENTIAL_VENDING CONTROLLER_SA; do
        val="${!var:-}"
        if [[ -n "$val" ]]; then
            # Escape quotes in values
            escaped_val=$(printf '%s' "$val" | sed 's/"/\\"/g')
            ENV_VARS="${ENV_VARS}{\"name\":\"${var}\",\"value\":\"${escaped_val}\"},"
        fi
    done
    # Marker: tells the script it's running inside the pod (skip section 6, skip ephemeral probe)
    ENV_VARS="${ENV_VARS}{\"name\":\"_PREFLIGHT_REMOTE\",\"value\":\"1\"}]"

    POD_NAME="preflight-remote-$(date +%s)"
    OVERRIDES=$(cat <<ENDJSON
{
  "spec": {
    "serviceAccountName": "${CONTROLLER_SA}",
    "containers": [{
      "name": "preflight",
      "image": "amazon/aws-cli:latest",
      "command": ["bash", "-c", "yum install -y -q jq nmap-ncat >/dev/null 2>&1 && bash /scripts/preflight.sh ${NAMESPACE} ${REGION}"],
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

    # Run pod and capture output
    REMOTE_OUTPUT=$($K run "$POD_NAME" -n "$NAMESPACE" --rm -i --restart=Never \
        --image=amazon/aws-cli:latest \
        --overrides="$OVERRIDES" 2>&1) || true

    # Print remote output (sections 1-5)
    echo "$REMOTE_OUTPUT"

    # Parse remote verdicts into SUM array
    while IFS= read -r line; do
        # Match lines like "  PASS|1.1|message" (with or without ANSI colors)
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
    printf '%s\n' "${SUM[@]}" | awk -F'|' '{printf "%-5s %-4s %s\n",$1,$2,$3}'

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

echo -e "${BOLD}Laminar CloudPrem Preflight — AWS${NC}"
echo "Namespace: ${NAMESPACE}"
echo "Region:    ${REGION}"
[[ -n "$CONTEXT_FLAG" ]] && echo "Context:   $3"
echo "Mode:      ${RUN_MODE}"
echo ""

# ============================================================
# 1. Checkpoint Bucket (SlateDB + Operator State)
# ============================================================
# Code references:
#   SlateDB S3 ops: engine/crates/storage/database/slatedb/src/metrics/mod.rs:36-57
#   Conditional put (leader election): engine/crates/storage/database/slatedb/src/ownership.rs:145-186
#   Parquet state backend: engine/crates/kernel/streaming/state/src/parquet.rs:48-149
#   Multipart for large state: engine/crates/kernel/streaming/state/src/tables/expiring_time_key_map.rs:535
#   checkpoint_url config: engine/crates/shared/streaming/rpc/src/config.rs:239
#
# Required S3 actions:
#   s3:PutObject              — WAL flushes, SST files, operator state Parquet files
#   s3:GetObject              — SST reads, state recovery
#   s3:HeadObject             — manifest checks, ownership verification (conditional put coordination)
#   s3:DeleteObject            — GC of old WAL/SST/epoch files
#   s3:ListBucket             — SST scan, manifest discovery, state file listing
#   s3:CreateMultipartUpload  — large SST files, large operator state Parquet
#   s3:UploadPart             — multipart parts
#   s3:CompleteMultipartUpload — finalize multipart
#   s3:AbortMultipartUpload   — cleanup failed multipart
#
# S3 must support conditional puts (If-None-Match / If-Match) — native since 2024.
# SlateDB ownership.rs uses PutMode::Create (If-None-Match: *) for leader election.

hr "1. Checkpoint Bucket"
[[ -n "${STORAGE_FROM_WORKSPACE:-}" ]] && v INFO 1.0 "storage not set and Laminar not enabled yet: testing the workspace storage Laminar uses by default (${STORAGE_FROM_WORKSPACE})"

if [[ -z "${CHECKPOINT_BUCKET:-}" ]]; then
    v INFO 1.0 "CHECKPOINT_BUCKET not set — skipping checkpoint storage checks"
else
    # 1.1 Bucket exists and is accessible
    if $A s3api head-bucket --bucket "$CHECKPOINT_BUCKET" >/dev/null 2>&1; then
        v PASS 1.1 "Bucket s3://${CHECKPOINT_BUCKET} exists and is accessible"
    else
        v FAIL 1.1 "Bucket s3://${CHECKPOINT_BUCKET} not accessible — check bucket name, region, and IAM permissions"
    fi

    # Create a small test file for write tests
    TEST_BODY=$(mktemp)
    echo "laminar-preflight-test" > "$TEST_BODY"
    TEST_KEY="${CHECKPOINT_PREFIX}/preflight-test-$(date +%s).txt"

    # 1.2 PutObject
    if $A s3api put-object --bucket "$CHECKPOINT_BUCKET" --key "$TEST_KEY" --body "$TEST_BODY" >/dev/null 2>&1; then
        v PASS 1.2 "s3:PutObject on s3://${CHECKPOINT_BUCKET}/${CHECKPOINT_PREFIX}/"
    else
        v FAIL 1.2 "s3:PutObject DENIED on s3://${CHECKPOINT_BUCKET}/${CHECKPOINT_PREFIX}/ — SlateDB cannot write WAL, SST, or state files"
    fi

    # 1.3 HeadObject
    if $A s3api head-object --bucket "$CHECKPOINT_BUCKET" --key "$TEST_KEY" >/dev/null 2>&1; then
        v PASS 1.3 "s3:HeadObject on s3://${CHECKPOINT_BUCKET}/${CHECKPOINT_PREFIX}/"
    else
        v FAIL 1.3 "s3:HeadObject DENIED — SlateDB ownership check (leader election via conditional put) will fail at startup"
    fi

    # 1.4 GetObject
    GET_BODY=$(mktemp)
    if $A s3api get-object --bucket "$CHECKPOINT_BUCKET" --key "$TEST_KEY" "$GET_BODY" >/dev/null 2>&1; then
        v PASS 1.4 "s3:GetObject on s3://${CHECKPOINT_BUCKET}/${CHECKPOINT_PREFIX}/"
    else
        v FAIL 1.4 "s3:GetObject DENIED — pipeline cannot recover state on restart"
    fi
    rm -f "$GET_BODY"

    # 1.5 ListBucket (list objects under prefix)
    if $A s3api list-objects-v2 --bucket "$CHECKPOINT_BUCKET" --prefix "$CHECKPOINT_PREFIX/" --max-keys 1 >/dev/null 2>&1; then
        v PASS 1.5 "s3:ListBucket on s3://${CHECKPOINT_BUCKET}/${CHECKPOINT_PREFIX}/"
    else
        v FAIL 1.5 "s3:ListBucket DENIED — SlateDB cannot discover SST files or manifests"
    fi

    # 1.6 DeleteObject (cleanup test file)
    if $A s3api delete-object --bucket "$CHECKPOINT_BUCKET" --key "$TEST_KEY" >/dev/null 2>&1; then
        v PASS 1.6 "s3:DeleteObject on s3://${CHECKPOINT_BUCKET}/${CHECKPOINT_PREFIX}/"
    else
        v FAIL 1.6 "s3:DeleteObject DENIED — old checkpoint epochs and WAL files will accumulate indefinitely (storage leak)"
    fi

    # 1.7 Multipart upload test
    MPART_KEY="${CHECKPOINT_PREFIX}/preflight-multipart-test-$(date +%s).bin"
    UPLOAD_ID=$($A s3api create-multipart-upload --bucket "$CHECKPOINT_BUCKET" --key "$MPART_KEY" 2>/dev/null | jq -r '.UploadId // empty')
    if [[ -n "$UPLOAD_ID" ]]; then
        v PASS 1.7 "s3:CreateMultipartUpload on s3://${CHECKPOINT_BUCKET}/${CHECKPOINT_PREFIX}/"
        # Abort the test upload immediately
        $A s3api abort-multipart-upload --bucket "$CHECKPOINT_BUCKET" --key "$MPART_KEY" --upload-id "$UPLOAD_ID" >/dev/null 2>&1
        v PASS 1.8 "s3:AbortMultipartUpload — cleanup of incomplete multipart uploads works"
    else
        v FAIL 1.7 "s3:CreateMultipartUpload DENIED — large SST files and operator state Parquet files cannot be written"
        v FAIL 1.8 "s3:AbortMultipartUpload — skipped (CreateMultipartUpload failed)"
    fi

    # 1.9 Conditional put support (S3 feature since Aug 2024)
    COND_KEY="${CHECKPOINT_PREFIX}/preflight-conditional-test-$(date +%s).txt"
    COND_RESULT=$($A s3api put-object --bucket "$CHECKPOINT_BUCKET" --key "$COND_KEY" --body "$TEST_BODY" --if-none-match '*' 2>&1)
    COND_EXIT=$?
    if [[ $COND_EXIT -eq 0 ]]; then
        v PASS 1.9 "Conditional put (If-None-Match) supported — SlateDB leader election will work"
        $A s3api delete-object --bucket "$CHECKPOINT_BUCKET" --key "$COND_KEY" >/dev/null 2>&1
    elif echo "$COND_RESULT" | grep -q "PreconditionFailed\|412"; then
        # Object already exists — conditional put is working (it correctly rejected)
        v PASS 1.9 "Conditional put (If-None-Match) supported — SlateDB leader election will work"
    else
        v FAIL 1.9 "Conditional put (If-None-Match: *) not supported or denied — SlateDB ownership (leader election) requires S3 conditional writes (available since Aug 2024). Error: $(echo "$COND_RESULT" | head -1 | cut -c1-200)"
    fi

    rm -f "$TEST_BODY"
fi


# ============================================================
# 2. Iceberg Data Bucket
# ============================================================
# Code references:
#   Multipart write: engine/crates/storage/object-storage/object-store/src/service/writer/mod.rs:194-621
#   Two-phase staging: writer/mod.rs:208 (copy_if_not_exists), :525 (delete staging)
#   HeadObject confirmation: writer/mod.rs:334
#   Config: engine/crates/data/streaming/connectors/iceberg/src/config.rs:531-650
#   Maintenance delete: engine/crates/data/maintenance/core/src/snapshot_file_cleanup.rs:186
#   Compaction read: engine/crates/data/maintenance/src/executors/parquet_copy.rs:205-210
#
# Required S3 actions:
#   s3:PutObject              — metadata JSON, manifests, small data files, puffin sidecars
#   s3:GetObject              — compaction reads source files, snapshot cleanup reads manifests
#   s3:HeadObject             — write confirmation after every commit (verify size/ETag)
#   s3:DeleteObject            — staging cleanup, expire snapshots, compaction cleanup, abort
#   s3:ListBucket             — orphan file scan, delete_prefix, puffin index listing
#   s3:CreateMultipartUpload  — data files >= 8 MB (default chunk size)
#   s3:UploadPart             — 8 MB parts, up to 8 concurrent (default upload_concurrency)
#   s3:CompleteMultipartUpload — finalize data file
#   s3:AbortMultipartUpload   — cleanup failed writes
#   s3:ListMultipartUploadParts — resume/verify in-progress multipart
#
# Note: If using a REST catalog with credential vending (access_delegation),
# the engine role needs ZERO S3 permissions on the data bucket — all writes
# use the catalog's vended credentials. Only test this if NOT using credential vending.

hr "2. Iceberg Data Bucket"

if [[ -z "${DATA_BUCKET:-}" ]]; then
    v INFO 2.0 "DATA_BUCKET not set — skipping Iceberg data storage checks"
else
    # When CREDENTIAL_VENDING=true, the engine writes via catalog-signed credentials,
    # not its own IAM. Direct S3 failures are WARN (expected) not FAIL.
    # We still test to catch bucket-level issues (bucket policies, SCPs, VPC endpoints).
    DFAIL="FAIL"
    [[ "${CREDENTIAL_VENDING:-false}" == "true" ]] && DFAIL="WARN"

    # 2.1 Bucket exists
    if $A s3api head-bucket --bucket "$DATA_BUCKET" >/dev/null 2>&1; then
        v PASS 2.1 "Bucket s3://${DATA_BUCKET} exists and is accessible"
    else
        v FAIL 2.1 "Bucket s3://${DATA_BUCKET} not accessible"
    fi

    # Create a small test file
    DATA_TEST_BODY=$(mktemp)
    echo "laminar-preflight-data-test" > "$DATA_TEST_BODY"
    TEST_KEY="${DATA_PREFIX}/preflight-test-$(date +%s).txt"

    # 2.2 PutObject (write test file)
    if $A s3api put-object --bucket "$DATA_BUCKET" --key "$TEST_KEY" --body "$DATA_TEST_BODY" >/dev/null 2>&1; then
        v PASS 2.2 "s3:PutObject on s3://${DATA_BUCKET}/${DATA_PREFIX}/"
    else
        v $DFAIL 2.2 "s3:PutObject DENIED on s3://${DATA_BUCKET}/${DATA_PREFIX}/$(
            [[ "$DFAIL" == "WARN" ]] && echo ' — OK if catalog handles writes via remote-signing' || echo ' — Iceberg metadata and data files cannot be written')"
    fi

    # 2.3 HeadObject
    if $A s3api head-object --bucket "$DATA_BUCKET" --key "$TEST_KEY" >/dev/null 2>&1; then
        v PASS 2.3 "s3:HeadObject on s3://${DATA_BUCKET}/${DATA_PREFIX}/"
    else
        v $DFAIL 2.3 "s3:HeadObject DENIED on s3://${DATA_BUCKET}/${DATA_PREFIX}/$(
            [[ "$DFAIL" == "WARN" ]] && echo ' — OK if catalog handles writes via remote-signing' || echo ' — write confirmation after Iceberg commit will fail')"
    fi

    # 2.4 GetObject (read test file back)
    DATA_GET_BODY=$(mktemp)
    if $A s3api get-object --bucket "$DATA_BUCKET" --key "$TEST_KEY" "$DATA_GET_BODY" >/dev/null 2>&1; then
        v PASS 2.4 "s3:GetObject on s3://${DATA_BUCKET}/${DATA_PREFIX}/"
    else
        v $DFAIL 2.4 "s3:GetObject DENIED on s3://${DATA_BUCKET}/${DATA_PREFIX}/$(
            [[ "$DFAIL" == "WARN" ]] && echo ' — OK if catalog handles reads via remote-signing' || echo ' — table maintenance cannot read source files')"
    fi
    rm -f "$DATA_GET_BODY"

    # 2.5 ListBucket
    if $A s3api list-objects-v2 --bucket "$DATA_BUCKET" --prefix "$DATA_PREFIX/" --max-keys 1 >/dev/null 2>&1; then
        v PASS 2.5 "s3:ListBucket on s3://${DATA_BUCKET}/${DATA_PREFIX}/"
    else
        v $DFAIL 2.5 "s3:ListBucket DENIED on s3://${DATA_BUCKET}/${DATA_PREFIX}/$(
            [[ "$DFAIL" == "WARN" ]] && echo ' — OK if catalog handles listing via remote-signing' || echo ' — orphan file scan will fail')"
    fi

    # 2.6 DeleteObject (cleanup test file)
    if $A s3api delete-object --bucket "$DATA_BUCKET" --key "$TEST_KEY" >/dev/null 2>&1; then
        v PASS 2.6 "s3:DeleteObject on s3://${DATA_BUCKET}/${DATA_PREFIX}/"
    else
        v $DFAIL 2.6 "s3:DeleteObject DENIED on s3://${DATA_BUCKET}/${DATA_PREFIX}/$(
            [[ "$DFAIL" == "WARN" ]] && echo ' — OK if catalog handles deletes via remote-signing' || echo ' — expire_snapshots cannot clean up old files')"
    fi

    # 2.7 Multipart upload test (critical — Parquet writer uses multipart for files >= 8 MB)
    MPART_KEY="${DATA_PREFIX}/preflight-multipart-test-$(date +%s).bin"
    UPLOAD_ID=$($A s3api create-multipart-upload --bucket "$DATA_BUCKET" --key "$MPART_KEY" 2>/dev/null | jq -r '.UploadId // empty')
    if [[ -n "$UPLOAD_ID" ]]; then
        v PASS 2.7 "s3:CreateMultipartUpload — Parquet data files can be written (8 MB chunks, 8 concurrent parts)"
        $A s3api abort-multipart-upload --bucket "$DATA_BUCKET" --key "$MPART_KEY" --upload-id "$UPLOAD_ID" >/dev/null 2>&1
        v PASS 2.8 "s3:AbortMultipartUpload — failed write cleanup works"
    else
        v $DFAIL 2.7 "s3:CreateMultipartUpload DENIED on s3://${DATA_BUCKET}/${DATA_PREFIX}/$(
            [[ "$DFAIL" == "WARN" ]] && echo ' — OK if catalog handles writes via remote-signing' || echo ' — Parquet data files cannot be written')"
        v $DFAIL 2.8 "s3:AbortMultipartUpload — skipped (CreateMultipartUpload failed)"
    fi

    rm -f "$DATA_TEST_BODY"
fi


# ============================================================
# 3. Catalog Connectivity
# ============================================================

hr "3. Catalog Connectivity"

CATALOG_TYPE="${CATALOG_TYPE:-}"

if [[ -z "$CATALOG_TYPE" ]]; then
    v INFO 3.0 "CATALOG_TYPE not set — skipping catalog checks. Set to 'rest' or 'glue'"

# --- 3a. REST Catalog (Polaris / Lakekeeper / Horizon) ---
# Code references:
#   OAuth token exchange and REST calls go through e6-iceberg-rust RestCatalog
#   Credential format: Laminar sends client_secret only (no client_id) when
#   credential string has no colon — see memory: feedback_iceberg_rest_s3_auth.md
#
# Required endpoints:
#   POST <token_endpoint>     — OAuth client credentials exchange
#   GET  /v1/config           — catalog configuration (warehouse, overrides)
#   GET  /v1/namespaces       — list namespaces (validates auth scope)
#   POST /v1/namespaces/<ns>/tables — create table
#   GET  /v1/namespaces/<ns>/tables/<table> — load table (returns metadata + storage credentials if vending)
#   POST /v1/namespaces/<ns>/tables/<table> — commit (update table metadata pointer)

elif [[ "$CATALOG_TYPE" == "rest" ]]; then
    if [[ -z "${CATALOG_URL:-}" ]]; then
        v FAIL 3.1 "CATALOG_URL not set — required for REST catalog checks"
    else
        # Auto port-forward for K8s-internal catalog URLs
        # Detects URLs like http://laminar-lakekeeper:8181/catalog or http://svc.namespace.svc:8181/catalog
        # and sets up a local port-forward so the script can reach the catalog.
        CATALOG_PF_PID=""
        ORIG_CATALOG_URL="$CATALOG_URL"
        if [[ -z "${_PREFLIGHT_REMOTE:-}" ]]; then
            # Extract host:port from URL
            CATALOG_HOST=$(echo "$CATALOG_URL" | sed -E 's|https?://([^/]+).*|\1|')
            CATALOG_HOST_NAME="${CATALOG_HOST%%:*}"
            CATALOG_HOST_PORT="${CATALOG_HOST##*:}"
            [[ "$CATALOG_HOST_PORT" == "$CATALOG_HOST_NAME" ]] && CATALOG_HOST_PORT="80"

            # Check if it looks like a K8s service name (no dots, or ends in .svc/.svc.cluster.local)
            if echo "$CATALOG_HOST_NAME" | grep -qE '\.svc(\.cluster\.local)?$' || \
               ! echo "$CATALOG_HOST_NAME" | grep -q '\.'; then
                # It's a K8s-internal URL — set up port-forward
                # Determine the service name (strip namespace/svc suffixes)
                SVC_NAME="${CATALOG_HOST_NAME%%.*}"
                LOCAL_PORT=$(free_port)

                $K port-forward "svc/${SVC_NAME}" "${LOCAL_PORT}:${CATALOG_HOST_PORT}" -n "$NAMESPACE" &>/dev/null &
                CATALOG_PF_PID=$!
                PF_PIDS+=("$CATALOG_PF_PID")

                # Wait for port-forward to become ready (up to 15s)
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

        # Build credential — support both separate ID/SECRET and combined CREDENTIAL
        CRED="${CATALOG_CREDENTIAL:-}"
        if [[ -z "$CRED" ]] && [[ -n "${CATALOG_CLIENT_ID:-}" ]] && [[ -n "${CATALOG_CLIENT_SECRET:-}" ]]; then
            CRED="${CATALOG_CLIENT_ID}:${CATALOG_CLIENT_SECRET}"
        fi

        # Build config URL — some catalogs (Lakekeeper) require ?warehouse= param
        CONFIG_URL="${CATALOG_URL}/v1/config"
        [[ -n "${CATALOG_WAREHOUSE:-}" ]] && CONFIG_URL="${CONFIG_URL}?warehouse=${CATALOG_WAREHOUSE}"

        # --- Phase 1: Local checks (from wherever the script runs) ---

        # 3.1 Endpoint reachable locally (GET /v1/config)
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
            v FAIL 3.1 "REST catalog returned 400 on GET /v1/config — may need CATALOG_WAREHOUSE set (e.g. Lakekeeper requires ?warehouse=<name>)"
        elif [[ "$HTTP_CODE" == "401" || "$HTTP_CODE" == "403" ]]; then
            v PASS 3.1 "REST catalog reachable (local, auth required): GET /v1/config → ${HTTP_CODE}"
        elif [[ "$HTTP_CODE" == "000" ]]; then
            v FAIL 3.1 "REST catalog unreachable (local): ${CATALOG_URL} — connection timeout or DNS failure"
        else
            v WARN 3.1 "REST catalog returned unexpected ${HTTP_CODE} on GET /v1/config"
        fi

        # 3.2 OAuth token exchange (local)
        AUTH_HEADER=""
        ACCESS_TOKEN=""
        if [[ -z "$CRED" ]]; then
            v INFO 3.2 "No catalog credentials provided — testing without auth (OK for open catalogs like Lakekeeper)"
        else
            # Discover token endpoint from /v1/config response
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

        # Build curl auth args for local calls
        # Note: bash set -u treats empty arrays as unbound; use ${arr[@]+"${arr[@]}"} pattern
        CURL_AUTH_ARGS=()
        [[ -n "$AUTH_HEADER" ]] && CURL_AUTH_ARGS=(-H "$AUTH_HEADER")

        # CRUD checks (3.3–3.7) only run if the catalog is locally reachable.
        # If it's a K8s-internal URL (*.svc), local checks are expected to fail —
        # the in-namespace probe (3.8) will validate reachability from the cluster.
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

                # Cleanup: delete test table, then test namespace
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

        # --- Phase 2: In-namespace check (ephemeral pod) ---
        # Skip if already running inside a remote pod (_PREFLIGHT_REMOTE=1) —
        # checks 3.1-3.6 already ran from inside the namespace.
        # In local mode, this validates catalog reachability from the namespace.
        # Uses the original catalog URL (K8s-internal), not the port-forwarded one.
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

# --- 3b. Glue Catalog ---
# Code references:
#   All Glue calls: engine/crates/data/catalog/glue/src/api.rs
#   catalog_id helper: engine/crates/data/catalog/glue/src/service/mod.rs:74-76
#   Commit (UpdateTable with VersionId): engine/crates/data/catalog/glue/src/service/commit.rs
#
# Required Glue actions:
#   glue:GetDatabase       — namespace read, pre-check inside update operations (api.rs:562,399,684)
#   glue:GetDatabases      — list namespaces, connection validation probe (api.rs:596)
#   glue:CreateDatabase    — create namespace (api.rs:502)
#   glue:UpdateDatabase    — alter namespace (api.rs:436)
#   glue:DeleteDatabase    — drop namespace (api.rs:449)
#   glue:GetTable          — table read, pre-check inside commit (api.rs:619,684)
#   glue:GetTables         — list tables (api.rs:650)
#   glue:CreateTable       — auto-create Iceberg tables (api.rs:544)
#   glue:UpdateTable       — commit Iceberg snapshots with optimistic concurrency (api.rs:730)
#   glue:DeleteTable       — drop table (api.rs:465)
#
# NOT needed: GetTableVersion, GetTableVersions, DeleteTableVersion, BatchDeleteTableVersion
#   Laminar uses VersionId only as an optimistic concurrency token on UpdateTable,
#   not for version archiving/retrieval. (Unlike the preflight doc's original list.)

elif [[ "$CATALOG_TYPE" == "glue" ]]; then
    GLUE_ARGS=""
    [[ -n "${GLUE_CATALOG_ID:-}" ]] && GLUE_ARGS="--catalog-id $GLUE_CATALOG_ID"

    # 3.1 GetDatabases — connection probe (same as api.rs:596 uses for validation)
    DB_LIST=$($A glue get-databases $GLUE_ARGS --max-results 1 2>&1)
    if echo "$DB_LIST" | jq -e '.DatabaseList' >/dev/null 2>&1; then
        v PASS 3.1 "glue:GetDatabases — Glue API reachable${GLUE_CATALOG_ID:+ (catalog-id: $GLUE_CATALOG_ID)}"
    else
        v FAIL 3.1 "glue:GetDatabases DENIED — cannot list databases. Error: $(echo "$DB_LIST" | head -1 | cut -c1-200)"
    fi

    if [[ -n "${GLUE_DATABASE:-}" ]]; then
        # 3.2 GetDatabase
        DB_RESULT=$($A glue get-database $GLUE_ARGS --name "$GLUE_DATABASE" 2>&1)
        if echo "$DB_RESULT" | jq -e '.Database' >/dev/null 2>&1; then
            v PASS 3.2 "glue:GetDatabase — database '${GLUE_DATABASE}' exists"
        elif echo "$DB_RESULT" | grep -q "EntityNotFoundException"; then
            v WARN 3.2 "Database '${GLUE_DATABASE}' does not exist yet — Laminar will need glue:CreateDatabase to create it"
        else
            v FAIL 3.2 "glue:GetDatabase DENIED for '${GLUE_DATABASE}'. Error: $(echo "$DB_RESULT" | head -1 | cut -c1-200)"
        fi

        # 3.3 GetTables
        TBL_LIST=$($A glue get-tables $GLUE_ARGS --database-name "$GLUE_DATABASE" --max-results 1 2>&1)
        if echo "$TBL_LIST" | jq -e '.TableList' >/dev/null 2>&1; then
            v PASS 3.3 "glue:GetTables — can list tables in '${GLUE_DATABASE}'"
        else
            v FAIL 3.3 "glue:GetTables DENIED for '${GLUE_DATABASE}'. Error: $(echo "$TBL_LIST" | head -1 | cut -c1-200)"
        fi

        # 3.4 GetTable (if specific table provided)
        if [[ -n "${GLUE_TABLE:-}" ]]; then
            TBL_RESULT=$($A glue get-table $GLUE_ARGS --database-name "$GLUE_DATABASE" --name "$GLUE_TABLE" 2>&1)
            if echo "$TBL_RESULT" | jq -e '.Table' >/dev/null 2>&1; then
                v PASS 3.4 "glue:GetTable — table '${GLUE_DATABASE}.${GLUE_TABLE}' readable"
            elif echo "$TBL_RESULT" | grep -q "EntityNotFoundException"; then
                v INFO 3.4 "Table '${GLUE_DATABASE}.${GLUE_TABLE}' does not exist yet — will be auto-created"
            else
                v FAIL 3.4 "glue:GetTable DENIED for '${GLUE_DATABASE}.${GLUE_TABLE}'. Error: $(echo "$TBL_RESULT" | head -1 | cut -c1-200)"
            fi
        fi
    else
        v INFO 3.2 "GLUE_DATABASE not set — skipping database-level Glue permission checks"
    fi

    # 3.5 Glue Schema Registry (optional — only if Kafka source uses Glue for Avro deser)
    # Code references:
    #   GetRegistry: engine/crates/data/streaming/schema-registry/src/glue.rs:332 (connectivity probe)
    #   GetSchemaVersion: glue.rs:49,93,304 (resolve schema by UUID or by name)
    #   ListSchemaVersions: glue.rs:245 (schema evolution)
    #   AssumeRole: glue.rs:141-146 (optional, via role_arn config)
    if [[ -n "${GLUE_SCHEMA_REGISTRY:-}" ]]; then
        REG_RESULT=$($A glue get-registry --registry-id "RegistryName=${GLUE_SCHEMA_REGISTRY}" 2>&1)
        if echo "$REG_RESULT" | jq -e '.RegistryName' >/dev/null 2>&1; then
            v PASS 3.5 "glue:GetRegistry — schema registry '${GLUE_SCHEMA_REGISTRY}' accessible"
        elif echo "$REG_RESULT" | grep -q "EntityNotFoundException"; then
            v FAIL 3.5 "Schema registry '${GLUE_SCHEMA_REGISTRY}' not found"
        else
            v FAIL 3.5 "glue:GetRegistry DENIED. Error: $(echo "$REG_RESULT" | head -1 | cut -c1-200)"
        fi
    fi
fi


# ============================================================
# 4. Kafka Source Connectivity
# ============================================================
# Code references:
#   Consumer config: engine/crates/data/streaming/connectors/kafka/src/source/mod.rs:258-285
#   Manual commit: source/mod.rs:883 (enable.auto.commit=false, commit at checkpoint)
#   Metadata fetch: source/mod.rs:305, lib.rs:557
#   DLQ topic create: engine/crates/data/streaming/connectors/kafka/src/dead_letter.rs:256
#   DLQ producer: dead_letter.rs:95-131 (acks=all, enable.idempotence=true)
#   SSL/SASL config: lib.rs:898-949
#   MSK IAM: lib.rs OAUTHBEARER with generate_auth_token
#
# Required Kafka ACLs:
#   Source topic: Describe, Read
#   Consumer group: Describe, Read (group.id = laminar-{job_id}-{operator_id}-consumer)
#   DLQ topic: Create, Describe, Write (topic = {source_topic}.laminar-dlq.{pipeline_id})
#   For MSK IAM: kafka-cluster:Connect, DescribeTopic, ReadData, DescribeGroup,
#                AlterGroup, CreateTopic, WriteData

hr "4. Kafka Source"

SOURCE_TYPE="${SOURCE_TYPE:-}"

if [[ "$SOURCE_TYPE" != "kafka" ]]; then
    v INFO 4.0 "SOURCE_TYPE not set to 'kafka' — skipping Kafka checks"
else
    # 4.0 Mandatory field validation
    # From connector config (see freshworks-warpstream-plaintext.yaml):
    #   bootstrap_servers (KAFKA_BROKERS)     — mandatory
    #   topic (KAFKA_TOPIC)                   — mandatory
    #   authentication.sasl_config.protocol   — mandatory when SASL auth
    #   authentication.sasl_config.mechanism   — mandatory when SASL auth
    #   authentication.sasl_config.username    — mandatory when SASL auth
    #   authentication.sasl_config.password    — mandatory when SASL auth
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

    # Connectivity and metadata checks only if KAFKA_BROKERS is provided
    if [[ -n "${KAFKA_BROKERS:-}" ]]; then
        # 4.1 TLS connectivity to first broker
        FIRST_BROKER="${KAFKA_BROKERS%%,*}"
        BROKER_HOST="${FIRST_BROKER%%:*}"
        BROKER_PORT="${FIRST_BROKER##*:}"
        BROKER_PORT="${BROKER_PORT:-9092}"

        if [[ "$PROTO" == "SSL" || "$PROTO" == "SASL_SSL" ]]; then
            TLS_RESULT=$(echo | openssl s_client -connect "${BROKER_HOST}:${BROKER_PORT}" -servername "$BROKER_HOST" 2>&1 | head -20)
            if echo "$TLS_RESULT" | grep -q "BEGIN CERTIFICATE\|Verify return code: 0"; then
                v PASS 4.1 "TLS handshake to ${BROKER_HOST}:${BROKER_PORT} succeeded"
            elif echo "$TLS_RESULT" | grep -q "Connection refused\|connect:errno"; then
                v FAIL 4.1 "Cannot connect to ${BROKER_HOST}:${BROKER_PORT} — broker unreachable (firewall, VPC peering, security group)"
            else
                v FAIL 4.1 "TLS handshake to ${BROKER_HOST}:${BROKER_PORT} failed — $(echo "$TLS_RESULT" | grep -i 'error\|verify' | head -1 | cut -c1-150)"
            fi
        else
            # Plain TCP connectivity test
            if nc -z -w 5 "$BROKER_HOST" "$BROKER_PORT" 2>/dev/null; then
                v PASS 4.1 "TCP connectivity to ${BROKER_HOST}:${BROKER_PORT} succeeded"
            else
                v FAIL 4.1 "Cannot connect to ${BROKER_HOST}:${BROKER_PORT} — broker unreachable. SSL failures are silent (no error, just timeout)"
            fi
        fi

        # 4.2 Metadata fetch (requires kafka-metadata.sh or kcat)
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
                v FAIL 4.2 "Kafka metadata fetch failed — SASL/SSL handshake may have failed (check credentials and security protocol)"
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

        v INFO 4.4 "Note: broker advertised hostnames often differ from bootstrap addresses — verify they resolve from inside the pod, not just from this machine"
    fi
fi


# ============================================================
# 5. Cross-Account STS AssumeRole
# ============================================================
# Code references:
#   Iceberg sink: storageOptions.client.assume-role.arn
#   Schema registry: role_arn (glue.rs:141-146)
#   Kinesis source: client.assume-role.arn

hr "5. Cross-Account Roles"

if [[ -z "${ASSUME_ROLE_ARN:-}" ]]; then
    v INFO 5.0 "ASSUME_ROLE_ARN not set — skipping cross-account STS checks"
else
    ASSUME_ARGS="--role-arn $ASSUME_ROLE_ARN --role-session-name laminar-preflight"
    [[ -n "${ASSUME_ROLE_EXTERNAL_ID:-}" ]] && ASSUME_ARGS="$ASSUME_ARGS --external-id $ASSUME_ROLE_EXTERNAL_ID"

    ASSUME_RESULT=$(aws sts assume-role $ASSUME_ARGS 2>&1)
    if echo "$ASSUME_RESULT" | jq -e '.Credentials' >/dev/null 2>&1; then
        ASSUMED_ARN=$(echo "$ASSUME_RESULT" | jq -r '.AssumedRoleUser.Arn')
        v PASS 5.1 "sts:AssumeRole succeeded — assumed ${ASSUMED_ARN}"

        # Test assumed credentials can access resources
        ASSUMED_AK=$(echo "$ASSUME_RESULT" | jq -r '.Credentials.AccessKeyId')
        ASSUMED_SK=$(echo "$ASSUME_RESULT" | jq -r '.Credentials.SecretAccessKey')
        ASSUMED_ST=$(echo "$ASSUME_RESULT" | jq -r '.Credentials.SessionToken')

        # If DATA_BUCKET is set, test that the assumed role can access it
        if [[ -n "${DATA_BUCKET:-}" ]]; then
            if AWS_ACCESS_KEY_ID="$ASSUMED_AK" AWS_SECRET_ACCESS_KEY="$ASSUMED_SK" AWS_SESSION_TOKEN="$ASSUMED_ST" \
               $A s3api head-bucket --bucket "$DATA_BUCKET" 2>/dev/null; then
                v PASS 5.2 "Assumed role can access data bucket s3://${DATA_BUCKET}"
            else
                v FAIL 5.2 "Assumed role CANNOT access data bucket s3://${DATA_BUCKET} — the target role's IAM policy is missing S3 permissions"
            fi
        fi

        # If GLUE_DATABASE is set, test Glue access with assumed role
        if [[ -n "${GLUE_DATABASE:-}" ]]; then
            if AWS_ACCESS_KEY_ID="$ASSUMED_AK" AWS_SECRET_ACCESS_KEY="$ASSUMED_SK" AWS_SESSION_TOKEN="$ASSUMED_ST" \
               $A glue get-database --name "$GLUE_DATABASE" ${GLUE_CATALOG_ID:+--catalog-id $GLUE_CATALOG_ID} 2>/dev/null | jq -e '.Database' >/dev/null 2>&1; then
                v PASS 5.3 "Assumed role can access Glue database '${GLUE_DATABASE}'"
            else
                v FAIL 5.3 "Assumed role CANNOT access Glue database '${GLUE_DATABASE}' — misleading: error appears as AccessDenied on the resource, not cross-account"
            fi
        fi
    elif echo "$ASSUME_RESULT" | grep -q "is not authorized to perform sts:AssumeRole"; then
        v FAIL 5.1 "sts:AssumeRole DENIED — the target role's trust policy does not allow this identity. This is the most common misconfiguration"
    elif echo "$ASSUME_RESULT" | grep -q "provided external ID does not match"; then
        v FAIL 5.1 "External ID mismatch — the trust policy expects a different external ID than '${ASSUME_ROLE_EXTERNAL_ID:-<not set>}'"
    else
        v FAIL 5.1 "sts:AssumeRole failed: $(echo "$ASSUME_RESULT" | head -1 | cut -c1-200)"
    fi
fi


# ============================================================
# 6. Kubernetes RBAC
# ============================================================
# Code references:
#   Pod create/delete: engine/crates/kernel/streaming/controller/src/schedulers/kubernetes/mod.rs:318,403,432
#   Pod bulk delete: same file, delete_collection by label selector on pipeline stop
#   Service patch (SSA): same file, lines 326-368, server-side apply for HTTP source
#   Service delete: same file, cleanup_services
#   ConfigMap create: engine/crates/kernel/streaming/controller/src/maintenance_scheduler.rs:418
#   ConfigMap delete: same file, lines 441,794-810, cleanup after maintenance run
#   Unified worker pods: engine/crates/kernel/provisioner/kubernetes/src/lib.rs:426,478
#
# Required RBAC for controller service account:
#   Pods: get, list, create, delete, deletecollection — worker pod lifecycle + bulk cleanup on stop
#   Services: get, create, patch, delete — HTTP source ClusterIP (server-side apply)
#   ConfigMaps: get, create, delete — maintenance job configuration
#
# NOT needed: Secrets — controller does NOT create Secrets.
#   Secrets are pre-existing and referenced via envFrom.secretRef in pod templates.

hr "6. Kubernetes RBAC"

# Skip when running inside the remote pod — section 6 runs locally in the launcher
if [[ -n "${_PREFLIGHT_REMOTE:-}" ]]; then
    v INFO 6.0 "Skipping K8s RBAC inside remote pod — runs locally on host"

# Check if we can reach the cluster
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

    # Check controller service account exists
    if $K get serviceaccount "$CONTROLLER_SA" -n "$NAMESPACE" >/dev/null 2>&1; then
        v PASS 6.1 "Service account '${CONTROLLER_SA}' exists in namespace"
    else
        v FAIL 6.1 "Service account '${CONTROLLER_SA}' not found in '${NAMESPACE}' — controller cannot authenticate to K8s API"
    fi

    SA_REF="system:serviceaccount:${NAMESPACE}:${CONTROLLER_SA}"

    # Pod RBAC (worker lifecycle — the most critical)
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
            v PASS 6.2 "Pod RBAC — controller SA can get/list/create/delete/deletecollection Pods (worker + maintenance pod lifecycle)"
        else
            v FAIL 6.2 "Pod RBAC — controller SA missing:${MISSING_POD}. Controller cannot create worker pods or clean up stopped pipelines"
        fi

        # Service RBAC (HTTP source — uses server-side apply i.e. patch)
        MISSING_SVC=""
        for verb in get create patch delete; do
            if [[ "$($K auth can-i $verb service -n "$NAMESPACE" --as="$SA_REF" 2>/dev/null)" != "yes" ]]; then
                MISSING_SVC="$MISSING_SVC $verb"
            fi
        done
        if [[ -z "$MISSING_SVC" ]]; then
            v PASS 6.3 "Service RBAC — controller SA can get/create/patch/delete Services (HTTP source ClusterIP via server-side apply)"
        else
            v FAIL 6.3 "Service RBAC — controller SA missing:${MISSING_SVC}. HTTP source endpoint is unreachable (no ClusterIP Service created)"
        fi

        # ConfigMap RBAC (table maintenance job config)
        MISSING_CM=""
        for verb in get create delete; do
            if [[ "$($K auth can-i $verb configmap -n "$NAMESPACE" --as="$SA_REF" 2>/dev/null)" != "yes" ]]; then
                MISSING_CM="$MISSING_CM $verb"
            fi
        done
        if [[ -z "$MISSING_CM" ]]; then
            v PASS 6.4 "ConfigMap RBAC — controller SA can get/create/delete ConfigMaps (maintenance job configuration)"
        else
            v FAIL 6.4 "ConfigMap RBAC — controller SA missing:${MISSING_CM}. Table maintenance silently fails (ConfigMap for maintenance job can't be created)"
        fi
    fi
fi


# ============================================================
# SUMMARY
# ============================================================
hr "SUMMARY"
printf '%s\n' "${SUM[@]}" | awk -F'|' '{printf "%-5s %-4s %s\n",$1,$2,$3}'

PASS_N=$(printf '%s\n' "${SUM[@]}" | grep -c '^PASS' || true)
WARN_N=$(printf '%s\n' "${SUM[@]}" | grep -c '^WARN' || true)
FAIL_N=$(printf '%s\n' "${SUM[@]}" | grep -c '^FAIL' || true)
INFO_N=$(printf '%s\n' "${SUM[@]}" | grep -c '^INFO' || true)

printf '\nPASS=%s WARN=%s FAIL=%s INFO=%s\n' "$PASS_N" "$WARN_N" "$FAIL_N" "$INFO_N"

# Write results to file if requested (CI integration)
[[ -n "${RESULTS_FILE:-}" ]] && printf "%s\n" "${SUM[@]}" >"$RESULTS_FILE"

# Exit code: 1 = at least one FAIL, 0 = no FAILs (WARNs still need a look)
printf '%s\n' "${SUM[@]}" | grep -q '^FAIL' && exit 1
exit 0
