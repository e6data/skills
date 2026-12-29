#!/usr/bin/env bash
# e6data preflight: one command for every check.
#
#   ./preflight.sh permissions  --cloud aws --region <r>          (no cluster needed)
#   ./preflight.sh pre-install  --cloud aws --cluster <c> --region <r>
#   ./preflight.sh post-install --cloud aws --cluster <c> --region <r> --namespace <ns>
#   ./preflight.sh help         every command and flag
#
# Before a check runs, it checks that the tools it needs are installed and says
# how to install any that are missing, so a missing tool never shows up as a
# confusing check failure. Set PREFLIGHT_SKIP_TOOL_CHECK=1 to skip that.
# The same commands work in the e6-preflight image, which has every tool.
# The older command names (part1-aws, part2-azure, laminar-before, check-tools, ...)
# still work.
set -euo pipefail

D=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage() {
  cat <<'EOF2'
e6data preflight

Usage: ./preflight.sh <command> [flags]

Commands
  permissions     First, before anything exists: can your login install e6data? No cluster needed
  pre-install     Before installing e6data: can this cluster and account run it?
                  (platform and backend checks)
  post-install    After installing: is the workspace healthy? (platform and backend checks)
  metriq          Before turning on Metriq
  laminar         Before turning on Laminar
  laminar-health  After turning on Laminar
  engine          Log in to an e6data cluster and run a test query
  tools           Check that the tools these checks need are installed
  help            This help

Flags
  --cloud aws|azure        permissions, pre-install, post-install, laminar, tools
  --cluster NAME           EKS or AKS cluster name (pre-install, post-install; permissions: the cluster you
                           have, or the name you will give the new one)
  --workspace NAME         the workspace name you will use (optional; permissions and pre-install on AWS)
  --region REGION          AWS region (permissions, pre-install, post-install, laminar on AWS)
  --resource-group NAME    Azure resource group of the AKS cluster (pre-install, post-install; optional for
                           permissions)
  --namespace NAME         e6data workspace namespace (post-install, metriq, laminar, laminar-health)
  --only platform|backend  pre-install / post-install: run only one of the two
  --context NAME           laminar-health: kubectl context, if not the current one
  engine flags             --host --cluster --catalog --database --username --token-file
                           [--table --timeout] (run "engine --help")

Examples (AWS)
  ./preflight.sh permissions  --cloud aws --region us-east-1 --cluster my-eks --workspace my-workspace
  ./preflight.sh pre-install  --cloud aws --cluster my-eks --region us-east-1
  ./preflight.sh post-install --cloud aws --cluster my-eks --region us-east-1 --namespace my-workspace
  ./preflight.sh metriq       --namespace my-workspace
  ./preflight.sh laminar      --cloud aws --region us-east-1 --namespace my-workspace
  ./preflight.sh laminar-health --namespace my-workspace
  ./preflight.sh engine --host abc.example.com --cluster c1 --catalog sales --database orders \
                        --username jane@example.com --token-file ~/.e6data_pat

Examples (Azure)
  ./preflight.sh permissions  --cloud azure
  ./preflight.sh pre-install  --cloud azure --resource-group my-rg --cluster my-aks
  ./preflight.sh post-install --cloud azure --resource-group my-rg --cluster my-aks --namespace my-workspace
  ./preflight.sh laminar      --cloud azure --namespace my-workspace

Results print as PASS / WARN / FAIL / INFO lines with a summary. RESULTS_FILE=results.txt
also writes them to a file. Optional modes that start one short-lived test pod: EGRESS=1
(post-install), PROBE=true (metriq), RUN_MODE=remote (laminar).

You need to be signed in to the cloud account (aws / az). Every check except permissions also
needs kubectl to point at the cluster: aws eks update-kubeconfig --name <cluster> --region <region>, or
az aks get-credentials -g <resource-group> -n <cluster>.
EOF2
}

# --- tool check ---------------------------------------------------------------

