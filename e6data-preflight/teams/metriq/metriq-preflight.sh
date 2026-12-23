#!/usr/bin/env bash
# Metriq preflight for an In-VPC (CloudPrem) workspace on AWS or Azure.
#
# Run it after e6data is deployed and before Metriq is enabled. It runs the
# seven checks from the "In VPC deployment prerequisites" sheet, prints a JSON
# table {rows:[{row,status,check,details}], failed} like the infra
# prerequisites.sh, and exits non-zero when any check fails. WARN means "could
# not be verified" or "works with a limitation" and does not fail the run.
# Missing write access to the secret store is such a limitation: Metriq runs,
# but cannot save connector or user credentials. No LLM key is needed.
#
#   WORKSPACE_NAME=acme ./metriq-preflight.sh               read-only
#   WORKSPACE_NAME=acme PROBE=true ./metriq-preflight.sh    full check
#
# PROBE=true creates one pod for a minute or two and then deletes it. The pod
# runs as Metriq's service account on an arm64 workspace node, which is the only
# way to prove scheduling, the image pull, outbound access and real storage
# access. With Karpenter it may start a node. Without it those checks are WARN.
#
# Inputs (environment variables):
#   WORKSPACE_NAME      required; the workspace namespace
#   PROBE               true | false (default false)
#   FORMAT              json | table (default json)
#   RESULTS_FILE        also write each verdict to this path as
#                       VERDICT|row|message, like the infra preflight scripts
#   CONTEXT             kubectl context (default: the current one)
#   CLUSTER_NAME, REGION   default: read from the NamespaceConfig
#   SUBSCRIPTION        Azure subscription name or id (default: the az default)
#   METRIQ_SECRET_ID    Metriq's LLM secret: an AWS secret name or ARN, or an
#                       Azure Key Vault secret URI. Default: ORG_SECRET_ARN from
#                       the Metriq release or NamespaceConfig
#   CURL_IMAGE          image used by scheduled workflows (default:
#                       TRIGGER_CRON_JOB_IMAGE from the release, or the
#                       Metriq default)
#   PROBE_TIMEOUT       seconds to wait for the probe pod (default 420)
#
# Needs: kubectl, jq, and aws or az signed in to the customer's account.
# Secret values are never read and no credential is printed.
set -euo pipefail

PROBE=${PROBE:-false}
FORMAT=${FORMAT:-json}
PROBE_TIMEOUT=${PROBE_TIMEOUT:-420}
METRIQ_DEFAULT_CURL_IMAGE=docker.io/curlimages/curl:8.9.1@sha256:8addc281f0ea517409209f76832b6ddc2cabc3264feb1ebbec2a2521ffad24e4
# The secret name the CloudPrem installer's IAM policy is scoped to.
INSTALLER_SECRET_NAME=copilot-metriq-secret
export AWS_PAGER=''

C_ARM='arm64 node pool'
C_CGROUP='cgroup v2 on the nodes'
C_SECRET='Secret store access'
C_SECRET_NET='Secret store endpoint'
C_RBAC='Kubernetes permissions'
C_IMAGE='Scheduler image pull'
C_HF='Outbound huggingface.co'
C_PYPI='Outbound pypi.org and files.pythonhosted.org'
C_STORAGE='Storage permissions'
C_STORAGE_LIVE='Storage access from a pod'

rows=()
failed=0
probe_pod=''

# Row ids follow the infra preflight report, where 1.x and 2.x are theirs. A row
# can have more than one line. 3.0 means the checks themselves could not run.
row_id() { # check -> id
  case "$1" in
    "$C_ARM"|'arm64 scheduling') echo 3.1 ;;
    "$C_CGROUP") echo 3.2 ;;
    "$C_SECRET"|'LLM secret setting') echo 3.3 ;;
    "$C_STORAGE") echo 3.4 ;;
    "$C_RBAC") echo 3.5 ;;
    "$C_IMAGE") echo 3.6 ;;
    "$C_HF") echo 3.7 ;;
    "$C_PYPI") echo 3.8 ;;
    "$C_SECRET_NET") echo 3.9 ;;
    "$C_STORAGE_LIVE") echo 3.10 ;;
    *) echo 3.0 ;;
  esac
}

add() { # status check details
  rows+=("$(jq -cn --arg r "$(row_id "$2")" --arg s "$1" --arg c "$2" --arg d "$3" '{row:$r, status:$s, check:$c, details:$d}')")
  if [ "$1" = FAIL ]; then failed=1; fi
}
log() { echo "metriq-preflight: $*" >&2; }
oneline() { tr '\n' ' ' <<<"$1" | cut -c1-300; }
kube() { kubectl ${CONTEXT:+--context "$CONTEXT"} --request-timeout=30s "$@"; }

finish() {
  local out
  out=$(printf '%s\n' ${rows[@]+"${rows[@]}"} | jq -s '{rows: ., failed: (map(select(.status=="FAIL")) | length)}')
  if [ "$FORMAT" = table ]; then
    jq -r '.rows[] | "\(.status)\t\(.row)\t\(.check)\t\(.details)"' <<<"$out" |
      awk -F '\t' '{printf "%-5s %-4s %-45s %s\n", $1, $2, $3, $4}'
    jq -r '"\n\(.failed) failed, \([.rows[] | select(.status=="WARN")] | length) warnings"' <<<"$out"
  else
    echo "$out"
  fi
  if [ -n "${RESULTS_FILE:-}" ]; then
    jq -r '.rows[] | "\(.status)|\(.row)|\("\(.check): \(.details)" | gsub("[\\r\\n]+"; " ") | gsub("\\|"; "/"))"' <<<"$out" >"$RESULTS_FILE" ||
      log "could not write RESULTS_FILE $RESULTS_FILE"
  fi
  exit "$failed"
}

