#!/usr/bin/env bash
# Preflight Part 2 (after deployment), Azure AKS. Checks a deployed e6data workspace, rows 2.1-2.8.
# Read-only except: one server-side dry run (nothing saved) and, with EGRESS=1, one short-lived test pod.
# Usage: part2-azure.sh <resource-group> <cluster> <workspace-namespace>     (az logged in; SUB=<id> to pick the subscription)
#   env WAIT_READY_SECS=900  how long to wait for a starting workspace (0 = don't wait); a suspended
#                            workspace is not checked at all
#   env EGRESS=1        also run egress-test.sh (CLOUD=azure) in the workspace namespace
#       E6_ENV          prod | beta | dev (for the egress host list)
#       RESTART_WARN    restarts above this = WARN (default 3)
#       ROWS            only these rows, e.g. "2.3 2.4" (2.0 always runs; 2.4 needs 2.3)
#       CERT_WARN_DAYS  TLS certificate expiry warning (default 30; FAIL under 7)
# Exit: 1 if any FAIL, else 0. Built on the workspace's own health checks (compute-api diagnostics),
# then adds what they don't cover.
set -u
RG=${1:?resource group}; C=${2:?cluster}; NS=${3:?workspace namespace}
RESTART_WARN=${RESTART_WARN:-3}; CERT_WARN_DAYS=${CERT_WARN_DAYS:-30}
HERE=$(cd "$(dirname "$0")" && pwd)
v(){ printf '%-5s %-4s %s\n' "$1" "$2" "$3"; printf '%s %s %s\n' "$1" "$2" "$3" >>"$SUMF"; }
PASS(){ v PASS "$1" "$2"; }; WARN(){ v WARN "$1" "$2"; }; FAIL(){ v FAIL "$1" "$2"; }; INFO(){ v INFO "$1" "$2"; }
# TCP connect check with a connect timeout: tcp <host> <port> <seconds>. macOS nc needs -G for a connect
# timeout; on Linux (CI runners) bash /dev/tcp under timeout works without nc being installed.
tcp(){ if [ "$(uname)" = Darwin ]; then nc -z -G "$3" "$1" "$2"; else timeout "$3" bash -c ": </dev/tcp/$1/$2"; fi; }
kc(){ # kubectl; if the API itself is unreachable, stop: later results would all be wrong
  local e o rc; e=$(mktemp "$TMP/kerr.XXXX"); o=$(kubectl --request-timeout=30s "$@" 2>"$e"); rc=$?
  if [ $rc -ne 0 ] && grep -qE 'Unable to connect|i/o timeout|no such host|connection refused|TLS handshake timeout|failed to download openapi|server is currently unable|You must be logged in|AADSTS[0-9]+|token is expired|ExpiredToken' "$e"; then
    echo "ABORT: lost the Kubernetes API: $(grep -m1 -oE '(dial tcp|lookup|Unable to connect)[^"]*' "$e" | cut -c1-140). Results after this point would be wrong; rerun.$( [ -n "${CL:-}" ] && a=$(jq -r '(.apiServerAccessProfile.authorizedIpRanges//[])|join(",")' <<<"$CL" 2>/dev/null) && [ -n "$a" ] && echo " API server allowlist is $a: is this machine in it?")" >&4
    kill -TERM $$; exit 2; fi
  cat "$e" >&2; rm -f "$e"; [ -n "$o" ] && printf '%s\n' "$o"; return $rc; }
skip(){ [ -n "${ROWS:-}" ] && ! grep -qw "$1" <<<"$ROWS"; }
Z(){ az "$@" ${SUB:+--subscription "$SUB"} -o json; }
# CoreDNS custom forwarding (AKS coredns-custom *.server / *.override, EKS Corefile): zones sent to other DNS servers.
# If a zone covers a host e6data needs, those servers must resolve it. coredns_check <row> <kubectl> <hosts...>
coredns_check(){ local row=$1 kk=$2 cf blocks hit="" all=""; shift 2
  cf=$( { $kk -n kube-system get cm coredns-custom -o json 2>/dev/null | jq -r '.data // {} | to_entries[] | select(.key|test("\\.(server|override)$")) | .value'
          $kk -n kube-system get cm coredns -o json 2>/dev/null | jq -r '.data.Corefile // empty'; } )
  [ -z "$cf" ] && { v INFO $row "CoreDNS config not readable (or default): pod DNS follows the node resolver"; return 0; }
  # "zones|forward targets" per server block (zones other than the root)
  blocks=$(awk '/^[^ #][^{]*\{/{z=$0; sub(/\{.*/,"",z); gsub(/:53/,"",z); depth=1; fw=""; next}
               depth>0 && /forward /{f=$0; sub(/.*forward +[^ ]+ +/,"",f); fw=fw" "f}
               depth>0 && /\{/{depth++} depth>0 && /\}/{depth--; if(depth==0 && z!~/^\. *$/ && z!~/^ *\. *$/ && fw!="") print z"|"fw}' <<<"$cf")
  # a root forward that is not the node resolver ("forward . 10.x" inside an override)
  all=$(grep -E '^\s*forward \. ' <<<"$cf" | grep -v '/etc/resolv.conf' | sed -E 's/.*forward \. +//' | sort -u | paste -sd' ' -)
  for h in "$@"; do
    while IFS='|' read -r zones fw; do [ -z "$zones" ] && continue
      for z in $zones; do z=${z%.}; case "$h" in "$z"|*."$z") hit="$hit $h(zone $z -> $(echo $fw))";; esac; done
    done <<<"$blocks"
  done
  if [ -n "$hit" ]; then v FAIL $row "BLOCKER: CoreDNS sends zones e6data needs to other DNS servers:$hit. If those servers can't resolve them (typical for corporate DNS), pods get DNS failures for the control plane / CDN / monitoring. Remove these zones from the forward, or have their DNS resolve them publicly; the egress test (1.7) shows the effect"
  elif [ -n "$all" ]; then v WARN $row "CoreDNS forwards all pod DNS to $all (not the node resolver): those servers must resolve public names (control plane, ACR / ECR, CDN); the egress test (1.7) decides"
  elif [ -n "$blocks" ]; then v INFO $row "CoreDNS conditional forwarding for other zones: $(cut -d'|' -f1 <<<"$blocks" | paste -sd',' -) (none of ours)"
  else v PASS $row "CoreDNS: default forwarding (node resolver)"; fi; return 0; }
# hosts e6data needs on Azure (same list as egress-test.sh CLOUD=azure)
az_hosts(){ case "${E6_ENV:-prod}" in prod) echo app.e6.run olly.e6azure.com;; esac
  echo assets.e6.run e6labs.azurecr.io management.azure.com login.microsoftonline.com mcr.microsoft.com quay.io acme-v02.api.letsencrypt.org ${EXTRA_HOSTS:-}; }
raw(){ kubectl --request-timeout=15s get --raw "$1" 2>/dev/null; }   # pod proxy: a blocked / unready pod times out here; that is not "API lost"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT; SUMF="$TMP/summary"; : >"$SUMF"
ROLES="$TMP/roles"; : >"$ROLES"   # filled by 2.3, read by 2.4
exec 3>&1 4>&2
trap '{ echo; echo "== ABORTED (Kubernetes API lost). Partial: PASS $(grep -c ^PASS "$SUMF") WARN $(grep -c ^WARN "$SUMF") FAIL $(grep -c ^FAIL "$SUMF")"; } >&3; exit 2' TERM

echo "== Preflight Part 2: AKS $C (resource group $RG), namespace $NS"
CL=$(Z aks show -g "$RG" -n "$C" 2>"$TMP/e") || { echo "FAIL: can't read AKS $C: $(tail -1 "$TMP/e")"; exit 1; }
LOC=$(jq -r .location <<<"$CL"); NRG=$(jq -r .nodeResourceGroup <<<"$CL")
kc auth can-i get pods -n "$NS" >/dev/null 2>&1 || { echo "FAIL: can't read the cluster (kubeconfig / Entra ID access)"; exit 1; }
kc get ns "$NS" >/dev/null 2>&1 || { echo "FAIL: namespace $NS not found"; exit 1; }
NSC=$(kc -n "$NS" get namespaceconfigs -o json | jq -c '.items[0] // empty')
[ -z "$NSC" ] && { echo "FAIL: no NamespaceConfig in $NS (not an e6data workspace namespace?)"; exit 1; }
WS=$(jq -r '.spec.workspace' <<<"$NSC"); NSCN=$(jq -r '.metadata.name' <<<"$NSC")
NP=$(jq -r '.spec.karpenterNodePool // empty' <<<"$NSC")
STORE=$(jq -r '.spec.storageBackend // empty' <<<"$NSC")
echo "   workspace $WS, NamespaceConfig $NSCN, nodepool ${NP:-none}, storage ${STORE:-?}, location $LOC"

# suspended: stop here; still starting: wait until ready (workspace-gate.sh)
# shellcheck source=workspace-gate.sh
. "$HERE/workspace-gate.sh"; workspace_gate

# ---------- built-in workspace checks (compute-api diagnostics, port 9464 on the console pod) ----------
CON=$(kc -n "$NS" get pods -o json | jq -r '[.items[]|select(.metadata.name|startswith("e6-console"))|select(.status.phase=="Running")][0].metadata.name // empty')
METRICS=""; [ -n "$CON" ] && METRICS=$(raw "/api/v1/namespaces/$NS/pods/$CON:9464/proxy/metrics")
DIAG="$TMP/diag"; : >"$DIAG"
if [ -n "$METRICS" ]; then
  # check status: 0 pass, 1 warn, 2 fail, -1 could not run
  grep '^e6_workspace_diagnostic_status{' <<<"$METRICS" | sed -E 's/.*check="([^"]+)",code="([^"]*)".*\} (-?[0-9]+).*/\1 \3 \2/' >"$DIAG"
  LOGS=$(kc -n "$NS" logs "$CON" --since=3h 2>/dev/null | grep -E 'Workspace check (could not run|failed|warn)' | tail -200)
fi
row_of(){ case $1 in
  operator-running|operator-permissions|workspace-config|kubernetes-version) echo 2.1;;
  karpenter-*|nodepool-*|nodeclass-ready|workspace-placement|instance-offerings|cloud-quota|subnet-ips) echo 2.2;;
  cloud-account|encryption-key|azure-org-policy) echo 2.4;;
  egress|cluster-dns|network-policy-isolation|node-security-groups|node-egress-route|network-quota|node-clock) echo 2.5;;
  load-balancers|certificates) echo 2.6;;
  control-plane) echo 2.7;;
  *) echo 2.0;; esac; }
