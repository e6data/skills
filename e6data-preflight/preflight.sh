#!/usr/bin/env bash
# e6data preflight: one command for every check.
#
#   ./preflight.sh <check> [arguments]      run a check (see ./preflight.sh help)
#   ./preflight.sh check-tools aws|azure    only check that the tools are installed
#
# Before a check runs, it checks that the tools it needs are installed and says
# how to install any that are missing, so a missing tool never shows up as a
# confusing check failure. Set PREFLIGHT_SKIP_TOOL_CHECK=1 to skip that.
# The same commands work in the e6-preflight image, which has every tool.
set -euo pipefail

D=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage() {
  cat <<'EOF'
e6data preflight. Pick a check:

  Before deploy (does this cluster and account support e6data?)
    part1-aws   <cluster> <region>
    part1-azure <resource-group> <cluster>

  After deploy (is the e6data workspace healthy?)
    part2-aws   <cluster> <region> <workspace-namespace>
    part2-azure <resource-group> <cluster> <workspace-namespace>

  Product checks (after deploy)
    metriq  <workspace-namespace>        before enabling Metriq (PROBE=true adds a test pod)
    laminar-before aws <workspace-namespace> <region>   before enabling Laminar (storage, identity, RBAC,
    laminar-before azure <workspace-namespace>          catalog/Kafka if set; RUN_MODE=remote tests as Laminar)
    laminar <workspace-namespace>        Laminar controller health, after enabling Laminar
    backend before|after aws|azure ...   backend checks (run "backend --help")
    engine --host H --cluster C --catalog CAT --database DB --username U --password-file F
                                         engine query smoke test: log in, SELECT 1, list tables,
                                         query one (needs a cluster, a catalog and a personal token)

  Other
    check-tools aws|azure   only check that the tools are installed
    help                    this list

Run it as ./preflight.sh <check> ...  (or as the last part of the docker command
when using the e6-preflight image). Results print as PASS / WARN / FAIL lines.
Set RESULTS_FILE=results.txt to also get them in a file.

You need to be logged in to the cloud account (aws / az) and kubectl must point
at the cluster: aws eks update-kubeconfig --name <cluster> --region <region>,
or az aks get-credentials -g <resource-group> -n <cluster>.
EOF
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

# --- dispatch -------------------------------------------------------------------

cmd=${1:-help}
[ $# -gt 0 ] && shift

case "$cmd" in
  part1-aws)   need "${BASE[@]}" "${AWS_P1[@]}"; exec "$D/part1-aws.sh" "$@" ;;
  part1-azure) need "${BASE[@]}" "${AZ_P1[@]}"; exec "$D/part1-azure.sh" "$@" ;;
  part2-aws)   need "${BASE[@]}" aws "${P2[@]}"; exec "$D/part2-aws.sh" "$@" ;;
  part2-azure) need "${BASE[@]}" az kubelogin "${P2[@]}"; exec "$D/part2-azure.sh" "$@" ;;
  metriq)
    [ $# -ge 1 ] || { echo "usage: metriq <workspace-namespace>" >&2; exit 2; }
    need kubectl jq   # it reads the cloud from the workspace and checks aws / az itself
    WORKSPACE_NAME=$1 FORMAT=${FORMAT:-table} exec "$D/teams/metriq/metriq-preflight.sh" ;;
  laminar-before)
    case "${1:-}" in
      aws)   [ $# -ge 3 ] || { echo "usage: laminar-before aws <workspace-namespace> <region>" >&2; exit 2; }
             need kubectl jq curl openssl python3 aws; shift; exec "$D/teams/laminar/preflight-aws.sh" "$@" ;;
      azure) [ $# -ge 2 ] || { echo "usage: laminar-before azure <workspace-namespace>" >&2; exit 2; }
             need kubectl jq curl openssl python3 az; shift; exec "$D/teams/laminar/preflight-azure.sh" "$@" ;;
      *) echo "usage: laminar-before aws <workspace-namespace> <region> | laminar-before azure <workspace-namespace>" >&2; exit 2 ;;
    esac ;;
  laminar)
    need kubectl jq curl python3
    exec "$D/teams/laminar/health-check.sh" "$@" ;;
  backend)
    need_python
    # shellcheck disable=SC2046  # cloud_tools prints one or two tool names
    case "${2:-}" in aws|azure) need kubectl $(cloud_tools "$2") ;; *) need kubectl ;; esac
    exec "$D/teams/backend/backend.sh" "$@" ;;
  engine)
    [ $# -ge 1 ] || { echo "usage: engine --host H --cluster C --catalog CAT --database DB --username U --password-file F (run \"engine --help\")" >&2; exit 2; }
    need curl jq
    exec "$D/teams/engine/rest-smoke-test.sh" "$@" ;;
  check-tools)
    c=${1:-}
    [ -n "$c" ] || { echo "usage: check-tools aws|azure" >&2; exit 2; }
    # shellcheck disable=SC2046
    need "${BASE[@]}" $(cloud_tools "$c") "${P2[@]}"
    echo "PASS tools: everything part1-$c and part2-$c need is installed."
    if python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 10) else 1)' 2>/dev/null; then
      echo "PASS tools: python3 $(python3 -V 2>&1 | cut -d' ' -f2) for the laminar and backend checks."
    else
      echo "WARN tools: the laminar and backend checks need python3 3.10+ ($(hint python3)); the infra checks do not."
    fi ;;
  help|-h|--help)
    usage ;;
  *)
    echo "unknown check: $cmd" >&2; echo >&2; usage >&2; exit 2 ;;
esac