cleanup() {
  [ -n "$probe_pod" ] || return 0
  kube delete pod "$probe_pod" -n "$WORKSPACE_NAME" --ignore-not-found --wait=false >/dev/null 2>&1 ||
    log "could not delete pod $probe_pod in $WORKSPACE_NAME; delete it by hand"
  probe_pod=''
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# --- Inputs ------------------------------------------------------------------

load_workspace() {
  local tool err
  if ! command -v jq >/dev/null; then echo 'jq is not installed' >&2; exit 2; fi
  if ! command -v kubectl >/dev/null; then add FAIL 'Tool kubectl' 'Not installed.'; finish; fi
  if [ -z "${WORKSPACE_NAME:-}" ]; then add FAIL 'Input WORKSPACE_NAME' 'Empty. Set it to the workspace namespace.'; finish; fi

  if ! nsc=$(kube get namespaceconfigs.e6data.io -n "$WORKSPACE_NAME" -o json 2>&1); then
    add FAIL 'Workspace' "Cannot read the NamespaceConfig in $WORKSPACE_NAME: $(oneline "$nsc")"; finish
  fi
  nsc=$(jq -c '.items[0] // empty | .spec' <<<"$nsc")
  if [ -z "$nsc" ]; then add FAIL 'Workspace' "No NamespaceConfig in $WORKSPACE_NAME. Deploy e6data first."; finish; fi

  # Metriq's settings come from the release that Enable would pick: the highest
  # version with product metriq. Release settings win over commonEnvVars.
  release_env='{}'
  if err=$(kube get releasemanagers.e6data.io -n "$WORKSPACE_NAME" -o json 2>/dev/null); then
    release_env=$(jq -c '
      [.items[] | select(.spec.product=="metriq")]
      | sort_by(.spec.version // "" | ltrimstr("v") | [splits("[.+-]")] | map(tonumber? // 0)) | last
      | (.spec.metriq.worker.environmentVariables // {}) + (.spec.metriq.gateway.environmentVariables // {})' <<<"$err")
  fi

  CLOUD=$(jq -r '.cloud // "" | ascii_upcase' <<<"$nsc")
  case "$CLOUD" in
    AWS) tool=aws ;;
    AZURE) tool=az ;;
    *) add FAIL 'Workspace' "Cloud '$CLOUD' is not supported by this check (AWS or AZURE)."; finish ;;
  esac
  if ! command -v "$tool" >/dev/null; then add FAIL "Tool $tool" 'Not installed.'; finish; fi

  CLUSTER_NAME=${CLUSTER_NAME:-$(jq -r '.clusterName // ""' <<<"$nsc")}
  REGION=${REGION:-$(jq -r '.region // ""' <<<"$nsc")}
  SA=$(jq -r '.serviceAccounts.metriq // "" | if . == "" then "e6data-metriq" else . end' <<<"$nsc")
  NODEPOOL=$(jq -r '.karpenterNodePool // ""' <<<"$nsc")
  S3_ENDPOINT=$(jq -r '.s3Endpoint // "" | rtrimstr("/")' <<<"$nsc")
  SECRET_ID=${METRIQ_SECRET_ID:-$(setting ORG_SECRET_ARN)}
  CONNECTORS_ID=$(setting CONNECTORS_SECRET_ARN)
  CURL_IMAGE=${CURL_IMAGE:-$(setting TRIGGER_CRON_JOB_IMAGE)}
  CURL_IMAGE=${CURL_IMAGE:-$METRIQ_DEFAULT_CURL_IMAGE}

  # scheme://bucket[/prefix] on AWS, scheme://container@account.host[/prefix] on Azure.
  local backend rest
  backend=$(jq -r '.storageBackend // ""' <<<"$nsc")
  rest=${backend#*://}; rest=${rest%/}
  STORAGE_HOST=${rest%%/*}
  STORAGE_PREFIX=''
  if [[ "$rest" == */* ]]; then STORAGE_PREFIX="${rest#*/}/"; fi

  sa_json=$(kube get serviceaccount "$SA" -n "$WORKSPACE_NAME" -o json 2>/dev/null || true)
}

setting() { # name -> value Metriq's pods would get, empty when unset
  jq -rn --arg k "$1" --argjson r "$release_env" --argjson n "$nsc" '$r[$k] // $n.commonEnvVars[$k] // ""'
}

# --- 1 and 2: nodes ----------------------------------------------------------

check_nodes() {
  local nodes selected count pool archs os bad unknown names
  # Nodes Metriq's pods may use: they match the workspace nodeSelector and
  # Karpenter pool, and the workspace tolerations cover their taints.
  selected='[]'
  if nodes=$(kube get nodes -o json 2>/dev/null); then
    selected=$(jq -c --argjson nsc "$nsc" --arg pool "$NODEPOOL" '
      def tolerated($t): any($nsc.tolerations[]?;
        ((.effect // "") == "" or .effect == $t.effect) and
        (if (.operator // "Equal") == "Exists" then ((.key // "") == "" or .key == $t.key)
         else .key == $t.key and (.value // "") == ($t.value // "") end));
      [.items[]
       | .metadata.labels as $l
       | select(all(($nsc.nodeSelector // {}) | to_entries[]; $l[.key] == .value))
       | select($pool == "" or $l["karpenter.sh/nodepool"] == $pool)
       | select(.spec.unschedulable != true)
       | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))
       | select(all(.spec.taints[]? | select(.effect != "PreferNoSchedule"); tolerated(.)))
       | {name: .metadata.name, arch: $l["kubernetes.io/arch"], os: .status.nodeInfo.osImage}]' <<<"$nodes")
  else
    add WARN "$C_ARM" 'Cannot list nodes with these credentials.'
    add WARN "$C_CGROUP" 'Cannot list nodes with these credentials.'
    return
  fi

  count=$(jq '[.[] | select(.arch=="arm64")] | length' <<<"$selected")
  archs=''
  if [ -n "$NODEPOOL" ] && pool=$(kube get nodepools.karpenter.sh "$NODEPOOL" -o json 2>/dev/null); then
    archs=$(jq -r '
      [.spec.template.spec.requirements[]? | select(.key=="kubernetes.io/arch")] as $r
      | ["amd64","arm64"]
      | map(select(. as $a | all($r[];
          if .operator=="In" then (.values | index($a)) != null
          elif .operator=="NotIn" then (.values | index($a)) == null
          else .operator != "DoesNotExist" end)))
      | join(" ")' <<<"$pool")
  fi

  if [[ " $archs " == *' arm64 '* ]]; then
    if [[ " $archs " == *' amd64 '* ]]; then
      add WARN "$C_ARM" "NodePool $NODEPOOL allows arm64 and amd64. On an amd64 node the Metriq sandbox runs without its syscall filter. Restrict kubernetes.io/arch to arm64."
    else
      add PASS "$C_ARM" "NodePool $NODEPOOL provisions arm64 nodes ($count Ready now)."
    fi
  elif [ "$count" -gt 0 ]; then
    if [ "$(jq '[.[] | select(.arch!="arm64")] | length' <<<"$selected")" -gt 0 ]; then
      add WARN "$C_ARM" "$count arm64 node(s) are Ready, but the workspace also has nodes of another architecture. On those the Metriq sandbox runs without its syscall filter."
    else
      add PASS "$C_ARM" "$count arm64 node(s) Ready for this workspace."
    fi
  elif [ -n "$archs" ]; then
    add FAIL "$C_ARM" "NodePool $NODEPOOL only allows $archs. Add arm64 to kubernetes.io/arch; the Metriq sandbox is supported on arm64 only."
  else
    add FAIL "$C_ARM" 'No Ready arm64 node matches the workspace nodeSelector and tolerations, and no Karpenter NodePool was found that can provision one.'
  fi

  if [ "$PROBE" = true ]; then return; fi # the probe reads the node itself
  selected=$(jq -c 'map(select(.arch=="arm64"))' <<<"$selected")
  # "Amazon Linux 2" boots cgroup v1 on EKS; the others listed boot v2.
  bad=$(jq -r '[.[] | select(.os | test("^Amazon Linux 2( |$)")) | .name] | join(", ")' <<<"$selected")
  unknown=$(jq -r '[.[] | select(.os | test("^(Amazon Linux 2( |$)|Amazon Linux 2023|Ubuntu 2[2-9]|Bottlerocket|(Microsoft )?Azure Linux 3)") | not) | .os] | unique | join(", ")' <<<"$selected")
  os=$(jq -r '[.[].os] | unique | join(", ")' <<<"$selected")
  names=$(jq length <<<"$selected")
  if [ "$names" -eq 0 ]; then
    add WARN "$C_CGROUP" 'No arm64 workspace node is running to inspect. Run with PROBE=true.'
  elif [ -n "$bad" ]; then
    add FAIL "$C_CGROUP" "Amazon Linux 2 uses cgroup v1 on: $bad. Use Amazon Linux 2023."
  elif [ -n "$unknown" ]; then
    add WARN "$C_CGROUP" "Cannot tell from the node image ($unknown). Run with PROBE=true."
  else
    add PASS "$C_CGROUP" "$os uses cgroup v2 by default. PROBE=true confirms it on the node."
  fi
}

# --- 3 and 7: cloud identity, secrets and storage ----------------------------

aws_role() { # prints the role ARN bound to Metriq's service account
  local id arn
  if [ -n "$CLUSTER_NAME" ]; then
    id=$(aws eks list-pod-identity-associations --cluster-name "$CLUSTER_NAME" --region "$REGION" --namespace "$WORKSPACE_NAME" \
      --service-account "$SA" --query 'associations[0].associationId' --output text) || return 1
    if [ -n "$id" ] && [ "$id" != None ]; then
      aws eks describe-pod-identity-association --cluster-name "$CLUSTER_NAME" --region "$REGION" --association-id "$id" \
        --query association.roleArn --output text
      return
    fi
  fi
  arn=$(jq -r '.metadata.annotations["eks.amazonaws.com/role-arn"] // ""' <<<"${sa_json:-null}")
  echo "$arn"
}

# simulate <role> <resource> <action...>: sets sim_denied to the denied actions.
# Returns 1 and sets sim_error when the simulation itself could not run.
simulate() {
  local role=$1 resource=$2 out
  shift 2
  if ! out=$(aws iam simulate-principal-policy --policy-source-arn "$role" --action-names "$@" \
    --resource-arns "$resource" --output json 2>&1); then
    sim_error=$(oneline "$out"); return 1
  fi
  sim_denied=$(jq -r '[.EvaluationResults[] | select(.EvalDecision != "allowed") | .EvalActionName] | join(", ")' <<<"$out")
}

aws_secret_arn() { # name or ARN -> ARN to simulate against
  if [[ "$1" == arn:* ]]; then echo "$1"; return; fi
  # Secrets Manager appends a random six-character suffix to the name.
  echo "arn:$partition:secretsmanager:$REGION:$account:secret:$1-a1b2c3"
}

check_aws_access() {
  local caller role err org org_name connectors denied='' write_denied='' bucket_arn
  if ! caller=$(aws sts get-caller-identity --query Arn --output text 2>&1); then
    add WARN "$C_SECRET" "AWS credentials do not work: $(oneline "$caller")"
    add WARN "$C_STORAGE" 'AWS credentials do not work.'
    return
  fi
  partition=$(cut -d: -f2 <<<"$caller")
  if ! role=$(aws_role 2>&1); then
    err=$(oneline "$role")
    add WARN "$C_SECRET" "Cannot read the pod identity associations: $err"
    add WARN "$C_STORAGE" "Cannot read the pod identity associations: $err"
    return
  fi
  if [ -z "$role" ]; then
    err="No IAM role is bound to service account $SA (no EKS Pod Identity association and no IRSA annotation)."
    add FAIL "$C_SECRET" "$err"; add FAIL "$C_STORAGE" "$err"; return
  fi
  account=$(cut -d: -f5 <<<"$role")

  org=${SECRET_ID:-$INSTALLER_SECRET_NAME}
  # Metriq keeps connector tokens next to the LLM secret, as <name>-connectors,
  # and per-project user secrets as <name>-connectors-usersecrets-<project>.
  org_name=${org##*:secret:}
  connectors=${CONNECTORS_ID:-$org_name-connectors}
  if ! simulate "$role" "$(aws_secret_arn "$org")" secretsmanager:GetSecretValue secretsmanager:DescribeSecret; then
    add WARN "$C_SECRET" "Policy simulation failed for ${role##*/}: $sim_error"
  else
    if [ -n "$sim_denied" ]; then denied="$sim_denied on $org_name"; fi
    simulate "$role" "$(aws_secret_arn "$connectors")" secretsmanager:GetSecretValue || sim_denied="simulation failed: $sim_error"
    if [ -n "$sim_denied" ]; then denied="${denied:+$denied; }$sim_denied on ${connectors##*:secret:}"; fi
    simulate "$role" "$(aws_secret_arn "$connectors")" secretsmanager:CreateSecret secretsmanager:PutSecretValue || sim_denied="simulation failed: $sim_error"
    write_denied=$sim_denied
    if [ -n "$denied" ]; then
      add FAIL "$C_SECRET" "Role ${role##*/} is denied $denied."
    elif [ -n "$write_denied" ]; then
      add WARN "$C_SECRET" "Role ${role##*/} can read its secrets but is denied $write_denied on ${connectors##*:secret:}, so Metriq cannot save connector or user credentials."
    else
      add PASS "$C_SECRET" "Role ${role##*/} can read $org_name and can read, create and write ${connectors##*:secret:}."
    fi
  fi
  secret_configured

  if [ -z "$STORAGE_HOST" ]; then add FAIL "$C_STORAGE" 'The NamespaceConfig has no storageBackend, so Metriq gets an empty E6_BUCKET.'; return; fi
  if [ -n "$S3_ENDPOINT" ]; then
    add WARN "$C_STORAGE" "$S3_ENDPOINT is not AWS S3, so IAM cannot be simulated. Run with PROBE=true."; return
  fi
  bucket_arn="arn:$partition:s3:::$STORAGE_HOST"
  if ! simulate "$role" "$bucket_arn/${STORAGE_PREFIX}metriq/preflight" s3:GetObject s3:PutObject s3:DeleteObject; then
    add WARN "$C_STORAGE" "Policy simulation failed for ${role##*/}: $sim_error"; return
  fi
  denied=$sim_denied
  simulate "$role" "$bucket_arn" s3:ListBucket || sim_denied="simulation failed: $sim_error"
  if [ -n "$sim_denied" ]; then denied="${denied:+$denied, }$sim_denied"; fi
  if [ -n "$denied" ]; then
    add FAIL "$C_STORAGE" "Role ${role##*/} is denied $denied on $STORAGE_HOST."
  else
    add PASS "$C_STORAGE" "Role ${role##*/} can list, read, write and delete in $STORAGE_HOST."
  fi
}

secret_configured() { # access can be granted and the setting still be missing
  if [ -z "$SECRET_ID" ]; then
    add WARN 'LLM secret setting' "ORG_SECRET_ARN is not set in the Metriq release or the NamespaceConfig, so Metriq will not find its LLM keys. Permissions were checked against $INSTALLER_SECRET_NAME."
  fi
}

az_sub() {
  az "$@" ${SUBSCRIPTION:+--subscription "$SUBSCRIPTION"}
}

check_azure_access() {
  local client identity principal vault vault_json roles perms account_name scope err
  client=$(jq -r '.metadata.annotations["azure.workload.identity/client-id"] // ""' <<<"${sa_json:-null}")
  if [ -z "$client" ]; then
    err="Service account $SA has no azure.workload.identity/client-id annotation, so Metriq has no Azure identity."
    add FAIL "$C_SECRET" "$err"; add FAIL "$C_STORAGE" "$err"; return
  fi
  if ! identity=$(az_sub identity list --query "[?clientId=='$client'] | [0]" --output json --only-show-errors 2>&1); then
    err="Cannot read managed identities: $(oneline "$identity")"
    add WARN "$C_SECRET" "$err"; add WARN "$C_STORAGE" "$err"; return
  fi
  principal=$(jq -r '.principalId // ""' <<<"${identity:-null}")
  if [ -z "$principal" ]; then
    err="No managed identity with client id $client in Azure subscription ${SUBSCRIPTION:-selected in az}. Set SUBSCRIPTION to the one that holds the workspace."
    add WARN "$C_SECRET" "$err"; add WARN "$C_STORAGE" "$err"; return
  fi

  if [[ "$SECRET_ID" =~ ^https://([^./]+)\.vault\. ]]; then
    vault=${BASH_REMATCH[1]}
    if ! vault_json=$(az_sub keyvault show --name "$vault" --output json --only-show-errors 2>&1); then
      add WARN "$C_SECRET" "Cannot read Key Vault $vault: $(oneline "$vault_json")"
    elif [ "$(jq -r '.properties.enableRbacAuthorization // false' <<<"$vault_json")" = true ]; then
      scope=$(jq -r .id <<<"$vault_json")
      if ! roles=$(az_roles "$principal" "$scope"); then
        add WARN "$C_SECRET" "Cannot read role assignments on $vault: $(oneline "$roles")"
      elif grep -qxE 'Key Vault (Secrets Officer|Administrator)' <<<"$roles"; then
        add PASS "$C_SECRET" "Metriq's identity can get and set secrets in $vault."
      elif grep -qx 'Key Vault Secrets User' <<<"$roles"; then
        add WARN "$C_SECRET" "Metriq's identity can only read $vault, so Metriq cannot save connector or user credentials. Key Vault Secrets Officer allows it."
      else
        add FAIL "$C_SECRET" "Metriq's identity has no Key Vault secrets role on $vault (found: $(oneline "${roles:-none}")). Grant Key Vault Secrets Officer."
      fi
    else
      perms=$(jq -r --arg p "$principal" '[.properties.accessPolicies[]? | select(.objectId==$p) | .permissions.secrets[]? | ascii_downcase] | join(" ")' <<<"$vault_json")
      if [[ " $perms " == *' all '* || ( " $perms " == *' get '* && " $perms " == *' set '* ) ]]; then
        add PASS "$C_SECRET" "Metriq's identity can get and set secrets in $vault."
      elif [[ " $perms " == *' get '* ]]; then
        add WARN "$C_SECRET" "The access policy on $vault has no set permission for Metriq's identity, so Metriq cannot save connector or user credentials."
      else
        add FAIL "$C_SECRET" "The access policy on $vault must give Metriq's identity get on secrets (found: ${perms:-none})."
      fi
    fi
  else
    add FAIL "$C_SECRET" "No Key Vault is configured. Set ORG_SECRET_ARN to https://<vault>.vault.azure.net/secrets/<name> in the Metriq release, or pass METRIQ_SECRET_ID to check one."
  fi

  account_name=${STORAGE_HOST#*@}; account_name=${account_name%%.*}
  if [[ "$STORAGE_HOST" != *@* ]]; then
    add FAIL "$C_STORAGE" "storageBackend must look like wasbs://<container>@<account>.dfs.core.windows.net."
  elif ! scope=$(az_sub storage account show --name "$account_name" --query id --output tsv --only-show-errors 2>&1); then
    add WARN "$C_STORAGE" "Cannot read storage account $account_name: $(oneline "$scope")"
  else
    # A role may also be granted on the container alone.
    if ! roles=$(az_roles "$principal" "$scope/blobServices/default/containers/${STORAGE_HOST%%@*}"); then
      add WARN "$C_STORAGE" "Cannot read role assignments on $account_name: $(oneline "$roles")"
    elif grep -qxE 'Storage Blob Data (Contributor|Owner)' <<<"$roles"; then
      add PASS "$C_STORAGE" "Metriq's identity can read and write $STORAGE_HOST."
    else
      add FAIL "$C_STORAGE" "Metriq's identity needs Storage Blob Data Contributor on $account_name (found: $(oneline "${roles:-none}"))."
    fi
  fi
}

az_roles() { # principal scope -> role names, one per line, inherited included
  az_sub role assignment list --assignee "$1" --scope "$2" --include-inherited --query '[].roleDefinitionName' --output tsv --only-show-errors 2>&1
}

# --- 4: Kubernetes permissions -----------------------------------------------

check_rbac() {
  local pair verb resource out denied='' unknown=''
  if [ -z "$sa_json" ]; then
    add FAIL "$C_RBAC" "Service account $SA was not found in $WORKSPACE_NAME."; return
  fi
  for pair in 'list accesstokens.e6data.io' 'create cronjobs.batch' 'patch cronjobs.batch' 'delete cronjobs.batch' \
    'get jobs.batch' 'list jobs.batch' 'get pods'; do
    verb=${pair% *}; resource=${pair#* }
    # can-i exits 1 for "no", so read the answer rather than the exit code.
    out=$(kube auth can-i "$verb" "$resource" -n "$WORKSPACE_NAME" --as="system:serviceaccount:$WORKSPACE_NAME:$SA" 2>&1 || true)
    case "$(tail -n1 <<<"$out")" in
      yes*) ;;
      no*) denied="${denied:+$denied, }$pair" ;;
      *) unknown=$(oneline "$out") ;;
    esac
  done
  if [ -n "$denied" ]; then
    add FAIL "$C_RBAC" "Service account $SA cannot: $denied. The e6-workspace chart grants these when rbac.metriq.enabled is true."
  elif [ -n "$unknown" ]; then
    add WARN "$C_RBAC" "Could not check. The caller needs to impersonate service accounts: $unknown"
  else
    add PASS "$C_RBAC" "Service account $SA can list access tokens, manage CronJobs, read Jobs and get pods."
  fi
}

# --- 5, 6 and the live half of 2, 3 and 7: the probe pod ---------------------

# Runs inside the pod under busybox sh. Prints one "key|PASS or FAIL|detail" line
# per check. Credentials go to curl on stdin, never in arguments or output.
probe_script() {
  cat <<'PROBE'
say() { echo "$1|$2|$3"; }
field() { sed -n "s/.*\"$1\" *: *\"\([^\"]*\)\".*/\1/p" | head -n1; }
xml() { sed -n "s/.*<$1>\([^<]*\)<\/$1>.*/\1/p" | head -n1; }
why() { # curl exit code, http code
  case "$1" in
    0) echo "HTTP $2" ;; 6) echo 'DNS lookup failed' ;; 7) echo 'connection refused' ;;
    28) echo 'timed out' ;; 35|60) echo 'TLS failed (proxy or inspection?)' ;; *) echo "curl error $1" ;;
  esac
}
fetch() { # url -> sets code, rc; success means the real file was served
  code=$(curl -sSL -o /dev/null -w '%{http_code}' --connect-timeout 10 --max-time 45 -r 0-0 "$1" 2>/dev/null); rc=$?
  [ "$rc" = 0 ] && { [ "$code" = 200 ] || [ "$code" = 206 ]; }
}

if [ -f /sys/fs/cgroup/cgroup.controllers ]; then say cgroup PASS 'cgroup v2 is mounted on the node.'
else say cgroup FAIL 'The node uses cgroup v1. Use a node image that boots cgroup v2.'; fi

if fetch "$HF_URL"; then say hf PASS 'The embedding model file can be downloaded.'
else say hf FAIL "Cannot download the embedding model from huggingface.co: $(why "$rc" "$code"). Allow huggingface.co and the download hosts it redirects to (*.hf.co)."; fi

index=$(curl -sSL --connect-timeout 10 --max-time 45 https://pypi.org/simple/six/ 2>/dev/null); rc=$?
file=$(echo "$index" | sed -n 's/.*href="\(https:\/\/files\.pythonhosted\.org\/[^"#]*\).*/\1/p' | head -n1)
if [ "$rc" != 0 ] || [ -z "$file" ]; then say pypi FAIL "Cannot read the package index on pypi.org: $(why "$rc" 'without a package list')."
elif fetch "$file"; then say pypi PASS 'The package index and a package file can be downloaded.'
else say pypi FAIL "pypi.org works but files.pythonhosted.org does not: $(why "$rc" "$code")."; fi

if [ -n "$SECRET_URL" ]; then
  code=$(curl -sS -o /dev/null -w '%{http_code}' --connect-timeout 10 --max-time 20 "$SECRET_URL" 2>/dev/null); rc=$?
  if [ "$rc" = 0 ]; then say secret PASS "$SECRET_URL answers."; else say secret FAIL "Cannot reach $SECRET_URL: $(why "$rc" "$code")."; fi
fi

aws_creds() {
  if [ -n "$AWS_CONTAINER_CREDENTIALS_FULL_URI" ]; then
    c=$(printf 'header = "Authorization: %s"\n' "$(cat "$AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE")" |
      curl -sS --noproxy '*' --max-time 15 -K - "$AWS_CONTAINER_CREDENTIALS_FULL_URI" 2>/dev/null | tr -d '\n' | sed 's/,/\n/g')
    ak=$(echo "$c" | field AccessKeyId); sk=$(echo "$c" | field SecretAccessKey); st=$(echo "$c" | field Token)
  elif [ -n "$AWS_WEB_IDENTITY_TOKEN_FILE" ]; then
    c=$(curl -sS --max-time 20 "https://sts.$REGION.amazonaws.com/" --data-urlencode Action=AssumeRoleWithWebIdentity \
      --data-urlencode Version=2011-06-15 --data-urlencode "RoleArn=$AWS_ROLE_ARN" --data-urlencode RoleSessionName=metriq-preflight \
      --data-urlencode "WebIdentityToken@$AWS_WEB_IDENTITY_TOKEN_FILE" 2>/dev/null | tr -d '\n' | sed 's/></>\n</g')
    ak=$(echo "$c" | xml AccessKeyId); sk=$(echo "$c" | xml SecretAccessKey); st=$(echo "$c" | xml SessionToken)
  fi
  [ -n "$ak" ] && [ -n "$sk" ]
}
azure_token() {
  [ -n "$AZURE_FEDERATED_TOKEN_FILE" ] || return 1
  tok=$(curl -sS --max-time 20 "${AZURE_AUTHORITY_HOST:-https://login.microsoftonline.com/}$AZURE_TENANT_ID/oauth2/v2.0/token" \
    --data-urlencode grant_type=client_credentials --data-urlencode "client_id=$AZURE_CLIENT_ID" \
    --data-urlencode client_assertion_type=urn:ietf:params:oauth:client-assertion-type:jwt-bearer \
    --data-urlencode "client_assertion@$AZURE_FEDERATED_TOKEN_FILE" \
    --data-urlencode scope=https://storage.azure.com/.default 2>/dev/null | tr -d '\n' | sed 's/,/\n/g' | field access_token)
  [ -n "$tok" ]
}
storage() { # reads curl config with the credentials on stdin
  body=$(curl -sS --connect-timeout 10 --max-time 30 -w '\n%{http_code}' -K - "$@" "$STORAGE_URL" 2>/dev/null); rc=$?
  code=$(echo "$body" | tail -n1); err=$(echo "$body" | tr -d '\n' | xml Code)
  if [ "$rc" = 0 ] && [ "$code" = 200 ]; then say storage PASS "Listed $STORAGE_NAME with Metriq's identity."
  else say storage FAIL "Cannot list $STORAGE_NAME with Metriq's identity: $(why "$rc" "$code")${err:+ $err}."; fi
}
if [ -n "$STORAGE_URL" ] && [ "$CLOUD" = AWS ]; then
  if aws_creds; then
    printf 'user = "%s:%s"\n%s\n' "$ak" "$sk" "${st:+header = \"x-amz-security-token: $st\"}" | storage --aws-sigv4 "aws:amz:$REGION:s3"
  else say storage FAIL "The pod received no AWS credentials for Metriq's service account."; fi
elif [ -n "$STORAGE_URL" ]; then
  if azure_token; then
    printf 'header = "Authorization: Bearer %s"\nheader = "x-ms-version: 2021-08-06"\n' "$tok" | storage
  else say storage FAIL "Metriq's service account could not get an Azure token. Check the identity's federated credential and access to login.microsoftonline.com."; fi
fi
echo 'done|PASS|'
PROBE
}

probe_manifest() { # name
  local storage_url='' storage_name=$STORAGE_HOST secret_url='' host container env pull_secrets
  if [ "$CLOUD" = AWS ]; then
    secret_url="https://secretsmanager.$REGION.amazonaws.com/"
    if [ -n "$S3_ENDPOINT" ]; then host="$S3_ENDPOINT/$STORAGE_HOST"
    elif [[ "$STORAGE_HOST" == *.* ]]; then host="https://s3.$REGION.amazonaws.com/$STORAGE_HOST"
    else host="https://$STORAGE_HOST.s3.$REGION.amazonaws.com"; fi
    if [ -n "$STORAGE_HOST" ]; then storage_url="$host/?list-type=2&max-keys=1"; fi
  else
    if [[ "$SECRET_ID" =~ ^(https://[^/]+)/ ]]; then secret_url="${BASH_REMATCH[1]}/"; fi
    if [[ "$STORAGE_HOST" == *@* ]]; then
      container=${STORAGE_HOST%%@*}; host=${STORAGE_HOST#*@}
      storage_url="https://${host/.dfs./.blob.}/$container?restype=container&comp=list&maxresults=1"
    fi
  fi
  # The worker honours the workspace's proxy settings, so the probe does too.
  env=$(jq -cn --argjson r "$release_env" --argjson n "$nsc" '
    (($n.commonEnvVars // {}) + $r) | to_entries
    | map(select(.key | test("^(https?_proxy|no_proxy)$"; "i")) | {name: .key, value})')
  pull_secrets=$(setting TRIGGER_CRON_IMAGE_PULL_SECRETS)
  jq -n --arg name "$1" --arg ns "$WORKSPACE_NAME" --arg sa "$SA" --arg image "$CURL_IMAGE" --arg pool "$NODEPOOL" \
    --arg script "$(probe_script)" --arg cloud "$CLOUD" --arg region "$REGION" --arg secret "$secret_url" \
    --arg storage "$storage_url" --arg storageName "$storage_name" --argjson nsc "$nsc" --argjson env "$env" \
    --argjson pull "${pull_secrets:-[]}" --argjson deadline "$((PROBE_TIMEOUT + 60))" '
    {apiVersion: "v1", kind: "Pod",
     metadata: {name: $name, namespace: $ns,
       labels: (($nsc.commonPodLabels // {}) + {"app.kubernetes.io/name": "metriq-preflight"}
         + (if $cloud == "AZURE" then {"azure.workload.identity/use": "true"} else {} end))},
     spec: {
       serviceAccountName: $sa, restartPolicy: "Never", activeDeadlineSeconds: $deadline,
       terminationGracePeriodSeconds: 0, enableServiceLinks: false, imagePullSecrets: $pull,
       nodeSelector: (($nsc.nodeSelector // {}) + {"kubernetes.io/arch": "arm64"}
         + (if $pool == "" then {} else {"karpenter.sh/nodepool": $pool} end)),
       tolerations: ($nsc.tolerations // []),
       securityContext: {runAsNonRoot: true, runAsUser: 999, runAsGroup: 999, fsGroup: 999, seccompProfile: {type: "RuntimeDefault"}},
       containers: [{
         name: "probe", image: $image, imagePullPolicy: "Always",
         command: ["sh", "-c", $script],
         env: ($env + [
           {name: "CLOUD", value: $cloud}, {name: "REGION", value: $region},
           {name: "SECRET_URL", value: $secret}, {name: "STORAGE_URL", value: $storage}, {name: "STORAGE_NAME", value: $storageName},
           {name: "HF_URL", value: "https://huggingface.co/sentence-transformers/all-mpnet-base-v2/resolve/main/onnx/model_qint8_arm64.onnx"}]),
         resources: {requests: {cpu: "50m", memory: "64Mi"}, limits: {cpu: "500m", memory: "128Mi"}},
         securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}}}]}}'
}

not_probed() { # reason
  local check
  for check in "$C_CGROUP" "$C_HF" "$C_PYPI" "$C_SECRET_NET" "$C_STORAGE_LIVE"; do add WARN "$check" "$1"; done
}

check_probe() {
  local name out pod phase waiting message scheduled deadline logs key status detail check
  if [ "$PROBE" != true ]; then
    for check in "$C_IMAGE" "$C_HF" "$C_PYPI" "$C_SECRET_NET" "$C_STORAGE_LIVE"; do
      add WARN "$check" 'Not checked. This needs a pod in the cluster; run with PROBE=true.'
    done
    return
  fi
  if [ -z "$sa_json" ]; then
    add WARN "$C_IMAGE" "The probe pod needs service account $SA."; not_probed "The probe pod needs service account $SA."; return
  fi

  name="metriq-preflight-$(date +%s)-$RANDOM"
  probe_pod=$name
  if ! out=$(probe_manifest "$name" | kube create -f - 2>&1); then
    probe_pod=''
    add FAIL 'Probe pod' "The cluster refused the probe pod: $(oneline "$out")"
    add WARN "$C_IMAGE" 'The probe pod was not admitted.'; not_probed 'The probe pod was not admitted.'; return
  fi
  log "started pod $name in $WORKSPACE_NAME (waits up to ${PROBE_TIMEOUT}s)"

  deadline=$((SECONDS + PROBE_TIMEOUT)); phase=''; waiting=''; message=''; scheduled=''
  while [ "$SECONDS" -lt "$deadline" ]; do
    if pod=$(kube get pod "$name" -n "$WORKSPACE_NAME" -o json 2>/dev/null); then
      phase=$(jq -r '.status.phase // ""' <<<"$pod")
      waiting=$(jq -r '.status.containerStatuses[0].state.waiting.reason // ""' <<<"$pod")
      scheduled=$(jq -r '.spec.nodeName // ""' <<<"$pod")
      message=$(jq -r '.status.containerStatuses[0].state.waiting.message // ([.status.conditions[]? | select(.type=="PodScheduled" and .status=="False") | .message][0]) // ""' <<<"$pod")
      case "$phase" in Succeeded|Failed) break ;; esac
      # ErrImagePull can be a blip; ImagePullBackOff means the kubelet has retried.
      case "$waiting" in ImagePullBackOff|InvalidImageName|CreateContainerConfigError|CreateContainerError) break ;; esac
    fi
    sleep 3
  done

  if [ -z "$scheduled" ]; then
    add FAIL 'arm64 scheduling' "No arm64 node accepted a pod within ${PROBE_TIMEOUT}s: $(oneline "${message:-no reason given}")"
    add WARN "$C_IMAGE" 'The probe pod was never scheduled.'; not_probed 'The probe pod was never scheduled.'
  elif [[ "$waiting" == *Image* ]]; then
    add FAIL "$C_IMAGE" "Node $scheduled cannot pull $CURL_IMAGE: $(oneline "$message") Allow the registry, or mirror the image and set TRIGGER_CRON_JOB_IMAGE."
    not_probed 'The probe image could not be pulled.'
  elif [ "$phase" != Succeeded ]; then
    add FAIL 'Probe pod' "The probe pod did not finish (phase ${phase:-unknown}, ${waiting:-no waiting reason}). $(oneline "$message")"
    add WARN "$C_IMAGE" 'The probe pod did not finish.'; not_probed 'The probe pod did not finish.'
  else
    add PASS 'arm64 scheduling' "A pod was scheduled on arm64 node $scheduled."
    add PASS "$C_IMAGE" "Node $scheduled pulled $CURL_IMAGE."
    logs=$(kube logs "$name" -n "$WORKSPACE_NAME" 2>/dev/null || true)
    if ! grep -q '^done|' <<<"$logs"; then
      add FAIL 'Probe pod' 'The probe pod ran but its output could not be read.'
      not_probed 'The probe pod output could not be read.'; cleanup; return
    fi
    while IFS='|' read -r key status detail; do
      case "$key" in
        cgroup) check=$C_CGROUP ;; hf) check=$C_HF ;; pypi) check=$C_PYPI ;;
        secret) check=$C_SECRET_NET ;; storage) check=$C_STORAGE_LIVE ;; *) continue ;;
      esac
      add "$status" "$check" "$detail"
    done <<<"$logs"
  fi
  cleanup
}

main() {
  load_workspace
  check_nodes
  if [ "$CLOUD" = AWS ]; then check_aws_access; else check_azure_access; fi
  check_rbac
  check_probe
  finish
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then main; fi