# Built-in checks the operator also publishes as a NamespaceConfig condition. The console's result can
# be stale (it runs about hourly, and right after deploy the operator may not have published yet), so
# the live condition wins.
nsc_cond(){ case $1 in operator-permissions) echo OperatorPermissions;; kubernetes-version) echo KubernetesVersionSupported;; esac; }
builtin(){ # report built-in checks for a row
  local row=$1 c s code why
  [ -s "$DIAG" ] || return 0
  while read -r c s code; do
    [ "$(row_of "$c")" = "$row" ] || continue
    case $s in
      0) PASS "$row" "built-in check $c (as of ${AGE:-?}s ago)";;
      1) WARN "$row" "built-in check $c: ${code:-warn}";;
      2) why=$(grep "\"check\":\"$c\"" <<<"$LOGS" | tail -1 | jq -r '.detail // empty' 2>/dev/null | cut -c1-200)
         FAIL "$row" "built-in check $c ${code:+($code)}: ${why:-see /workspace/diagnostics}";;
      -1) cond=$(nsc_cond "$c"); cst=""; [ -n "$cond" ] && cst=$(jq -r --arg t "$cond" '[.status.conditions[]?|select(.type==$t)][0]|if . then "\(.status)|\(.reason // "")|\(.message // "")" else empty end' <<<"$NSC")
         if [ -n "$cst" ]; then
           case ${cst%%|*} in
             True) PASS "$row" "built-in check $c: workspace reports $cond=True (reason: $(cut -d"|" -f2 <<<"$cst"))"; continue;;
             *) WARN "$row" "built-in check $c: workspace reports $cond=${cst%%|*}: $(cut -d'|' -f2- <<<"$cst" | tr '|' ' ' | cut -c1-200)"; continue;;
           esac
         elif [ -n "$cond" ]; then
           INFO "$row" "built-in check $c is not reported by this operator; this script checks the same ground directly"; continue
         fi
         why=$(grep "\"check\":\"$c\"" <<<"$LOGS" | tail -1 | jq -r '.detail // empty' 2>/dev/null | head -1 | sed -E 's/: POST https.*//; s/, https response error.*//' | cut -c1-200)
         case $why in *"not checked on Azure"*|*"isn't checked"*) INFO "$row" "built-in check $c: $why (covered below where possible)";;
           *"missing cloud permission"*) INFO "$row" "built-in check $c could not run: $why. That is e6data's console identity (e6data-side, not your environment); this script's own checks cover the same ground";;
           *) WARN "$row" "built-in check $c could not run: ${why:-unknown}";; esac;;
    esac
  done <"$DIAG"
}

echo; echo "== 2.0 Built-in workspace checks"
if [ -z "$METRICS" ]; then
  WARN 2.0 "can't read the console's health metrics (console pod not running, or no pods/proxy access); rows below run without them"
else
  AGE=$(grep '^e6_workspace_diagnostics_last_run_age_seconds' <<<"$METRICS" | awk '{printf "%d",$2}')
  N=$(wc -l <"$DIAG" | tr -d ' ')
  if [ -z "$AGE" ] || [ "$N" = 0 ]; then WARN 2.0 "console metrics read, but no built-in check results in them (diagnostics not run yet, or metric names changed)"
  elif [ "$AGE" -gt 7200 ]; then WARN 2.0 "built-in checks last ran ${AGE}s ago (they run hourly; loop stuck?)"
  else PASS 2.0 "$N built-in checks read, last run ${AGE}s ago"; fi
  builtin 2.0
fi
# the create/resume gate lives on the NamespaceConfig, not in the console: report it even when the console is down
ER=$(jq -r '.status.conditions[]?|select(.type=="EnvironmentReady")|"\(.status)|\(.message)"' <<<"$NSC")
case $ER in True*) PASS 2.0 "EnvironmentReady: ${ER#*|}";;
  "") WARN 2.0 "EnvironmentReady condition missing on $NSCN";;
  *) FAIL 2.0 "EnvironmentReady=False: ${ER#*|} (cluster create/resume is blocked)";; esac
# ---------- 2.1 Our components ----------
if ! skip 2.1; then
echo; echo "== 2.1 Our components"
builtin 2.1
OPD=$(kc -n e6operator get deploy -o json 2>/dev/null | jq -r '.items[]|select(.metadata.name|test("e6operator"))|"\(.metadata.name) \(.status.readyReplicas//0) \(.spec.replicas)"' | head -1)
if [ -z "$OPD" ]; then FAIL 2.1 "e6 operator deployment not found in namespace e6operator"
else set -- $OPD
  if [ "$3" = 0 ]; then FAIL 2.1 "operator $1 is scaled to 0 replicas: nothing reconciles clusters (create / resume / scale stop)"
  elif [ "$2" -ge "$3" ]; then PASS 2.1 "operator $1 $2/$3 ready"
  else FAIL 2.1 "operator $1 only $2/$3 ready"; fi; fi
# CRDs we need, established
MISS=""; for r in namespaceconfigs queryrouters queryservices metadataservices releasemanagers usagestacks monitoringservices; do
  e=$(kc get crd "$r.e6data.io" -o jsonpath='{.status.conditions[?(@.type=="Established")].status}' 2>/dev/null)
  [ "$e" = True ] || MISS="$MISS $r"; done
[ -z "$MISS" ] && PASS 2.1 "e6data CRDs present and established" || FAIL 2.1 "e6data CRDs missing / not established:$MISS"
# operator webhooks have a ready backend (failurePolicy Fail + no endpoint = our objects can't be created)
for kind in validatingwebhookconfigurations mutatingwebhookconfigurations; do
  kc get $kind -o json | jq -r '.items[]|select(.metadata.name|test("e6operator"))|.metadata.name as $n|[.webhooks[]|select(.clientConfig.service)]|group_by(.clientConfig.service.name)[]|"\($n) x \(.[0].clientConfig.service.namespace) \(.[0].clientConfig.service.name) \(if any(.[]; .failurePolicy=="Fail") then "Fail" else "Ignore" end)"' |
  while read -r cfg wh sns sname fp; do
    [ "$sname" = - ] && continue
    rdy=$(kc -n "$sns" get endpointslices -l kubernetes.io/service-name="$sname" -o json | jq '[.items[].endpoints[]?|select(.conditions.ready)]|length')
    if [ "${rdy:-0}" -gt 0 ]; then PASS 2.1 "webhook $cfg -> $sns/$sname has $rdy ready endpoint(s)"
    elif [ "$fp" = Fail ]; then FAIL 2.1 "webhook $cfg -> $sns/$sname has no ready endpoint and failurePolicy Fail: $(kc get $kind "$cfg" -o json | jq -r --arg s "$sname" '[.webhooks[]|select(.failurePolicy=="Fail" and .clientConfig.service.name==$s)|.rules[].resources[]]|unique|join(", ")') can't be created or changed"
    else WARN 2.1 "webhook $cfg -> $sns/$sname has no ready endpoint (failurePolicy Ignore: our checks/defaults are skipped)"; fi
  done
done
# workspace objects ready
QR=$(kc -n "$NS" get queryrouters -o json | jq -r '.items[]|"\(.metadata.name)|\(.status.phase)|\(.status.message)"')
for q in $(tr ' ' '_' <<<"$QR"); do IFS='|' read -r n ph msg <<<"$q"; [ "$ph" = Ready ] && PASS 2.1 "QueryRouter $n Ready" || FAIL 2.1 "QueryRouter $n phase $ph: ${msg//_/ }"; done
[ -z "$QR" ] && FAIL 2.1 "no QueryRouter in $NS"
WSUSP=$(jq -r 'if .spec.suspended==true then "True" else ([.status.conditions[]?|select(.type=="WorkspaceSuspended")|.status][0] // "False") end' <<<"$NSC")
[ "$WSUSP" = True ] && INFO 2.1 "workspace is suspended: engine / metadata pods are expected to be down"
for kind in metadataservices usagestacks monitoringservices; do
  KJ=$(kc -n "$NS" get $kind -o json 2>&1) || { WARN 2.1 "can't read $kind in $NS: $(echo "$KJ" | head -1 | cut -c1-120)"; continue; }
  # MonitoringServices are optional: deploys with MONITORING_ENABLED=false (cluster-level monitoring) create none. Row 2.5 reports it.
  [ "$kind" = monitoringservices ] && [ "$(jq '.items|length' <<<"$KJ")" = 0 ] && continue
  [ "$(jq '.items|length' <<<"$KJ")" = 0 ] && { [ "$WSUSP" = True ] && INFO 2.1 "no $kind in $NS (workspace suspended)" || FAIL 2.1 "no $kind in $NS: the operator hasn't created it (check the NamespaceConfig / operator logs)"; continue; }
  jq -r '.items[]|"\(.metadata.name) \(.status.phase // ([.status.conditions[]?|select(.type=="Ready")|.status]|first) // "unknown")"' <<<"$KJ" |
  while read -r n ph; do case $ph in Ready|Running|True|Active|Healthy) PASS 2.1 "$kind/$n $ph";;
    Suspended|Suspending|Resuming) if [ "$WSUSP" = True ]; then INFO 2.1 "$kind/$n $ph (workspace is suspended)"; else WARN 2.1 "$kind/$n is $ph while the workspace is active (still resuming? recheck in a few minutes)"; fi;;
    *) FAIL 2.1 "$kind/$n is $ph";; esac; done