OS=$(uname -s)
hint() { # tool -> how to install it on this OS
  local t=$1
  if [ "$OS" = Darwin ]; then
    case "$t" in
      aws) echo "brew install awscli" ;;
      az) echo "brew install azure-cli" ;;
      kubelogin) echo "brew install Azure/kubelogin/kubelogin" ;;
      kubectl) echo "brew install kubectl" ;;
      jq) echo "brew install jq" ;;
      timeout) echo "brew install coreutils" ;;
      dig|host) echo "brew install bind" ;;
      nc) echo "brew install netcat" ;;
      python3) echo "brew install python@3.12" ;;
      *) echo "brew install $t" ;;
    esac
  else
    case "$t" in
      aws) echo "AWS CLI v2: https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html" ;;
      az) echo "Azure CLI: https://learn.microsoft.com/cli/azure/install-azure-cli" ;;
      kubelogin) echo "az aks install-cli  (installs kubectl and kubelogin)" ;;
      kubectl) echo "https://kubernetes.io/docs/tasks/tools/  (or: az aks install-cli)" ;;
      timeout|base64) echo "apt-get install coreutils  (yum: coreutils)" ;;
      dig|host) echo "apt-get install dnsutils  (yum: bind-utils)" ;;
      nc) echo "apt-get install netcat-openbsd  (yum: nmap-ncat)" ;;
      column) echo "apt-get install bsdextrautils  (yum: util-linux)" ;;
      *) echo "apt-get install $t  (or yum install $t)" ;;
    esac
  fi
}

# macOS: Homebrew's coreutils installs GNU timeout as gtimeout.
if ! command -v timeout >/dev/null 2>&1 && command -v gtimeout >/dev/null 2>&1; then
  shim=$(mktemp -d "${TMPDIR:-/tmp}/e6-preflight.XXXXXX")
  ln -s "$(command -v gtimeout)" "$shim/timeout"
  export PATH="$shim:$PATH"
fi

need() { # tool...
  local t missing=()
  [ "${PREFLIGHT_SKIP_TOOL_CHECK:-0}" = 1 ] && return 0
  for t in "$@"; do command -v "$t" >/dev/null 2>&1 || missing+=("$t"); done
  if [ "${#missing[@]}" -gt 0 ]; then
    echo "FAIL tools: missing ${missing[*]}. Install them, then run again:" >&2
    for t in "${missing[@]}"; do printf '  %-10s %s\n' "$t" "$(hint "$t")" >&2; done
    echo "Or run the same check with the e6-preflight image, which has every tool." >&2
    exit 3
  fi
}

need_python() { # python3 3.10 or newer
  need python3
  [ "${PREFLIGHT_SKIP_TOOL_CHECK:-0}" = 1 ] && return 0
  if ! python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 10) else 1)' 2>/dev/null; then
    echo "FAIL tools: python3 is $(python3 -V 2>&1 | cut -d' ' -f2); this check needs 3.10 or newer ($(hint python3))." >&2
    exit 3
  fi
}

BASE=(kubectl jq curl awk sed)
AWS_P1=(aws timeout host)
AZ_P1=(az kubelogin timeout host)
P2=(timeout dig host nc openssl column base64)

cloud_tools() { # aws|azure -> the cloud CLI(s)
  case "$1" in
    aws) echo aws ;;
    azure) echo "az kubelogin" ;;
    *) echo "unknown cloud: $1 (aws or azure)" >&2; exit 2 ;;
  esac
}

# --- flags ----------------------------------------------------------------------

CLOUD="" CLUSTER="" REGION="" RG="" NS="" ONLY="" CONTEXT="" WS=""
parse_flags() { # sets the variables above; anything else is an error
  local f v
  while [ $# -gt 0 ]; do
    f=$1; v=""
    case "$f" in --*=*) v=${f#*=}; f=${f%%=*} ;; esac
    case "$f" in
      --cloud|--cluster|--region|--resource-group|--namespace|--workspace|--only|--context|-n)
        if [ -z "$v" ]; then [ $# -ge 2 ] || die "$f needs a value"; v=$2; shift; fi ;;
    esac
    case "$f" in
      --cloud) CLOUD=$v ;; --cluster) CLUSTER=$v ;; --region) REGION=$v ;;
      --resource-group) RG=$v ;; --namespace|-n) NS=$v ;; --only) ONLY=$v ;; --context) CONTEXT=$v ;;
      --workspace) WS=$v ;;
      -h|--help) usage; exit 0 ;;
      *) die "unknown flag: $f" ;;
    esac
    shift
  done
}
die() { echo "preflight: $*. Run ./preflight.sh help." >&2; exit 2; }
needv() { [ -n "${!1}" ] || die "$CMD needs $2"; }   # needv VAR --flag
need_cloud() {
  needv CLOUD "--cloud aws|azure"
  case "$CLOUD" in
    aws) needv CLUSTER --cluster; [ -z "${1:-}" ] || needv REGION --region ;;
    azure) needv RG --resource-group; needv CLUSTER --cluster ;;
    *) die "--cloud must be aws or azure, not '$CLOUD'" ;;
  esac
}