done
# pods: not ready, restarts, OOM, image pulls (workspace ns + e6operator)
for ns in "$NS" e6operator; do
  kc -n "$ns" get pods -o json | jq -r --argjson rw "$RESTART_WARN" --argjson now "$(date +%s)" '.items[]|select(.status.phase!="Succeeded")|
    .metadata.name as $p|
    ([.status.containerStatuses[]?|select(.ready|not)|select(.state.terminated.reason != "Completed")|(.state.waiting.reason // .state.terminated.reason // "not ready")]|join(",")) as $nr|   # a finished Job container (Completed) is fine
    ([.status.containerStatuses[]?.restartCount]|add // 0) as $rc|
    ([.status.containerStatuses[]?|select(.lastState.terminated.reason=="OOMKilled")|.name]|join(",")) as $oom|
    (($now - (.metadata.creationTimestamp|fromdateiso8601))) as $age|
    (if .status.phase=="Pending" then (if $age>300 then "FAIL" else "INFO" end)+"|\($p) Pending \($age)s: \([.status.conditions[]?|select(.status=="False")|.message // .reason]|first // "waiting")"
     elif $nr!="" then "FAIL|\($p) not ready: \($nr)" else empty end),
    (if $oom!="" then "WARN|\($p) container(s) \($oom) were OOMKilled (memory limit too low?)" else empty end),
    (if $rc>$rw then "WARN|\($p) restarted \($rc) times" else empty end)' |
  while IFS='|' read -r lv msg; do
    # "not ready" alone says nothing: add the pod's last warning (failed probe, mount, image pull)
    case "$msg" in *" not ready: "*) pw=$(kc -n "$ns" get events --field-selector involvedObject.name="${msg%% *}",type=Warning -o json 2>/dev/null | jq -r '[.items[]]|sort_by(.lastTimestamp)|last|.message // empty' | cut -c1-160)
      [ -n "$pw" ] && msg="$msg ($pw)";; esac
    v "$lv" 2.1 "$ns: $msg"; done
  PL=$(kc -n "$ns" get pods --no-headers 2>/dev/null)
  # READY column x/y must be full for Running pods (STATUS says Running even when a container isn't ready)
  bad=$(awk '$3=="Completed"{next} $3!="Running"{n++; next} {split($2,a,"/"); if (a[1]!=a[2]) n++} END{print n+0}' <<<"$PL")
  tot=$(grep -c . <<<"$PL")
  if [ "$tot" = 0 ]; then WARN 2.1 "$ns: no pods found (or can't list pods)"
  elif [ "$bad" = 0 ]; then PASS 2.1 "$ns: all $tot pods Running and ready (or Completed)"; fi
done
# deployments / statefulsets / daemonsets fully ready
for ns in "$NS" e6operator; do
  YOUNG=$(kc -n "$ns" get pods -o json | jq --argjson now "$(date +%s)" '[.items[]|select(.status.phase=="Pending" and ($now-(.metadata.creationTimestamp|fromdateiso8601))<300)]|length')
  kc -n "$ns" get deploy,sts,ds -o json | jq -r '.items[]|
    (if .kind=="DaemonSet" then [.status.numberReady,.status.desiredNumberScheduled] else [(.status.readyReplicas//0),(.spec.replicas//1)] end) as $r|
    select($r[0] < $r[1])|"\(.kind)/\(.metadata.name) \($r[0])/\($r[1]) ready"' |
  while read -r line; do
    # why the controller can't create pods (LimitRange / quota / admission webhook rejections land here)
    why=$(kc -n "$ns" get events --field-selector reason=FailedCreate -o json 2>/dev/null | jq -r --arg w "$(cut -d/ -f2 <<<"${line%% *}")" '[.items[]|select(.involvedObject.name|startswith($w))]|sort_by(.lastTimestamp)|last|.message // empty' | sed 's/.*Error creating: //' | cut -c1-200)
    [ "${YOUNG:-0}" -gt 0 ] && [ -z "$why" ] && INFO 2.1 "$ns: $line (pods still starting)" || FAIL 2.1 "$ns: $line${why:+: $why}"; done
done
# LimitRange / ResourceQuota in our namespaces (platform teams' namespace templates) vs our real sizes:
# running pods + the largest engine pod in the newest engine-cluster release (executor / planner / queue)
q2n(){ jq -rn --arg q "$1" '$q|if test("^[0-9.]+m$") then (.[:-1]|tonumber/1000) elif test("Ki$") then (.[:-2]|tonumber*1024) elif test("Mi$") then (.[:-2]|tonumber*1048576) elif test("Gi$") then (.[:-2]|tonumber*1073741824) elif test("Ti$") then (.[:-2]|tonumber*1099511627776) elif test("k$") then (.[:-1]|tonumber*1000) elif test("M$") then (.[:-1]|tonumber*1000000) elif test("G$") then (.[:-1]|tonumber*1000000000) else tonumber end'; }
limits_check(){ local row=$1 ns lr need ecpu emem; shift
  ENG=$(kc -n "$NS" get releasemanagers -o json 2>/dev/null | jq -c '[.items[]|select(.metadata.labels["e6data.io/component"]=="engine-cluster" and .spec.deprecated!=true)]|sort_by(.metadata.creationTimestamp)|last|.spec.engine // {}|[..|objects|select(has("recommended"))|.recommended]')
  ecpu=$(jq -r '[.[]?.cpu//empty]|max // empty' <<<"${ENG:-[]}")
  emem=$(for m in $(jq -r '.[]?.memory//empty' <<<"${ENG:-[]}"); do echo "$(q2n "$m") $m"; done | sort -n | tail -1 | cut -d' ' -f2)
  for ns in "$@"; do
    lr=$(kc -n "$ns" get limitrange -o json 2>/dev/null | jq -c '[.items[]|.metadata.name as $n|.spec.limits[]|select(.type=="Container" or .type=="Pod")|{n:$n,t:.type,cpu:(.max.cpu//null),mem:(.max.memory//null)}|select(.cpu or .mem)]')
    if [ "$(jq 'length' <<<"${lr:-[]}")" != 0 ]; then
      while read -r n t mc mm; do
        bad=""
        # running pods' container limits over the max
        bad=$(kc -n "$ns" get pods -o json | jq -r --arg mc "$mc" --arg mm "$mm" '.items[]|.metadata.name as $p|.spec.containers[]|"\($p) \(.resources.limits.cpu//"-") \(.resources.limits.memory//"-")"' |
          while read -r p c m; do o=""; [ "$mc" != null ] && [ "$c" != - ] && awk "BEGIN{exit !($(q2n "$c") > $(q2n "$mc"))}" && o="cpu $c"
            [ "$mm" != null ] && [ "$m" != - ] && awk "BEGIN{exit !($(q2n "$m") > $(q2n "$mm"))}" && o="$o mem $m"; [ -n "$o" ] && echo "${p%-*}($o)"; done | sort -u | head -3 | paste -sd' ' -)
        [ "$ns" = "$NS" ] && [ -n "$ecpu$emem" ] && { o=""; [ "$mc" != null ] && [ -n "$ecpu" ] && awk "BEGIN{exit !($(q2n "$ecpu") > $(q2n "$mc"))}" && o="cpu $ecpu"
          [ "$mm" != null ] && [ -n "$emem" ] && awk "BEGIN{exit !($(q2n "$emem") > $(q2n "$mm"))}" && o="$o mem $emem"; [ -n "$o" ] && bad="$bad engine-pods($o, from the release)"; }
        if [ -n "$bad" ]; then v FAIL $row "BLOCKER: LimitRange $ns/$n caps each $t at cpu ${mc/null/-} / memory ${mm/null/-}; our pods need more:$bad. They are rejected at creation (ReplicaSet FailedCreate). Raise the max or exempt our namespaces"
        else v INFO $row "LimitRange $ns/$n ($t max cpu ${mc/null/-} / memory ${mm/null/-}): our current pods fit"; fi
      done < <(jq -r '.[]|"\(.n) \(.t) \(.cpu) \(.mem)"' <<<"$lr")
    fi
    kc -n "$ns" get resourcequota -o json 2>/dev/null | jq -r '.items[]|"\(.metadata.name) \(.spec.hard["services.loadbalancers"] // "-") \(.status.used["services.loadbalancers"] // "0") \(.spec.hard|to_entries|map("\(.key)=\(.value)")|join(","))"' |
      while read -r n lbh lbu h; do
        if [ "$lbh" != - ] && [ "$ns" = "$NS" ] && [ "$lbh" -lt 1 ]; then v FAIL $row "BLOCKER: ResourceQuota $ns/$n allows $lbh LoadBalancer services (in use: $lbu): our Envoy LoadBalancer Service can't be (re)created, so a recreate / redeploy leaves the workspace without an endpoint. Allow 1, or agree ingress through their gateway"
        else v WARN $row "ResourceQuota $ns/$n ($h): engine clusters scale out (many executors per query load); check it leaves room, or exempt our namespaces"; fi; done
  done; }
limits_check 2.1 "$NS" e6operator
# volumes
kc -n "$NS" get pvc -o json | jq -r '.items[]|select(.status.phase!="Bound")|"\(.metadata.name) \(.status.phase)"' | while read -r n ph; do FAIL 2.1 "PVC $n is $ph"; done
NPVC=$(kc -n "$NS" get pvc --no-headers 2>/dev/null | wc -l | tr -d ' '); [ "$NPVC" = 0 ] && INFO 2.1 "no PVCs in $NS (engine uses node NVMe)"
# secrets our components read. An identity without read access to Secrets (for example the read-only in-cluster
# Job) can't tell "missing" from "not allowed": say so instead of reporting them missing.
SEC_NS=yes; kc auth can-i get secrets -n "$NS" >/dev/null 2>&1 || SEC_NS=no
SEC_OP=yes; kc auth can-i get secrets -n e6operator >/dev/null 2>&1 || SEC_OP=no
if [ "$SEC_NS" = no ]; then
  WARN 2.1 "this identity can't read Secrets in $NS: secrets $WS-cp-verifier, envoy-tls and the console signing key not checked (run as an identity that can, or check them by hand)"
else
for s in "$WS-cp-verifier" envoy-tls; do
  kc -n "$NS" get secret "$s" >/dev/null 2>&1 && PASS 2.1 "secret $s present" || FAIL 2.1 "secret $s missing in $NS"; done
fi
# The console JWT signing key exists only when the operator runs console machine auth (newer
# operators, on by default there). Require it only if the console Deployment mounts it.
JWTS=$(kc -n "$NS" get deploy -o json 2>/dev/null | jq -r '[.items[]|select(.metadata.name|startswith("e6-console"))|.spec.template.spec.volumes[]?|.secret.secretName // empty|select(endswith("-jwt-signing-key"))][0] // empty')
if [ -n "$JWTS" ] && [ "$SEC_NS" = no ]; then :
elif [ -n "$JWTS" ]; then kc -n "$NS" get secret "$JWTS" >/dev/null 2>&1 && PASS 2.1 "secret $JWTS present" || FAIL 2.1 "secret $JWTS missing in $NS: the console mounts it, so console pods can't start"
else INFO 2.1 "console doesn't mount a JWT signing key (machine auth off, or older operator)"; fi
if [ "$SEC_OP" = no ]; then WARN 2.1 "this identity can't read Secrets in e6operator: cp-verifier-shared not checked"
else kc -n e6operator get secret cp-verifier-shared >/dev/null 2>&1 && PASS 2.1 "secret e6operator/cp-verifier-shared present" \
  || FAIL 2.1 "secret e6operator/cp-verifier-shared missing (service tokens get 401)"; fi
fi

# ---------- 2.2 Nodes ----------
if ! skip 2.2; then
echo; echo "== 2.2 Nodes"
# resource locks (governance teams lock shared RGs): ReadOnly on the node RG stops every VM / NIC / disk / LB change;
# CanNotDelete there stops scale-down and suspend from deleting VMs and disks. lock_check <row> <cluster-rg> <node-rg> [vnet subnet ids...]
lock_check(){ local row=$1 crg=$2 nrg=$3 pairs="" r lk n=0; shift 3
  pairs="cluster=$crg node=$nrg"
  for s in "$@"; do r=$(sed -E 's#.*/resource[gG]roups/([^/]+)/.*#\1#' <<<"$s"); pairs="$pairs vnet=$r"; done
  LKO=$(for p in $pairs; do echo "$p"; done | awk -F= '{k=tolower($2)} !(k in s){s[k]=1; print}')
  for p in $LKO; do role=${p%%=*}; rg=${p#*=}
    lk=$(Z lock list -g "$rg" 2>/dev/null | jq -r '.[]|"\(.level)|\(.name)|\(.id|split("/providers/Microsoft.Authorization/locks")[0]|split("/")|last)"' | sort -u)
    [ -z "$lk" ] && continue
    while IFS='|' read -r lvl name scope; do n=$((n+1))
      case "$role:$lvl" in
        node:ReadOnly) v FAIL $row "BLOCKER: ReadOnly lock '$name' on the node resource group $rg (set at $scope): Karpenter / AKS can't create or delete VMs, NICs, disks, LB rules or public IPs, so no engine nodes launch and our Envoy LB never gets an IP. Remove it, or exempt the node RG";;
        node:CanNotDelete) v WARN $row "CanNotDelete lock '$name' on the node resource group $rg: scale-down, cluster suspend and upgrades can't delete VMs / disks (nodes and costs pile up, AKS upgrade fails)";;
        cluster:ReadOnly) v FAIL $row "BLOCKER: ReadOnly lock '$name' on the cluster resource group $rg: our install can't create identities, role assignments, storage or update the AKS cluster";;
        cluster:CanNotDelete) v WARN $row "CanNotDelete lock '$name' on the cluster resource group $rg: fine for install; uninstall / workspace delete can't remove what we create there";;
        vnet:ReadOnly) v FAIL $row "BLOCKER: ReadOnly lock '$name' on the VNet resource group $rg: new node NICs can't join the subnet, so no nodes launch";;
        vnet:CanNotDelete) v INFO $row "CanNotDelete lock '$name' on the VNet resource group $rg (harmless for us)";;
        *) v INFO $row "lock '$name' ($lvl) on $role resource group $rg";;
      esac
    done <<<"$lk"
  done
  [ "$n" = 0 ] && v PASS $row "no resource locks on the cluster / node / VNet resource groups"; }
lock_check 2.2 "$RG" "$NRG" $( (jq -r '.agentPoolProfiles[].vnetSubnetId // empty' <<<"$CL"; kc get aksnodeclass -o json 2>/dev/null | jq -r '.items[].spec.vnetSubnetID // empty') | sort -fu)
builtin 2.2
KR=$(kc -n kube-system get deploy karpenter -o jsonpath='{.status.readyReplicas}/{.spec.replicas}' 2>/dev/null)
NAP=$(jq -r '.nodeProvisioningProfile.mode // empty' <<<"$CL")
if [ -n "$KR" ]; then [ "${KR%/*}" = "${KR#*/}" ] && PASS 2.2 "Karpenter $KR ready" || FAIL 2.2 "Karpenter only $KR ready: no new nodes"
else [ "$NAP" = Auto ] && INFO 2.2 "Karpenter is AKS node auto-provisioning (managed)" || FAIL 2.2 "no Karpenter deployment in kube-system"; fi
for p in $NP $(kc get nodepools -o name 2>/dev/null | sed 's|.*/||' | grep "^$WS-platform" ); do
  st=$(kc get nodepool "$p" -o json 2>/dev/null | jq -r '[.status.conditions[]?|select(.type=="Ready")][0]|"\(.status)|\(.message)"')
  case $st in True*) PASS 2.2 "NodePool $p Ready";; "") FAIL 2.2 "NodePool $p not found";; *) FAIL 2.2 "NodePool $p not Ready: ${st#*|}";; esac
  # limits: cpu 0 (or below what is already running) = Karpenter launches nothing more; name who set it
  lim=$(kc get nodepool "$p" -o json 2>/dev/null | jq -r '"\(.spec.limits.cpu // "")|\(.status.resources.cpu // "0")|\(.metadata.annotations // {} | to_entries | map(select(.key|test("prior-limits|paused|suspend";"i"))|"\(.key)=\(.value)") | join(" "))"')
  lc=${lim%%|*}; rest=${lim#*|}; used=${rest%%|*}; note=${rest#*|}
  if [ "$lc" = 0 ] || [ "$lc" = 0m ]; then FAIL 2.2 "NodePool $p has limits.cpu=0: Karpenter launches no nodes, so workspace pods stay Pending${note:+ (set by: $note)}"
  elif [ -n "$lc" ]; then INFO 2.2 "NodePool $p limits.cpu=$lc (in use: $used)"; fi
  nc=$(kc get nodepool "$p" -o jsonpath='{.spec.template.spec.nodeClassRef.name}' 2>/dev/null)
  [ -n "$nc" ] && { st=$(kc get aksnodeclass "$nc" -o json 2>/dev/null | jq -r '[.status.conditions[]?|select(.type=="Ready")][0]|"\(.status)|\(.message)"')
    case $st in True*) PASS 2.2 "AKSNodeClass $nc Ready";;
      *) why=$(kc get aksnodeclass "$nc" -o json | jq -r '[.status.conditions[]?|select(.status=="False" and .type!="Ready" and .type!="ValidationSucceeded")|"\(.type): \(.message)"]|join("; ")')
         sel=$(kc get aksnodeclass "$nc" -o json | jq -c '{vnetSubnetID:(.spec.vnetSubnetID // "cluster default"),imageFamily:.spec.imageFamily}')
         FAIL 2.2 "AKSNodeClass $nc not Ready: ${why:-${st#*|}} ($sel): no new nodes for this workspace";; esac; }
done
# NodeClaims stuck (launch failed: quota, SKU not available, subnet full) for more than 10 minutes
kc get nodeclaims -o json 2>/dev/null | jq -r --arg ws "$WS" --argjson now "$(date +%s)" '.items[]|select((.metadata.labels["karpenter.sh/nodepool"]//"")|startswith($ws))|
  select(($now - (.metadata.creationTimestamp|fromdateiso8601)) > 600)|
  [.status.conditions[]?|select(.status!="True" and (.type=="Launched" or .type=="Registered" or .type=="Initialized"))][0] as $c|
  select($c)|"\(.metadata.name) \($c.type)=\($c.status): \($c.message|tostring|.[0:180])"' |
  while read -r line; do FAIL 2.2 "NodeClaim $line"; done
NCL=$(kc get nodeclaims -o json 2>/dev/null | jq --arg ws "$WS" '[.items[]|select((.metadata.labels["karpenter.sh/nodepool"]//"")|startswith($ws))]|length')
INFO 2.2 "${NCL:-0} NodeClaim(s) for this workspace"
if [ -n "$NP" ]; then
  TAINTS=$(kc get nodepool "$NP" -o json | jq -c '[.spec.template.spec.taints[]?|{key,value,effect}]')
  TOL=$(jq -c '[.spec.tolerations[]?|{key,value,effect}]' <<<"$NSC")
  MISS=$(jq -rn --argjson t "$TAINTS" --argjson o "$TOL" '$t[]|. as $x|select([$o[]|select(.key==$x.key and ((.value//null)==null or .value==$x.value) and ((.effect//null)==null or .effect==$x.effect))]|length==0)|"\(.key)=\(.value):\(.effect)"')
  [ -z "$MISS" ] && PASS 2.2 "workspace tolerations match NodePool $NP taints" || FAIL 2.2 "NodePool $NP taint(s) not tolerated by the workspace: $MISS"
  cat >"$TMP/pod.yaml" <<EOF
apiVersion: v1
kind: Pod
metadata: {name: e6-preflight-nodecheck, namespace: $NS, labels: {app.kubernetes.io/part-of: e6data, azure.workload.identity/use: "true"}}
spec:
  serviceAccountName: ${WS}-engine
  nodeSelector: {karpenter.sh/nodepool: $NP}
  tolerations: $(jq -c '.spec.tolerations // []' <<<"$NSC")
  containers: [{name: c, image: mcr.microsoft.com/azurelinux/busybox:1.36, command: ["true"], resources: {requests: {cpu: 100m, memory: 64Mi}}}]
EOF
  # the dry run needs our own right to create pods here; without it Kubernetes refuses before admission runs,
  # which says nothing about the cluster: report "not checked" instead of a false FAIL
  if ! kc auth can-i create pods -n "$NS" >/dev/null 2>&1; then
    WARN 2.2 "admission dry run not checked: this identity can't create pods in $NS (run as an identity that can before treating it as a cluster problem)"
  else
    out=$(kc create --dry-run=server -f "$TMP/pod.yaml" 2>&1)
    [ $? = 0 ] && PASS 2.2 "dry run: a pod on NodePool $NP passes admission" || FAIL 2.2 "dry run of a pod on NodePool $NP rejected: $(tail -1 <<<"$out" | cut -c1-220)"
  fi
fi
fi

# ---------- 2.3 Identity (Workload Identity) ----------
if ! skip 2.3; then
echo; echo "== 2.3 Identity"
ISS=$(jq -r '.oidcIssuerProfile.issuerUrl // empty' <<<"$CL")
[ "$(jq -r '.oidcIssuerProfile.enabled' <<<"$CL")" = true ] && PASS 2.3 "OIDC issuer on" || FAIL 2.3 "OIDC issuer off: Workload Identity can't work"
[ "$(jq -r '.securityProfile.workloadIdentity.enabled // false' <<<"$CL")" = true ] && PASS 2.3 "Workload Identity on" || FAIL 2.3 "Workload Identity off: pods get no Azure tokens"
WH=$(kc -n kube-system get deploy azure-wi-webhook-controller-manager -o jsonpath='{.status.readyReplicas}/{.spec.replicas}' 2>/dev/null)
[ -n "$WH" ] && { [ "${WH%/*}" = "${WH#*/}" ] && PASS 2.3 "Workload Identity webhook $WH ready" || FAIL 2.3 "Workload Identity webhook only $WH ready: new pods start without Azure tokens"; }
NEEDS_AZ="console data laminar metriq copilot"   # components that call Azure (storage, compute, pricing)
IDS=$(Z identity list 2>/dev/null || echo '[]')
jq -r '.spec.serviceAccounts|to_entries[]|"\(.key) \(.value)"' <<<"$NSC" >"$TMP/sas"
while read -r comp sa; do
  kc -n "$NS" get sa "$sa" >/dev/null 2>&1 || { FAIL 2.3 "$comp: service account $sa missing"; continue; }
  need=no; case " $NEEDS_AZ " in *" $comp "*) need=yes;; esac
  lv(){ [ $need = yes ] && echo FAIL || echo INFO; }
  cid=$(kc -n "$NS" get sa "$sa" -o jsonpath='{.metadata.annotations.azure\.workload\.identity/client-id}')
  if [ -z "$cid" ]; then v "$(lv)" 2.3 "$comp ($sa): no azure.workload.identity/client-id annotation$( [ $need = no ] && echo " (not needed)")"; continue; fi
  idj=$(jq -c --arg c "$cid" '[.[]|select(.clientId==$c)][0] // empty' <<<"$IDS")
  if [ -z "$idj" ]; then v "$(lv)" 2.3 "$comp ($sa): managed identity with client id $cid not found in the subscription (deleted?)"; continue; fi
  iname=$(jq -r .name <<<"$idj"); irg=$(jq -r .resourceGroup <<<"$idj"); pid=$(jq -r .principalId <<<"$idj")
  FC=$(Z identity federated-credential list -g "$irg" --identity-name "$iname" 2>/dev/null || echo '[]')
  sub="system:serviceaccount:$NS:$sa"
  m=$(jq -r --arg s "$sub" --arg i "$ISS" '[.[]|select(.subject==$s)]|if length==0 then "none" elif any(.[]; .issuer==$i and (.audiences|index("api://AzureADTokenExchange"))) then "ok" else "badissuer \(.[0].issuer)" end' <<<"$FC")
  case $m in
    ok) PASS 2.3 "$comp ($sa) -> $iname (federated credential ok)"; echo "$comp $pid $iname" >>"$ROLES";;
    none) if [ $need = yes ]; then FAIL 2.3 "$comp ($sa): $iname has no federated credential for $sub: token exchange fails (AADSTS700213), no Azure access for new pods, running ones until their token expires (up to 24h)"
          else INFO 2.3 "$comp ($sa): no federated credential on $iname (not needed)"; fi;;
    *) FAIL 2.3 "$comp ($sa): federated credential issuer ${m#badissuer } isn't this cluster's ($ISS)";;
  esac
  # running pods with this SA got the token injected
  kc -n "$NS" get pods -o json | jq -r --arg s "$sa" '.items[]|select(.spec.serviceAccountName==$s and .status.phase=="Running")|
    select([.spec.containers[].env[]?.name]|index("AZURE_FEDERATED_TOKEN_FILE")|not)|.metadata.name' |
    while read -r p; do v "$(lv)" 2.3 "$comp: pod $p has no Azure token injected (label azure.workload.identity/use missing, or webhook was down when it started)"; done
done <"$TMP/sas"
OPSA=$(kc -n e6operator get deploy -o json | jq -r '[.items[]|select(.metadata.name|test("e6operator"))][0].spec.template.spec.serviceAccountName // "e6operator"')
CONSA=$(jq -r '.spec.serviceAccounts.console' <<<"$NSC")
canI(){ kc auth can-i "$2" "$3" -n "${4:-$NS}" --as="system:serviceaccount:$1" 2>/dev/null; }
for t in "e6operator:$OPSA create deployments" "e6operator:$OPSA create services" "e6operator:$OPSA patch pods" "e6operator:$OPSA update queryservices.e6data.io/status" \
         "$NS:$CONSA create queryservices.e6data.io" "$NS:$CONSA create metadataservices.e6data.io" "$NS:$CONSA patch namespaceconfigs.e6data.io" "$NS:$CONSA get secrets"; do
  set -- $t
  # asking "can X do this" needs permission to impersonate X's service account in X's namespace
  if ! kc auth can-i impersonate serviceaccounts -n "${1%%:*}" >/dev/null 2>&1; then
    case " ${NOIMP:-} " in *" ${1%%:*} "*) ;; *) NOIMP="${NOIMP:-} ${1%%:*}"
      WARN 2.3 "RBAC of ${1#*:} not checked: this identity can't impersonate service accounts in ${1%%:*} (run as an identity that can, for example cluster-admin)";; esac
    continue; fi
  [ "$(canI "$1" "$2" "$3")" = yes ] && PASS 2.3 "RBAC: ${1#*:} can $2 $3" || FAIL 2.3 "RBAC: ${1#*:} can't $2 $3 in $NS"