# run_both <platform-script> <backend stage> <args...>: the platform check, then the backend check.
# RESULTS_FILE gets the platform verdicts, then the backend's. Exit: the worse of the two.
run_both() {
  local stage=$1 rc1=0 rc2=0; shift
  case "$ONLY" in ""|platform|backend) ;; *) die "--only must be platform or backend" ;; esac
  if [ "$ONLY" != backend ]; then
    echo "==== Platform checks ($stage) ===="
    if [ "$CLOUD" = aws ]; then
      if [ "$stage" = pre-install ]; then need "${BASE[@]}" "${AWS_P1[@]}"; E6_WORKSPACE=$WS bash "$D/part1-aws.sh" "$CLUSTER" "$REGION" || rc1=$?
      else need "${BASE[@]}" aws "${P2[@]}"; bash "$D/part2-aws.sh" "$CLUSTER" "$REGION" "$NS" || rc1=$?; fi
    else
      if [ "$stage" = pre-install ]; then need "${BASE[@]}" "${AZ_P1[@]}"; bash "$D/part1-azure.sh" "$RG" "$CLUSTER" || rc1=$?
      else need "${BASE[@]}" az kubelogin "${P2[@]}"; bash "$D/part2-azure.sh" "$RG" "$CLUSTER" "$NS" || rc1=$?; fi
    fi
  fi
  if [ "$ONLY" != platform ]; then
    echo; echo "==== Backend checks ($stage) ===="
    need_python
    # shellcheck disable=SC2046
    need kubectl $(cloud_tools "$CLOUD")
    local bstage=before; [ "$stage" = post-install ] && bstage=after
    local args=("$bstage" "$CLOUD")
    if [ "$CLOUD" = aws ]; then args+=("$CLUSTER" "$REGION"); else args+=("$RG" "$CLUSTER"); fi
    [ "$stage" = post-install ] && args+=("$NS")
    if [ -n "${RESULTS_FILE:-}" ]; then
      local out; out=$(mktemp "${TMPDIR:-/tmp}/e6-backend.XXXXXX")
      bash "$D/teams/backend/backend.sh" "${args[@]}" | tee "$out" || rc2=${PIPESTATUS[0]}
      grep -E '^(PASS|WARN|FAIL|INFO)\|' "$out" >>"$RESULTS_FILE" || true; rm -f "$out"
    else
      bash "$D/teams/backend/backend.sh" "${args[@]}" || rc2=$?
    fi
  fi
  echo
  echo "==== $stage: platform $( [ "$ONLY" = backend ] && echo skipped || { [ $rc1 = 0 ] && echo no FAIL || echo "exit $rc1, see FAIL lines above"; } ), backend $( [ "$ONLY" = platform ] && echo skipped || { [ $rc2 = 0 ] && echo no FAIL || echo "exit $rc2, see above"; } ) ===="
  [ $rc1 -ge $rc2 ] && exit $rc1 || exit $rc2
}

# --- dispatch -------------------------------------------------------------------