done
fi

# ---------- 2.4 Permissions (metadata storage account) ----------
if ! skip 2.4; then
echo; echo "== 2.4 Permissions"
[ -s "$ROLES" ] || INFO 2.4 "per-role permission checks need row 2.3 too: run ROWS=\"2.3 2.4\""
builtin 2.4
CONT=$(sed -E 's#^[a-z]+://([^@]+)@.*#\1#' <<<"$STORE"); ACCT=$(sed -E 's#^[a-z]+://[^@]+@([^.]+)\..*#\1#' <<<"$STORE")
if [ -z "$ACCT" ] || [ "$ACCT" = "$STORE" ]; then WARN 2.4 "storageBackend '$STORE' isn't an Azure storage URL; storage checks skipped"
else
  SA=$(Z storage account show -n "$ACCT" 2>"$TMP/e") || { FAIL 2.4 "storage account $ACCT not readable: $(tail -1 "$TMP/e"|cut -c1-150)"; SA=""; }
fi
if [ -n "${SA:-}" ]; then
  AID=$(jq -r .id <<<"$SA"); SRG=$(jq -r .resourceGroup <<<"$SA"); SL=$(jq -r .location <<<"$SA")
  [ "$SL" = "$LOC" ] && PASS 2.4 "storage account $ACCT in $LOC" || WARN 2.4 "storage account $ACCT is in $SL, cluster in $LOC (cross-region traffic cost)"
  [ "$(jq -r .isHnsEnabled <<<"$SA")" = true ] && PASS 2.4 "$ACCT has hierarchical namespace (ADLS Gen2, needed for dfs URLs)" || FAIL 2.4 "$ACCT has no hierarchical namespace: our dfs.core.windows.net paths don't work"
  Z storage container-rm show --storage-account "$ACCT" -g "$SRG" -n "$CONT" >/dev/null 2>&1 && PASS 2.4 "container $CONT exists" || FAIL 2.4 "container $CONT missing in $ACCT"
  KS=$(jq -r .encryption.keySource <<<"$SA")
  [ "$KS" = Microsoft.Keyvault ] && INFO 2.4 "encrypted with customer key $(jq -r '.encryption.keyVaultProperties.keyName' <<<"$SA") in $(jq -r '.encryption.keyVaultProperties.keyVaultUri' <<<"$SA") (storage account's identity needs key access)" \
    || INFO 2.4 "Microsoft-managed encryption (no key permission needed)"
  # network: can our nodes reach it?
  PNA=$(jq -r '.publicNetworkAccess // "Enabled"' <<<"$SA"); DEF=$(jq -r '.networkRuleSet.defaultAction' <<<"$SA")
  PE=$(jq -r '[.privateEndpointConnections[]?|select(.privateLinkServiceConnectionState.status=="Approved")]|length' <<<"$SA")
  NSUBS=$( (jq -r '.agentPoolProfiles[].vnetSubnetId // empty' <<<"$CL"; kc get aksnodeclass -o json 2>/dev/null | jq -r '.items[].spec.vnetSubnetID // empty') | tr 'A-Z' 'a-z' | sort -u)
  if [ "$PNA" = Disabled ]; then
    [ "$PE" -gt 0 ] && INFO 2.4 "$ACCT: public access off, $PE private endpoint(s); pods must resolve $ACCT.dfs.core.windows.net to it (egress test checks)" \
      || FAIL 2.4 "$ACCT: public network access disabled and no approved private endpoint: nothing can reach it"
  elif [ "$DEF" = Deny ]; then
    VR=$(jq -r '.networkRuleSet.virtualNetworkRules[]?|.virtualNetworkResourceId' <<<"$SA" | tr 'A-Z' 'a-z')
    OUTIPS=$(for i in $(jq -r '.networkProfile.loadBalancerProfile.effectiveOutboundIPs[]?.id' <<<"$CL"); do Z network public-ip show --ids "$i" | jq -r .ipAddress; done)
    IPR=$(jq -r '.networkRuleSet.ipRules[]?.ipAddressOrRange' <<<"$SA")
    for s in $NSUBS; do
      ipok=""; [ -n "$OUTIPS" ] && [ -n "$(comm -12 <(sort <<<"$OUTIPS") <(sort <<<"$IPR"))" ] && ipok=yes
      if grep -qx "$s" <<<"$VR"; then
        se=$(Z network vnet subnet show --ids "$s" 2>/dev/null | jq -r '[.serviceEndpoints[]?|select(.service=="Microsoft.Storage" or .service=="Microsoft.Storage.Global")]|length')
        [ "${se:-0}" -gt 0 ] && PASS 2.4 "$ACCT firewall allows node subnet ${s##*/} (Microsoft.Storage service endpoint on)" \
          || FAIL 2.4 "$ACCT firewall lists node subnet ${s##*/}, but the subnet has no Microsoft.Storage service endpoint: traffic doesn't match the rule, 403"
      elif [ "$PE" -gt 0 ]; then INFO 2.4 "$ACCT firewall doesn't list node subnet ${s##*/}; relies on its private endpoint"
      elif [ -n "$ipok" ] && [ "$SL" != "$LOC" ]; then PASS 2.4 "$ACCT firewall allows the cluster's outbound IP (storage in another region)"
      elif [ -n "$ipok" ]; then FAIL 2.4 "$ACCT firewall allows only the cluster's outbound IP, but IP rules don't apply to traffic from the same region ($LOC): pods still get 403; needs a VNet rule for node subnet ${s##*/} (service endpoint) or a private endpoint"
      else FAIL 2.4 "$ACCT firewall (default Deny) doesn't allow node subnet ${s##*/}, the cluster's outbound IP, or a private endpoint: engine and console get 403 AuthorizationFailure"; fi
    done
  else PASS 2.4 "$ACCT network: public access, default Allow"; fi
  # private endpoint DNS: pods only use the private endpoint if $ACCT.<dfs|blob>.core.windows.net resolves to it, i.e. the
  # endpoint's private DNS zone is linked to the node VNet (or the VNet's custom DNS forwards to Azure DNS). Otherwise the
  # name resolves to the public IP: with public access off / default Deny that is a 403 AuthorizationFailure.
  if [ "$PE" -gt 0 ]; then
    STRICT=""; { [ "$PNA" = Disabled ] || [ "$DEF" = Deny ]; } && STRICT=1
    NVNETS=$(for x in $NSUBS; do echo "${x%/subnets/*}"; done | sort -u)
    CDNS=$(for vn in $NVNETS; do Z network vnet show --ids "$vn" 2>/dev/null | jq -r '.dhcpOptions.dnsServers[]?'; done | sort -u | paste -sd' ' -)
    for peid in $(jq -r '.privateEndpointConnections[]?|select(.privateLinkServiceConnectionState.status=="Approved")|.privateEndpoint.id' <<<"$SA"); do
      PEJ=$(Z network private-endpoint show --ids "$peid" 2>/dev/null) || { WARN 2.4 "can't read private endpoint ${peid##*/}"; continue; }
      PEN=$(jq -r .name <<<"$PEJ"); PERG=$(jq -r .resourceGroup <<<"$PEJ")
      GRP=$(jq -r '[.privateLinkServiceConnections[]?.groupIds[]?, .manualPrivateLinkServiceConnections[]?.groupIds[]?][0] // "?"' <<<"$PEJ")
      FQDN="$ACCT.$GRP.core.windows.net"
      PEVNET=$(jq -r '.subnet.id' <<<"$PEJ" | sed 's#/subnets/.*##' | tr 'A-Z' 'a-z')
      ZONES=$(Z network private-endpoint dns-zone-group list --endpoint-name "$PEN" -g "$PERG" 2>/dev/null | jq -r '.[].privateDnsZoneConfigs[]?.privateDnsZoneId')
      if [ -z "$ZONES" ]; then
        if [ -n "$CDNS" ]; then WARN 2.4 "private endpoint $PEN ($GRP) has no private DNS zone group; node VNet uses custom DNS ($CDNS): it must resolve $FQDN to the endpoint's private IP"
        elif [ -n "$STRICT" ]; then FAIL 2.4 "private endpoint $PEN ($GRP) has no private DNS zone: $FQDN resolves to the public IP, which $ACCT blocks: engine and console get 403 AuthorizationFailure"
        else WARN 2.4 "private endpoint $PEN ($GRP) has no private DNS zone: pods reach $FQDN over its public IP, not the endpoint"; fi
        continue; fi
      for z in $ZONES; do
        ZN=${z##*/}; ZRG=$(cut -d/ -f5 <<<"$z")
        LINKS=$(Z network private-dns link vnet list --zone-name "$ZN" -g "$ZRG" --subscription "$(cut -d/ -f3 <<<"$z")" 2>/dev/null | jq -r '.[].virtualNetwork.id' | tr 'A-Z' 'a-z')
        for vn in $NVNETS; do
          if grep -qx "$vn" <<<"$LINKS"; then PASS 2.4 "private DNS zone $ZN is linked to node VNet ${vn##*/}: pods resolve $FQDN to private endpoint $PEN"
          elif [ -n "$CDNS" ]; then WARN 2.4 "private DNS zone $ZN isn't linked to node VNet ${vn##*/}, which uses custom DNS ($CDNS): it must forward to Azure DNS (168.63.129.16) from a VNet linked to $ZN, or pods resolve $FQDN to the public IP"
          elif [ "$PEVNET" = "$vn" ]; then WARN 2.4 "private DNS zone $ZN isn't linked to node VNet ${vn##*/}: pods resolve $FQDN to the public IP. Tested: with $PEN in that same VNet Azure still lets them in (even with public access off), but don't rely on it; link $ZN to ${vn##*/}"
          elif [ -n "$STRICT" ]; then FAIL 2.4 "private DNS zone $ZN isn't linked to node VNet ${vn##*/}: pods resolve $FQDN to the public IP, which $ACCT blocks (public access off / default Deny), so engine and console get 403 AuthorizationFailure. Link $ZN to ${vn##*/}"
          else WARN 2.4 "private DNS zone $ZN isn't linked to node VNet ${vn##*/}: pods reach $FQDN over its public IP, not private endpoint $PEN (breaks once public access is turned off). Link $ZN to ${vn##*/}"; fi
        done
      done
    done
  fi
  # role assignments of our identities on the container (inherited included), and deny assignments
  CID_SCOPE="$AID/blobServices/default/containers/$CONT"
  DENY=$(Z rest --method get --url "https://management.azure.com$AID/providers/Microsoft.Authorization/denyAssignments?api-version=2022-04-01" 2>/dev/null | jq -c '.value // []')
  while read -r comp pid iname; do
    case $comp in data|console) ;; *) continue;; esac
    RA=$(Z role assignment list --assignee "$pid" --scope "$CID_SCOPE" --include-inherited 2>/dev/null || echo '[]')
    good=$(jq -r '[.[]|select(.roleDefinitionName|test("^Storage Blob Data (Contributor|Owner)$"))]|first|"\(.roleDefinitionName) at \(.scope|split("/")|.[-1]) \(.condition // "")"' <<<"$RA")
    if [ "$good" != null ] && [ -n "$good" ]; then
      cond=$(jq -r '[.[]|select(.roleDefinitionName|test("^Storage Blob Data (Contributor|Owner)$"))][0].condition // empty' <<<"$RA")
      [ -n "$cond" ] && WARN 2.4 "$comp ($iname): blob role has a condition, may limit paths: $(cut -c1-160 <<<"$cond")" || PASS 2.4 "$comp ($iname): $(cut -d' ' -f1-6 <<<"$good")"
    else
      other=$(jq -r '[.[].roleDefinitionName]|unique|join(", ")' <<<"$RA")
      FAIL 2.4 "$comp ($iname): no Storage Blob Data Contributor/Owner on $ACCT/$CONT (has: ${other:-nothing}): reads/writes get 403"
    fi
    jq -r --arg p "$pid" '.[]|select(any(.principals[]; .id==$p or .id=="00000000-0000-0000-0000-000000000000") and (any(.excludePrincipals[]?; .id==$p)|not))|
      select(any(.permissions[]; any((.dataActions//[])[]; test("blobs|\\*"))))|.denyAssignmentName' <<<"$DENY" |
      while read -r d; do FAIL 2.4 "$comp ($iname): deny assignment '$d' blocks blob access on $ACCT"; done
  done <"$ROLES"
fi
INFO 2.4 "customer storage / catalogs are product checks (storage credentials, catalog refresh), not covered here"
fi
# ---------- 2.5 Network ----------
if ! skip 2.5; then
echo; echo "== 2.5 Network"
coredns_check 2.5 kc $(az_hosts)
builtin 2.5
# node subnets: NSG outbound denies and default route (built-in checks don't cover these on Azure yet)
NSUBS=$( (jq -r '.agentPoolProfiles[].vnetSubnetId // empty' <<<"$CL"; kc get aksnodeclass -o json 2>/dev/null | jq -r '.items[].spec.vnetSubnetID // empty') | sort -fu)
[ -z "$NSUBS" ] && INFO 2.5 "AKS-managed VNet (no custom node subnet)"
for s in $NSUBS; do
  SNJ=$(Z network vnet subnet show --ids "$s" 2>/dev/null) || { WARN 2.5 "can't read node subnet ${s##*/}"; continue; }
  NSG=$(jq -r '.networkSecurityGroup.id // empty' <<<"$SNJ")
  if [ -n "$NSG" ]; then
    D=$(Z network nsg show --ids "$NSG" | jq -r '[.securityRules[]|select(.direction=="Outbound" and .access=="Deny" and (.destinationAddressPrefix=="Internet" or .destinationAddressPrefix=="*" or .destinationAddressPrefix=="0.0.0.0/0") and (.destinationPortRange=="*" or .destinationPortRange=="443" or ((.destinationPortRanges//[])|index("443"))))|"\(.name) (prio \(.priority))"]|join(", ")')
    [ -n "$D" ] && WARN 2.5 "subnet ${s##*/} NSG ${NSG##*/} denies outbound 443 to the internet: $D (only allowed paths work; egress test decides)" || PASS 2.5 "subnet ${s##*/} NSG ${NSG##*/}: no outbound 443 deny"
  else INFO 2.5 "subnet ${s##*/} has no NSG"; fi
  RT=$(jq -r '.routeTable.id // empty' <<<"$SNJ")
  if [ -n "$RT" ]; then
    dr=$(Z network route-table show --ids "$RT" | jq -r '[.routes[]|select(.addressPrefix=="0.0.0.0/0")|"\(.nextHopType) \(.nextHopIpAddress // "")"][0] // empty')
    [ -n "$dr" ] && INFO 2.5 "subnet ${s##*/} default route via $dr (firewall / NVA must allow our hosts)" || INFO 2.5 "subnet ${s##*/} route table ${RT##*/} has no default route override"
  fi
done
INFO 2.5 "outbound type: $(jq -r '.networkProfile.outboundType' <<<"$CL")"
ENV=$(kc -n "$NS" get pod "$CON" -o json 2>/dev/null | jq -r '.spec.containers[0].env[]?|select(.name|test("PROXY";"i"))|.name' | sort -u | tr '\n' ' ')
[ -n "$ENV" ] && INFO 2.5 "console has proxy settings: $ENV" || INFO 2.5 "no HTTP(S)_PROXY set on the console (direct egress)"
# Envoy fetches the control plane's JWKS to validate user tokens
ENVOY=$(kc -n "$NS" get pods -o json | jq -r '[.items[]|select(.metadata.name|test("qr-envoy"))|select(.status.phase=="Running")][0].metadata.name // empty')
if [ -n "$ENVOY" ]; then
  ST=$(raw "/api/v1/namespaces/$NS/pods/$ENVOY:9901/proxy/stats")
  ff=$(grep -E 'jwt_authn\.jwks_fetch_failed' <<<"$ST" | awk -F': ' '{s+=$2} END{print s+0}')
  hf=$(raw "/api/v1/namespaces/$NS/pods/$ENVOY:9901/proxy/clusters" | grep -E '^jwt_jwks::.*health_flags::' | grep -vc 'healthy$')
  jh=$(raw "/api/v1/namespaces/$NS/pods/$ENVOY:9901/proxy/clusters" | grep -E '^jwt_jwks::.*hostname::' | head -1 | sed 's/.*:://')
  if [ -z "$ST" ]; then WARN 2.5 "can't read Envoy admin stats ($ENVOY:9901)"
  elif [ "$ff" -gt 0 ]; then FAIL 2.5 "Envoy failed to fetch the JWKS from ${jh:-control plane} $ff time(s): users can't log in to the workspace"
  elif [ "$hf" -gt 0 ]; then FAIL 2.5 "Envoy JWKS cluster (${jh:-control plane}) has $hf unhealthy host(s)"
  else PASS 2.5 "Envoy reaches the JWKS at ${jh:-control plane} (no fetch failures)"; fi
else FAIL 2.5 "no Running Envoy (qr-envoy) pod in $NS: nothing accepts user connections"
fi
# NetworkPolicies on our namespace: who enforces them, and does any egress policy leave out HTTPS to the internet
ENF=""
case $(jq -r '.networkProfile.networkPolicy // "none"' <<<"$CL") in cilium) ENF="Cilium";; azure) ENF="Azure NPM";; calico) ENF="Calico";; *) ENF="";; esac
# cluster-wide network policies (zero-trust setups): unlike NetworkPolicies they hit NEW namespaces, ours included.
# cw_np <row> <kubectl> <namespaces...>: for each policy that denies and selects (or may select) a pod in our namespaces
cw_np(){ local row=$1 kk=$2 hit=0 any=0 out; shift 2
  local nsj; nsj=$(printf '%s\n' "$@" | jq -R . | jq -sc .)
  out=$( {
    $kk get clusternetworkpolicies.networking.k8s.aws -o json 2>/dev/null | jq -c '.items[]?|{k:"EKS ClusterNetworkPolicy",n:.metadata.name,tier:.spec.tier,
       deny:([(.spec.ingress//[])[],(.spec.egress//[])[]]|map(select(.action=="Deny"))|map(.name // "rule")),
       dirs:([if ([(.spec.ingress//[])[]|select(.action=="Deny")]|length)>0 then "ingress" else empty end, if ([(.spec.egress//[])[]|select(.action=="Deny")]|length)>0 then "egress" else empty end]),
       nssel:(.spec.subject.namespaces // null), podsel:(.spec.subject.pods // null)}'
    $kk get ciliumclusterwidenetworkpolicies.cilium.io -o json 2>/dev/null | jq -c '.items[]?|(.specs // [.spec])[]? as $s|{k:"CiliumClusterwideNetworkPolicy",n:.metadata.name,
       deny:["default-deny"], dirs:([if ($s.ingress or $s.ingressDeny) then "ingress" else empty end, if ($s.egress or $s.egressDeny) then "egress" else empty end]),
       epsel:($s.endpointSelector // {}), nodesel:($s.nodeSelector // null)}'
    $kk get globalnetworkpolicies.crd.projectcalico.org -o json 2>/dev/null | jq -c '.items[]?|{k:"Calico GlobalNetworkPolicy",n:.metadata.name,deny:["types: \((.spec.types//[])|join(","))"],dirs:(.spec.types//[]|map(ascii_downcase)),calsel:(.spec.selector // "all()"),nssel2:(.spec.namespaceSelector // "")}'
    for k in adminnetworkpolicies baselineadminnetworkpolicies; do $kk get $k.policy.networking.k8s.io -o json 2>/dev/null | jq -c --arg k $k '.items[]?|{k:$k,n:.metadata.name,deny:([(.spec.ingress//[])[],(.spec.egress//[])[]]|map(select(.action=="Deny"))|map(.name//"rule")),dirs:["ingress/egress"],nssel:(.spec.subject.namespaces // null)}'; done
  } | jq -rc --argjson ns "$nsj" '
    def sel($l): ((.matchLabels//{})|to_entries|all(. as $e|$l[$e.key]==$e.value)) and
      ((.matchExpressions//[])|all(. as $x|($l[$x.key]) as $v|
        if $x.operator=="In" then ($v!=null and (($x.values|index($v))!=null)) elif $x.operator=="NotIn" then ($v==null or (($x.values|index($v))==null))
        elif $x.operator=="Exists" then $v!=null else $v==null end));
    select((.deny|length)>0 and (.nodesel==null))
    | . as $p
    | [$ns[]|select(
        if $p.nssel then ({"kubernetes.io/metadata.name":.} as $l|$p.nssel|sel($l))
        elif $p.epsel then ({"k8s:io.kubernetes.pod.namespace":.,"io.kubernetes.pod.namespace":.,"k8s:io.cilium.k8s.namespace.labels.kubernetes.io/metadata.name":.} as $l|$p.epsel|sel($l))
        elif $p.calsel then (($p.calsel|test("all\\(\\)")) or ($p.calsel|test("!=|!has|not")))
        else true end)] as $hit
    | "\($p.k)|\($p.n)|\($p.dirs|join("+"))|\($hit|join(" "))|\($p.calsel // "")"')
  while IFS='|' read -r k n d h cs; do [ -z "$k" ] && continue; any=1
    if [ -n "$h" ] && [ "$k" = "EKS ClusterNetworkPolicy" ] && [ "${CWNP_EKS_ENFORCED:-yes}" = no ]; then v WARN $row "$k '$n' would deny $d traffic for [$h], but VPC CNI network policy is off so it isn't enforced today: it blocks us the day enforcement is turned on"
    elif [ -n "$h" ]; then hit=1; v FAIL $row "BLOCKER: $k '$n' denies $d traffic for every pod in [$h]$( [ -n "$cs" ] && echo " (selector: $cs)"): our operator webhook, console -> operator, Envoy -> planner, engine and metadata pods can't reach each other. Needs allow rules or an exclusion for our namespaces before install"
    else v INFO $row "$k '$n' ($d) doesn't select our namespaces [$*]"; fi
  done <<<"$out"
  [ $any = 0 ] && v PASS $row "no cluster-wide network policies (EKS ClusterNetworkPolicy / Cilium clusterwide / Calico global / AdminNetworkPolicy)"
  return 0; }
cw_np 2.5 kc e6operator "$NS"
NPS=$(kc -n "$NS" get networkpolicies -o json 2>/dev/null)
NNP=$(jq '.items|length' <<<"${NPS:-{\"items\":[]\}}")
if [ "${NNP:-0}" = 0 ]; then INFO 2.5 "no NetworkPolicies in $NS${ENF:+ (enforced by $ENF)}"
elif [ -z "$ENF" ]; then WARN 2.5 "$NNP NetworkPolicy(ies) in $NS but nothing enforces them (AKS network policy is none): they have no effect today, and will block us the day enforcement is turned on"
else
  INFO 2.5 "$NNP NetworkPolicy(ies) in $NS, enforced by $ENF"
  jq -r '.items[]|select((.spec.policyTypes//[])|index("Egress"))|
    (.spec.egress//[]) as $e|
    select([$e[]|select(((.ports//[])|length==0) or any(.ports[]; .port==443 or .port=="443" or .port=="https"))|
            select(((.to//[])|length==0) or any(.to[]; .ipBlock.cidr=="0.0.0.0/0"))]|length==0)|
    "\(.metadata.name) (selects \(.spec.podSelector|tostring)): egress allowed only to \([$e[]|(.to//[])[]|(.ipBlock.cidr // (if .namespaceSelector=={} then "any namespace" elif .namespaceSelector then "namespaces \(.namespaceSelector|tostring)" else "pods \(.podSelector|tostring)" end))]|unique|join(", ")) ports \(if any($e[]; (.ports//[])|length==0) then "any" else ([$e[]|(.ports//[])[]|.port]|unique|map(tostring)|join(",")) end)"' <<<"$NPS" |
  while read -r line; do FAIL 2.5 "NetworkPolicy $line: no HTTPS to the internet: the control plane, JWKS, monitoring, cloud storage, our registry and, on managed clusters, the Kubernetes API server (outside the cluster) are unreachable; console goes unready"; done
fi
# monitoring: collectors up and exporting
OD=$(kc -n e6operator get ds -o json | jq -r '.items[]|select(.metadata.name|test("otelcol"))|"\(.metadata.name) \(.status.numberReady) \(.status.desiredNumberScheduled)"')
[ -n "$OD" ] && { set -- $OD; [ "$2" = "$3" ] && PASS 2.5 "monitoring collector $1 $2/$3 ready" || FAIL 2.5 "monitoring collector $1 only $2/$3 ready"; } || WARN 2.5 "no otelcol collector daemonset in e6operator"
OP=$(kc -n e6operator get pods -o name | grep otelcol | head -1)
if [ -n "$OP" ]; then
  if ! OL=$(kc -n e6operator logs "$OP" -c otelcol --since=30m 2>&1); then WARN 2.5 "can't read monitoring collector logs ($OP): $(echo "$OL" | head -1 | cut -c1-120)"; OL=""; RD=0; else RD=1; fi
  # deprecated exporters: their errors are not a finding
  EXL=$(grep -iE 'Exporting failed|export.*(error|failed)|dropping data' <<<"$OL" | grep -vi greptime)
  EX=""; [ -n "$EXL" ] && EX="$(grep -c . <<<"$EXL") failed exports in 30 min on $OP, by $(grep -oE 'component.id": "[^"]+' <<<"$EXL" | sed 's/.*"//' | sort | uniq -c | awk '{printf "%s x%s ",$2,$1}'); last: $(tail -1 <<<"$EXL" | grep -oE '"error": "[^}]{0,200}' | sed 's/\\"/"/g' | cut -c11-300)"
  if [ "$RD" = 0 ]; then :
  elif [ -z "$EX" ]; then PASS 2.5 "monitoring collector: no export errors in 30 min (deprecated exporters ignored)"
  elif grep -qE 'no such host|connection refused|i/o timeout|network is unreachable|TLS handshake|x509' <<<"$EXL"; then FAIL 2.5 "metrics/logs can't reach our monitoring (network): $EX"
  elif grep -qE 'Status Code 5|Client.Timeout' <<<"$EXL"; then WARN 2.5 "monitoring backend answers with errors / too slowly (server side, not this cluster's network; check egress test): $EX"
  else FAIL 2.5 "metrics/logs don't reach our monitoring: $EX"; fi
fi
MS=$(kc -n "$NS" get monitoringservices --no-headers 2>/dev/null | wc -l | tr -d ' '); [ "$MS" -gt 0 ] || INFO 2.5 "no MonitoringServices in $NS"
if [ "${EGRESS:-0}" = 1 ]; then
  echo "   -- egress test pod in $NS"; OH=$(kc -n e6operator get cm -o json | jq -r '.items[]|select(.metadata.name|test("otel"))|.data[]' | grep -oE 'endpoint: *"?https://[^/":]+' | sed -E 's#.*https://##' | sort -u | tr '\n' ' ')
  TOLERATIONS=$(jq -c '.spec.tolerations // []' <<<"$NSC") NODE_SELECTOR=$( [ -n "$NP" ] && echo "{\"karpenter.sh/nodepool\":\"$NP\"}") EXTRA_HOSTS="$OH" \
  CLOUD=azure E6_ENV=${E6_ENV:-prod} bash "$HERE/egress-test.sh" "$LOC" "$NS" 2>&1 | sed 's/^/   /' | tee "$TMP/eg"
  NF=$(grep -cE '\[FAIL\]|^ *FAIL' "$TMP/eg"); NW=$(grep -cE '\[WARN\]' "$TMP/eg")
  if grep -qE 'not scheduled|did not run|not admitted' "$TMP/eg"; then FAIL 2.5 "egress test didn't run: $(grep -oE '(not scheduled|did not run|not admitted)[^;]*' "$TMP/eg" | head -1 | cut -c1-200)"
  elif [ "$NF" -gt 0 ]; then FAIL 2.5 "egress test from $NS: $NF host(s) unreachable: $(grep -E '\[FAIL\]' "$TMP/eg" | awk '{print $3}' | head -6 | tr '\n' ' ')"
  elif [ "$NW" -gt 0 ]; then WARN 2.5 "egress test from $NS: $NW warning(s) (see above)"
  else PASS 2.5 "egress test from $NS passed"; fi
else INFO 2.5 "egress test pod skipped (EGRESS=1 to run it in $NS)"; fi
fi

# ---------- 2.6 Endpoint ----------
if ! skip 2.6; then
echo; echo "== 2.6 Endpoint"
builtin 2.6
QRS=$(kc -n "$NS" get queryrouters -o json | jq -c '.items[0].status // {}')
QRSPEC=$(kc -n "$NS" get queryrouters -o json | jq -c '.items[0].spec // {}')
MODE=$(jq -r '.auth.mode // .mode // "merged-single-port"' <<<"$QRSPEC")
HD=$(jq -r '.auth.domain // empty' <<<"$QRSPEC"); [ -z "$HD" ] && HD=$(jq -r '.httpDomain // empty' <<<"$QRS")
GD=""; [ "$MODE" = split ] && GD=$(jq -r '.grpcDomain // empty' <<<"$QRS")
INFO 2.6 "QueryRouter mode $MODE, hostname ${HD:-none}${GD:+, gRPC $GD}"
[ -z "$HD" ] && FAIL 2.6 "QueryRouter has no hostname (auth.domain / status.httpDomain): DNS, certificate and live endpoint checks below can't run"
SVC=$(kc -n "$NS" get svc -o json | jq -c '[.items[]|select(.spec.type=="LoadBalancer")][0] // empty')
LBIP=""
if [ -z "$SVC" ]; then FAIL 2.6 "no LoadBalancer service in $NS"
else
  SN=$(jq -r .metadata.name <<<"$SVC"); LBIP=$(jq -r '.status.loadBalancer.ingress[0].ip // empty' <<<"$SVC")
  PORTS=$(jq -r '[.spec.ports[].port]|join(",")' <<<"$SVC"); SRC=$(jq -r '(.spec.loadBalancerSourceRanges//[])|join(",")' <<<"$SVC")
  INTERNAL=$(jq -r '.metadata.annotations["service.beta.kubernetes.io/azure-load-balancer-internal"] // "false"' <<<"$SVC")
  if [ -z "$LBIP" ]; then
    ev=$(kc -n "$NS" get events --field-selector involvedObject.name="$SN",type=Warning -o json | jq -r '[.items[]|.message]|last // empty' | cut -c1-200)
    FAIL 2.6 "service $SN has no load balancer IP${ev:+: $ev}"
  else PASS 2.6 "service $SN -> $LBIP (ports $PORTS$( [ "$INTERNAL" = true ] && echo ', internal LB'))"; fi
  for p in 443 5432; do grep -qw $p <<<"${PORTS//,/ }" || FAIL 2.6 "service $SN doesn't expose $p"; done
  [ -n "$SRC" ] && INFO 2.6 "allowed source ranges: $SRC" || INFO 2.6 "no loadBalancerSourceRanges: open to any source (IP allowlist enforced in Envoy)"
  if [ -n "$LBIP" ]; then
    # Azure LB in the node resource group: frontend for our IP, rules, probe health per backend
    if [ "$INTERNAL" = true ]; then
      LBJ=$(Z network lb list -g "$NRG" | jq -c --arg ip "$LBIP" '[.[]|select(any(.frontendIPConfigurations[]; .privateIPAddress==$ip))][0] // empty')
      FE=$(jq -r --arg ip "$LBIP" '.frontendIPConfigurations[]|select(.privateIPAddress==$ip)|.id' <<<"$LBJ" 2>/dev/null)
    else
      PIP=$(Z network public-ip list -g "$NRG" | jq -r --arg ip "$LBIP" '[.[]|select(.ipAddress==$ip)][0].id // empty' | tr 'A-Z' 'a-z')
      LBJ=$(Z network lb list -g "$NRG" | jq -c --arg p "$PIP" '[.[]|select(any(.frontendIPConfigurations[]; (.publicIPAddress.id//"")|ascii_downcase==$p))][0] // empty')
      FE=$(jq -r --arg p "$PIP" '.frontendIPConfigurations[]|select((.publicIPAddress.id//"")|ascii_downcase==$p)|.id' <<<"$LBJ" 2>/dev/null)
    fi
    if [ -z "$LBJ" ]; then WARN 2.6 "Azure load balancer for $LBIP not found in $NRG"
    else
      LBN=$(jq -r .name <<<"$LBJ"); LBID=$(jq -r .id <<<"$LBJ")
      for p in 443 5432; do
        r=$(jq -r --arg f "$FE" --argjson p $p '[.loadBalancingRules[]|select(.frontendIPConfiguration.id==$f and .frontendPort==$p)][0]|select(.)|"\(.backendAddressPool.id|split("/")|last)"' <<<"$LBJ")
        [ -n "$r" ] && PASS 2.6 "LB $LBN has a rule for $p (pool $r)" || FAIL 2.6 "LB $LBN has no rule for $LBIP:$p (cloud-controller couldn't sync the service?)"
      done
      # probe health: count backends answering (externalTrafficPolicy Local: only nodes running Envoy answer)
      HB=$(Z monitor metrics list --resource "$LBID" --metric DipAvailability --interval PT1M --offset 10m \
           --filter "FrontendIPAddress eq '$LBIP' and FrontendPort eq '443' and BackendIPAddress eq '*'" 2>/dev/null |
           jq -r '[.value[0].timeseries[]?|([.data[]|.average//empty]|last)//null|select(.!=null)] as $a|"\([$a[]|select(.>0)]|length) \($a|length)"')
      set -- ${HB:-0 0}
      if [ "$2" = 0 ]; then WARN 2.6 "no LB health-probe data for $LBIP:443 in the last 10 min (metrics lag a few minutes)"
      elif [ "$1" -gt 0 ]; then PASS 2.6 "LB health probe: $1 backend(s) answering for $LBIP:443"
      else FAIL 2.6 "LB health probe: no backend answers for $LBIP:443 (Envoy down, or NSG/policy blocks the probe)"; fi
    fi
    # every NSG on the path (AKS-managed NSG in the node resource group + NSGs on the node subnets) must let users reach 443 / 5432.
    # Evaluated like Azure does: rules by priority, default rules included, first match wins. Source = the internet (or the LB's source ranges).
    NSGIDS=$( (Z network nsg list -g "$NRG" | jq -r '.[].id'
              for s in $( (jq -r '.agentPoolProfiles[].vnetSubnetId // empty' <<<"$CL"; kc get aksnodeclass -o json 2>/dev/null | jq -r '.items[].spec.vnetSubnetID // empty') | sort -fu); do
                Z network vnet subnet show --ids "$s" 2>/dev/null | jq -r '.networkSecurityGroup.id // empty'; done) | sort -fu)
    SRCS=${SRC:-Internet}; [ "$INTERNAL" = true ] && SRCS=${SRC:-VirtualNetwork}   # internal LB: users come from their VNet / peering / VPN
    for nid in $NSGIDS; do
      NJ=$(Z network nsg show --ids "$nid" 2>/dev/null) || continue
      where=$(jq -r 'if (.subnets//[])|length>0 then "subnet NSG" else "AKS NSG" end' <<<"$NJ")
      for p in 443 5432; do
        r=$(jq -r --arg ip "$LBIP" --argjson p $p --arg src "$SRCS" '
          def pm: (. as $x|if $x=="*" then true elif ($x|test("-")) then (($x|split("-")|map(tonumber)) as $r|$p>=$r[0] and $p<=$r[1]) else ($x|tonumber)==$p end);
          def anyof(f): (f|map(select(.!=null and .!=""))) ;
          [(.securityRules//[])[],(.defaultSecurityRules//[])[]]|map(select(.direction=="Inbound" and (.protocol=="*" or .protocol=="Tcp")))
          |map(select(anyof([.destinationPortRange]+(.destinationPortRanges//[]))|any(pm)))
          |map(select(anyof([.sourceAddressPrefix]+(.sourceAddressPrefixes//[]))|any(.=="*" or .==$src or ($src!="VirtualNetwork" and (.=="Internet" or .=="0.0.0.0/0")))))
          |map(select(anyof([.destinationAddressPrefix]+(.destinationAddressPrefixes//[]))|any(.=="*" or .==$ip or .==($ip+"/32") or .=="Internet" or ($src=="VirtualNetwork" and .=="VirtualNetwork"))))
          |sort_by(.priority)|first|"\(.access) \(.name) \(.priority)"' <<<"$NJ")
        set -- ${r:-none}
        if [ "$1" = Allow ]; then PASS 2.6 "$where ${nid##*/} allows inbound $p to $LBIP from $SRCS (rule $2)"
        elif [ "$1" = Deny ]; then FAIL 2.6 "$where ${nid##*/} drops inbound $p to $LBIP from $SRCS: rule $2 (priority $3) wins: users / SQL clients time out, though LB and Envoy look healthy"
        else WARN 2.6 "$where ${nid##*/}: no rule matches inbound $p to $LBIP"; fi
      done
    done
  fi
fi
# hostname -> LB IP
for d in $HD $GD; do
  ip=$(dig +short "$d" | grep -E '^[0-9.]+$' | sort | tr '\n' ' ')
  if [ -n "$LBIP" ] && grep -qw "$LBIP" <<<"$ip"; then PASS 2.6 "$d -> our LB ($LBIP)"
  elif [ "${INTERNAL:-}" = true ] && [ -z "$ip" ]; then WARN 2.6 "$d doesn't resolve from here: with an internal LB the record usually lives in their private DNS; from inside their network it must resolve to $LBIP"
  elif [ -z "$ip" ]; then FAIL 2.6 "$d doesn't resolve (DNS record missing?)"
  elif [ "${INTERNAL:-}" = true ]; then FAIL 2.6 "$d resolves to $ip, not our internal LB ($LBIP): a public / stale record; their (private) DNS must point it to $LBIP"
  else FAIL 2.6 "$d resolves to $ip, not our LB (${LBIP:-none}): users reach the wrong place"; fi
done
# TLS certificate in the secret Envoy serves
CRT=$(kc -n "$NS" get secret envoy-tls -o jsonpath='{.data.tls\.crt}' 2>/dev/null | base64 -d 2>/dev/null)
if [ -n "$CRT" ]; then
  END=$(openssl x509 -noout -enddate <<<"$CRT" | cut -d= -f2); DAYS=$(( ( $(date -j -f "%b %e %T %Y %Z" "$END" +%s 2>/dev/null || date -d "$END" +%s) - $(date +%s) ) / 86400 ))
  SAN=$(openssl x509 -noout -ext subjectAltName <<<"$CRT" 2>/dev/null | tail -n +2 | tr -d ' ' | tr ',' ' ' | sed 's/DNS://g')
  if [ "$DAYS" -lt 7 ]; then FAIL 2.6 "TLS certificate expires in $DAYS days"; elif [ "$DAYS" -lt "$CERT_WARN_DAYS" ]; then WARN 2.6 "TLS certificate expires in $DAYS days"; else PASS 2.6 "TLS certificate valid $DAYS more days"; fi
  for d in $HD $GD; do ok=no; for s in $SAN; do [ "$s" = "$d" ] && ok=yes; case $s in \*.*) [ "${d#*.}" = "${s#\*.}" ] && ok=yes;; esac; done
    [ $ok = yes ] && PASS 2.6 "certificate covers $d" || FAIL 2.6 "certificate ($SAN) doesn't cover $d"; done
  CM=$(kc -n "$NS" get certificates.cert-manager.io -o json 2>/dev/null | jq -r '.items[]|select(.spec.secretName=="envoy-tls")|"\(.metadata.name) \([.status.conditions[]?|select(.type=="Ready")|.status][0])"')
  [ -n "$CM" ] && { set -- $CM; [ "$2" = True ] && PASS 2.6 "renewal: cert-manager Certificate $1 Ready" || FAIL 2.6 "renewal: cert-manager Certificate $1 not Ready"; } \
    || INFO 2.6 "renewal: envoy-tls isn't a cert-manager Certificate (wildcard copied in by the deploy pipeline; renewed by re-running it)"
elif [ "${SEC_NS:-yes}" = no ]; then INFO 2.6 "certificate secret not read (no access to Secrets); the live HTTPS check below still tests the certificate Envoy serves"
else FAIL 2.6 "secret envoy-tls missing or empty"; fi
# live from here: TLS on 443 and TCP on 5432
for d in $HD; do
  # quick TCP check first: openssl has no connect timeout and hangs ~75 s on a dropped port
  if ! tcp "$d" 443 6 2>/dev/null; then
    if [ "${INTERNAL:-}" = true ]; then WARN 2.6 "$d:443 no TCP answer from here: internal LB, run this check from inside their network"
    else FAIL 2.6 "$d:443 connection timed out from here: something drops traffic before Envoy (NSG or firewall in front of the LB, or a network policy blocking Envoy; see the NSG and 2.5 lines)"; fi
    tcp "$d" 5432 5 2>/dev/null && PASS 2.6 "$d:5432 (PostgreSQL wire) open" || WARN 2.6 "$d:5432 not reachable from here"
    continue
  fi
  out=$(echo | openssl s_client -connect "$d:443" -servername "$d" -verify_return_error 2>&1 </dev/null | grep -E 'Verify return code|errno|refused|timed out' | head -1)
  case $out in *"return code: 0"*) PASS 2.6 "https://$d:443 answers with a trusted certificate";;
    "") WARN 2.6 "$d:443 no TLS answer from here (private LB? run from inside the network)";;
    *timed\ out*|*"Operation timed out"*) [ "${INTERNAL:-}" = true ] && WARN 2.6 "$d:443 timed out from here: internal LB, run this check from inside their network" || FAIL 2.6 "$d:443 connection timed out from here: something drops traffic before Envoy (NSG / firewall in front of the LB, or a private LB); see the NSG lines above";;
    *) FAIL 2.6 "$d:443 TLS: $out";; esac
  tcp "$d" 5432 5 2>/dev/null && PASS 2.6 "$d:5432 (PostgreSQL wire) open" || WARN 2.6 "$d:5432 not reachable from here"
done
# internal LB: try the LB itself (only answers from inside their network)
if [ "${INTERNAL:-}" = true ] && [ -n "$LBIP" ]; then
  tcp "$LBIP" 443 5 2>/dev/null && PASS 2.6 "internal LB $LBIP:443 answers from here" || WARN 2.6 "internal LB $LBIP:443 not reachable from here: expected outside their network (VPN / peering); rerun ROWS=2.6 from inside it"
fi
fi

# ---------- 2.7 Control plane ----------
if ! skip 2.7; then
echo; echo "== 2.7 Control plane"
builtin 2.7
if [ -n "$METRICS" ]; then
  grep '^e6_workspace_control_plane_last_sync_age_seconds' <<<"$METRICS" | sed -E 's/.*poller="([^"]+)"\} ([0-9.e+]+).*/\1 \2/' |
  while read -r p age; do a=$(printf '%.0f' "$age")
    f=$(grep "^e6_workspace_control_plane_consecutive_failures{.*poller=\"$p\"" <<<"$METRICS" | sed -E 's/.*class="([^"]*)".*\} ([0-9]+).*/\2 \1/' | sort -rn | head -1)
    case $p in workspace) lim=300; lv=FAIL; what="registration / commands from the control plane";;
               rbac) lim=600; lv=WARN; what="sync of members, groups, default roles";;
               release) lim=1800; lv=WARN; what="release list";; *) lim=1800; lv=WARN; what=$p;; esac
    n=${f%% *}; n=${n:-0}; cls=${f#* }
    if [ "$a" -gt "$lim" ] || [ "$n" -ge 3 ]; then v $lv 2.7 "$what: $n failures in a row (${cls:-?}), last success ${a}s ago"
    elif [ "$n" -gt 0 ]; then WARN 2.7 "$what: $n failure(s) in a row (${cls:-?}), last success ${a}s ago"
    else PASS 2.7 "$what: last success ${a}s ago"; fi
  done
  grep -q '^e6_workspace_control_plane_last_sync_age_seconds' <<<"$METRICS" || WARN 2.7 "no control-plane sync metrics (workspace not connected to a control plane?)"
else WARN 2.7 "control-plane sync unknown (no console metrics)"; fi
CPU=$(kc -n "$NS" get pod "$CON" -o json 2>/dev/null | jq -r '.spec.containers[0].env[]?|select(.name=="AGENT_API_BASE_URL" or .name=="CONTROL_PLANE_URL")|.value' | head -1)
[ -n "$CPU" ] && INFO 2.7 "control plane: $CPU"
fi

# ---------- 2.8 Releases ----------
if ! skip 2.8; then
echo; echo "== 2.8 Releases"
RM=$(kc -n "$NS" get releasemanagers -o json 2>/dev/null)
NR=$(jq '.items|length' <<<"${RM:-{\"items\":[]\}}")
if [ "${NR:-0}" = 0 ]; then FAIL 2.8 "no releases (ReleaseManager objects) in $NS: clusters can't be created"
else
  jq -r '.items|map(select(.spec.deprecated!=true))|group_by(.metadata.labels["e6data.io/component"])[]|"\(.[0].metadata.labels["e6data.io/component"]) \(length) \(map(.spec.version)|sort_by(split(".")|map(tonumber? // 0))|last)"' <<<"$RM" |
  while read -r comp n last; do PASS 2.8 "$comp: $n release(s), latest $last"; done
  for need in engine-cluster engine-metadata; do jq -e --arg c "$need" '[.items[]|select(.metadata.labels["e6data.io/component"]==$c and .spec.deprecated!=true)]|length>0' <<<"$RM" >/dev/null || FAIL 2.8 "no usable $need release"; done
fi
fi

# ---------- summary ----------
# RESULTS_FILE=<path>: also write every verdict as VERDICT|row|message (for CI, or to send to e6data)
[ -n "${RESULTS_FILE:-}" ] && awk '{v=$1; r=$2; $1=""; $2=""; sub(/^ +/,""); print v"|"r"|"$0}' "$SUMF" >"$RESULTS_FILE"
echo; echo "== SUMMARY"
grep '^FAIL' "$SUMF"; grep '^WARN' "$SUMF"
P=$(grep -c '^PASS' "$SUMF"); W=$(grep -c '^WARN' "$SUMF"); F=$(grep -c '^FAIL' "$SUMF")
echo "PASS $P  WARN $W  FAIL $F"
[ "$F" -gt 0 ] && exit 1
exit 0