cmd=${1:-help}
[ $# -gt 0 ] && shift
CMD=$cmd

case "$cmd" in
  permissions)
    parse_flags "$@"; needv CLOUD "--cloud aws|azure"
    case "$CLOUD" in
      aws) needv REGION --region; need aws jq; exec bash "$D/permissions-aws.sh" "$REGION" "$CLUSTER" "$WS" ;;
      azure) need az jq; exec bash "$D/permissions-azure.sh" "$RG" "$CLUSTER" ;;
      *) die "--cloud must be aws or azure, not '$CLOUD'" ;;
    esac ;;
  pre-install)
    parse_flags "$@"; need_cloud region-if-aws
    run_both pre-install ;;
  post-install)
    parse_flags "$@"; need_cloud region-if-aws; needv NS --namespace
    run_both post-install ;;
  metriq)
    if [ $# -ge 1 ] && [ "${1#-}" = "$1" ]; then NS=$1   # older form: metriq <namespace>
    else parse_flags "$@"; needv NS --namespace; fi
    need kubectl jq   # it reads the cloud from the workspace and checks aws / az itself
    WORKSPACE_NAME=$NS FORMAT=${FORMAT:-table} exec "$D/teams/metriq/metriq-preflight.sh" ;;
  laminar)
    if [ $# -ge 1 ] && [ "${1#-}" = "$1" ]; then   # older form: laminar <namespace> [context] = health
      need kubectl jq curl python3; exec "$D/teams/laminar/health-check.sh" "$@"; fi
    parse_flags "$@"; needv NS --namespace; needv CLOUD "--cloud aws|azure"
    case "$CLOUD" in
      aws) needv REGION --region; need kubectl jq curl openssl python3 aws
           exec "$D/teams/laminar/preflight-aws.sh" "$NS" "$REGION" ${CONTEXT:+"$CONTEXT"} ;;
      azure) need kubectl jq curl openssl python3 az
           exec "$D/teams/laminar/preflight-azure.sh" "$NS" ${CONTEXT:+"$CONTEXT"} ;;
      *) die "--cloud must be aws or azure" ;;
    esac ;;
  laminar-health)
    parse_flags "$@"; needv NS --namespace
    need kubectl jq curl python3
    exec "$D/teams/laminar/health-check.sh" "$NS" ${CONTEXT:+"$CONTEXT"} ;;
  tools)
    parse_flags "$@"; needv CLOUD "--cloud aws|azure"
    exec "$0" check-tools "$CLOUD" ;;
  # older command names, kept so existing scripts and runbooks keep working
  part1-aws)   need "${BASE[@]}" "${AWS_P1[@]}"; exec "$D/part1-aws.sh" "$@" ;;
  part1-azure) need "${BASE[@]}" "${AZ_P1[@]}"; exec "$D/part1-azure.sh" "$@" ;;
  part2-aws)   need "${BASE[@]}" aws "${P2[@]}"; exec "$D/part2-aws.sh" "$@" ;;
  part2-azure) need "${BASE[@]}" az kubelogin "${P2[@]}"; exec "$D/part2-azure.sh" "$@" ;;
  laminar-before)
    case "${1:-}" in
      aws)   [ $# -ge 3 ] || { echo "usage: laminar-before aws <workspace-namespace> <region>" >&2; exit 2; }
             need kubectl jq curl openssl python3 aws; shift; exec "$D/teams/laminar/preflight-aws.sh" "$@" ;;
      azure) [ $# -ge 2 ] || { echo "usage: laminar-before azure <workspace-namespace>" >&2; exit 2; }
             need kubectl jq curl openssl python3 az; shift; exec "$D/teams/laminar/preflight-azure.sh" "$@" ;;
      *) echo "usage: laminar-before aws <workspace-namespace> <region> | laminar-before azure <workspace-namespace>" >&2; exit 2 ;;
    esac ;;
  backend)
    need_python
    # shellcheck disable=SC2046  # cloud_tools prints one or two tool names
    case "${2:-}" in aws|azure) need kubectl $(cloud_tools "$2") ;; *) need kubectl ;; esac
    exec "$D/teams/backend/backend.sh" "$@" ;;
  engine)
    [ $# -ge 1 ] || die "engine needs --host --cluster --catalog --database --username --token-file"
    args=(); for x in "$@"; do case "$x" in --token-file) args+=(--password-file) ;; --token-file=*) args+=("--password-file=${x#*=}") ;; *) args+=("$x") ;; esac; done
    need curl jq
    exec "$D/teams/engine/rest-smoke-test.sh" "${args[@]}" ;;
  check-tools)
    c=${1:-}
    [ -n "$c" ] || { echo "usage: check-tools aws|azure" >&2; exit 2; }
    # shellcheck disable=SC2046
    need "${BASE[@]}" $(cloud_tools "$c") "${P2[@]}"
    echo "PASS tools: everything pre-install and post-install need on $c is installed."
    if python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 10) else 1)' 2>/dev/null; then
      echo "PASS tools: python3 $(python3 -V 2>&1 | cut -d' ' -f2) for the backend, laminar and laminar-health checks."
    else
      echo "WARN tools: the laminar and backend checks need python3 3.10+ ($(hint python3)); the infra checks do not."
    fi ;;
  help|-h|--help)
    usage ;;
  *)
    echo "unknown check: $cmd" >&2; echo >&2; usage >&2; exit 2 ;;
esac
