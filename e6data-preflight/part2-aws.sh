#!/usr/bin/env bash
# Preflight Part 2 (after deployment), AWS EKS. Checks a deployed e6data workspace, rows 2.1-2.8.
# Read-only except: one server-side dry run (nothing saved) and, with EGRESS=1, one short-lived test pod.
# Usage: part2-aws.sh <cluster> <region> <workspace-namespace>
#   env WAIT_READY_SECS=900  how long to wait for a starting workspace (0 = don't wait); a suspended
#                            workspace is not checked at all
#   env EGRESS=1        also run egress-test.sh in the workspace namespace (E6_ENV passed through)
#       E6_ENV          prod | beta | dev (for the egress host list)
#       RESTART_WARN    restarts above this = WARN (default 3)
#       ROWS            only these rows, e.g. "2.3 2.4" (2.0 always runs)
#       CERT_WARN_DAYS  TLS certificate expiry warning (default 30; FAIL under 7)
# Exit: 1 if any FAIL, else 0. Built on the workspace's own health checks (compute-api diagnostics),
# then adds what they don't cover.
set -u
C=${1:?cluster}; R=${2:?region}; NS=${3:?workspace namespace}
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
    echo "ABORT: lost the Kubernetes API: $(grep -m1 -oE '(dial tcp|lookup|Unable to connect)[^"]*' "$e" | cut -c1-140). Results after this point would be wrong; rerun.$( [ -n "${EKSJ:-}" ] && a=$(jq -r 'if .resourcesVpcConfig.endpointPublicAccess==false then "endpoint is private only" else (.resourcesVpcConfig.publicAccessCidrs|join(",")) end' <<<"$EKSJ" 2>/dev/null) && [ "$a" != 0.0.0.0/0 ] && echo " EKS API access: $a: is this machine allowed?")" >&4
    kill -TERM $$; exit 2; fi
  cat "$e" >&2; rm -f "$e"; [ -n "$o" ] && printf '%s\n' "$o"; return $rc; }
skip(){ [ -n "${ROWS:-}" ] && ! grep -qw "$1" <<<"$ROWS"; }   # ROWS="2.1 2.6" runs only those rows (2.4 needs 2.3)
aw(){ aws --region "$R" --output json "$@"; }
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
# security groups for pods (VPC CNI ENABLE_POD_ENI): a SecurityGroupPolicy in our namespaces replaces the node SG on
# the selected pods. Their SG must let kubelet probes / the LB in from the VPC and HTTPS out. sgp_check <row> <kubectl> <vpc cidr> <ns...>
sgp_check(){ local row=$1 kk=$2 vc=$3 any=0; shift 3
  $kk get crd securitygrouppolicies.vpcresources.k8s.aws >/dev/null 2>&1 || return 0
  for ns in "$@"; do
    while read -r n sgs sel; do [ -z "$n" ] && continue; any=1; prob=""
      for sg in ${sgs//,/ }; do J=$(aws --region "$R" --output json ec2 describe-security-groups --group-ids "$sg" 2>/dev/null | jq -c '.SecurityGroups[0]')
        [ -z "$J" ] || [ "$J" = null ] && { prob="$prob $sg(unreadable)"; continue; }
        inok=$(jq --arg vc "$vc" '[.IpPermissions[]|select(any(.IpRanges[]?; .CidrIp=="0.0.0.0/0" or .CidrIp==$vc or ($vc|startswith(.CidrIp|split("/")[0]|split(".")[0:2]|join(".")))) or (.UserIdGroupPairs|length)>0)]|length>0' <<<"$J")
        outok=$(jq '[.IpPermissionsEgress[]|select((.IpProtocol=="-1" or (.IpProtocol=="tcp" and (.FromPort<=443 and .ToPort>=443))) and any(.IpRanges[]?; .CidrIp=="0.0.0.0/0"))]|length>0' <<<"$J")
        [ "$inok" = true ] || prob="$prob $sg(no inbound from the VPC: kubelet probes and the LB can't reach the pods)"
        [ "$outok" = true ] || prob="$prob $sg(no HTTPS egress to the internet: control plane, registries, S3 unreachable)"
      done
      if [ -n "$prob" ]; then v FAIL $row "BLOCKER: SecurityGroupPolicy $ns/$n gives pods $sel their own security group instead of the node's:$prob. Add those rules, or exclude our pods"
      else v INFO $row "SecurityGroupPolicy $ns/$n ($sel -> $sgs): SGs allow VPC inbound and HTTPS egress"; fi
    done < <($kk -n "$ns" get securitygrouppolicies.vpcresources.k8s.aws -o json 2>/dev/null | jq -r '.items[]|"\(.metadata.name) \(.spec.securityGroups.groupIds|join(",")) \((.spec.podSelector//.spec.serviceAccountSelector//{})|tostring|gsub(" ";""))"')   # no pipe: verdicts must reach the summary
  done; return 0; }
# Route 53 Resolver DNS Firewall on the VPC: evaluate it like AWS (associations by priority, rules by priority,
# first matching domain wins) for the hosts e6data needs. dnsfw_check <row> <vpc> <hosts...>
dnsfw_check(){ local row=$1 vpc=$2 assoc out; shift 2
  assoc=$(aws --region "$R" --output json route53resolver list-firewall-rule-group-associations --vpc-id "$vpc" 2>/dev/null) || { v WARN $row "could not read Route 53 Resolver DNS Firewall (route53resolver:ListFirewallRuleGroupAssociations): DNS filtering not checked; 1.7 egress test shows DNS-FAIL if it blocks us"; return 0; }
  [ "$(jq '[.FirewallRuleGroupAssociations[]?|select(.Status=="COMPLETE" or .Status=="UPDATING")]|length' <<<"$assoc")" = 0 ] && { v PASS $row "no Route 53 Resolver DNS Firewall on VPC $vpc"; return 0; }
  # flatten: assoc priority, rule priority, action, rule group name, domain
  out=$(jq -r '.FirewallRuleGroupAssociations[]|select(.Status=="COMPLETE" or .Status=="UPDATING")|"\(.Priority) \(.FirewallRuleGroupId) \(.Name)"' <<<"$assoc" | sort -n | while read -r ap rg an; do
          aws --region "$R" --output json route53resolver list-firewall-rules --firewall-rule-group-id "$rg" 2>/dev/null | jq -r '.FirewallRules[]|"\(.Priority) \(.Action) \(.FirewallDomainListId) \(.Name)"' | sort -n | while read -r rp act dl rn; do
            aws --region "$R" --output json route53resolver list-firewall-domains --firewall-domain-list-id "$dl" 2>/dev/null | jq -r '.Domains[]' | while read -r d; do echo "$ap $rp $act $an/$rn $d"; done; done; done)
  local bad="" h
  for h in "$@"; do
    hit=$(while read -r ap rp act who d; do dmatch "$h" "$d" && { echo "$act $who $d"; break; }; done <<<"$out")
    case "$hit" in BLOCK*) bad="$bad $h(${hit#BLOCK })";; esac
  done
  if [ -n "$bad" ]; then v FAIL $row "BLOCKER: Route 53 Resolver DNS Firewall on VPC $vpc blocks hosts e6data needs:$bad. Pods get NXDOMAIN: no install, no control-plane heartbeat, no releases. Add an ALLOW rule (higher priority) for these domains"
  else v PASS $row "Route 53 Resolver DNS Firewall on VPC $vpc allows the hosts e6data needs ($(jq '[.FirewallRuleGroupAssociations[]]|length' <<<"$assoc") rule group(s) checked)"; fi; }
# dmatch <host> <dns-firewall domain>: exact, "*" (all) or "*.zone" (any subdomain of zone)
dmatch(){ local h=${1%.} d=${2%.}; [ "$d" = "*" ] && return 0; [ "$h" = "$d" ] && return 0
  [ "${d#\*.}" != "$d" ] || return 1; local z=${d#\*.}; [ "${h%.$z}" != "$h" ]; }
# hosts per environment (same list as egress-test.sh)
e6_hosts(){ case "${E6_ENV:-prod}" in prod) echo app.e6.run olly.e6.run;; esac
  echo assets.e6.run 298655976287.dkr.ecr.us-east-1.amazonaws.com api.ecr.us-east-1.amazonaws.com sts.$R.amazonaws.com s3.$R.amazonaws.com ec2.$R.amazonaws.com eks.$R.amazonaws.com public.ecr.aws quay.io acme-v02.api.letsencrypt.org ${EXTRA_HOSTS:-}; }
EKSJ=$(aws --region "$R" --output json eks describe-cluster --name "$C" 2>/dev/null | jq -c .cluster 2>/dev/null)   # for the API-lost hint
# security groups tagged kubernetes.io/cluster/<cluster>: the LB controller needs exactly ONE on each ENI that holds an
# Envoy pod IP (it adds the NLB -> pod rule there). Two tagged groups on one ENI = "expected exactly one securityGroup
# tagged ... for eni": targets never get the rule. tsg_check <row> <cluster> [eni filter values: instance ids]
tsg_check(){ local row=$1 c=$2 tsg n eni; shift 2
  tsg=$(aws --region "$R" --output json ec2 describe-security-groups --filters "Name=tag-key,Values=kubernetes.io/cluster/$c" 2>/dev/null | jq -r '[.SecurityGroups[]|"\(.GroupId)(\(.GroupName))"]|join(" ")')
  n=$(wc -w <<<"$tsg" | tr -d ' ')
  if [ "$n" -le 1 ]; then v PASS $row "${n} security group tagged kubernetes.io/cluster/$c (the LB controller needs one per node ENI)"; return 0; fi
  ids=$(sed -E 's/\([^)]*\)//g' <<<"$tsg" | tr ' ' ',')
  eni=$(aws --region "$R" --output json ec2 describe-network-interfaces --filters "Name=group-id,Values=$ids" ${1:+"Name=attachment.instance-id,Values=$(echo "$@" | tr ' ' ',')"} 2>/dev/null |
        jq -r --arg ids "$ids" '($ids|split(",")) as $t|[.NetworkInterfaces[]|select(([.Groups[].GroupId]|map(select(. as $g|$t|index($g)))|length)>1)|"\(.NetworkInterfaceId)@\(.Attachment.InstanceId // "-")"]|join(" ")')
  if [ -n "$eni" ]; then v FAIL $row "BLOCKER: node ENIs carry more than one security group tagged kubernetes.io/cluster/$c ($tsg): $eni. The LB controller fails ('expected exactly one securityGroup tagged'), so NLB targets on these nodes never become healthy. Keep the tag on one group only"
  elif [ $# -gt 0 ]; then v PASS $row "nodes carry one security group tagged kubernetes.io/cluster/$c each ($n such groups exist: $tsg)"
  else v WARN $row "$n security groups tagged kubernetes.io/cluster/$c ($tsg); no node has two of them today, but a node that gets both (e.g. both in an EC2NodeClass / launch template) breaks LB targets. Keep the tag on one"; fi; }
# nacl_dec <nacl-json> <egress:true|false> <port> <cidr>: first matching entry by rule number -> "allow|deny <rule> <cidr>"
# an entry counts when its CIDR contains the whole <cidr> (narrower allows above a deny are listed by nacl_narrow)
nacl_dec(){ jq -r --argjson eg "$2" --argjson p "$3" --arg c "$4" '
  def ip2n: split(".")|map(tonumber)|.[0]*16777216+.[1]*65536+.[2]*256+.[3];
  def net($n;$l): ($n / pow(2;32-$l)|floor);
  def contains_cidr($q): (split("/")) as $e | ($q|split("/")) as $qq | ($e[1]|tonumber) as $el | ($qq[1]|tonumber) as $ql
     | $el <= $ql and net($e[0]|ip2n;$el) == net($qq[0]|ip2n;$el);
  [.Entries[]|select(.Egress==$eg and (.CidrBlock//"")!="")
   |select(.Protocol=="-1" or .Protocol=="6")
   |select((.PortRange==null) or ($p>=.PortRange.From and $p<=.PortRange.To))
   |select(.CidrBlock|contains_cidr($c))]|sort_by(.RuleNumber)|first|"\(.RuleAction) \(.RuleNumber) \(.CidrBlock)"' <<<"$1"; }
# nacl_narrow <nacl-json> <egress> <port> <deny-rule-number>: allows for narrower ranges evaluated before that deny
nacl_narrow(){ jq -r --argjson eg "$2" --argjson p "$3" --argjson d "$4" '
  [.Entries[]|select(.Egress==$eg and .RuleAction=="allow" and .RuleNumber<$d and (.CidrBlock//"")!="")
   |select(.Protocol=="-1" or .Protocol=="6")|select((.PortRange==null) or ($p>=.PortRange.From and $p<=.PortRange.To))|.CidrBlock]|unique|join(",")' <<<"$1"; }
raw(){ kubectl --request-timeout=15s get --raw "$1" 2>/dev/null; }   # pod proxy: a blocked / unready pod times out here; that is not "API lost"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT; SUMF="$TMP/summary"; : >"$SUMF"
ROLES="$TMP/roles"; : >"$ROLES"   # filled by 2.3, read by 2.4
exec 3>&1 4>&2
trap '{ echo; echo "== ABORTED (Kubernetes API lost). Partial: PASS $(grep -c ^PASS "$SUMF") WARN $(grep -c ^WARN "$SUMF") FAIL $(grep -c ^FAIL "$SUMF")"; } >&3; exit 2' TERM

echo "== Preflight Part 2: cluster $C ($R), namespace $NS"
kc auth can-i get pods -n "$NS" >/dev/null 2>&1 || { echo "FAIL: can't read the cluster (kubectl / access entry)"; exit 1; }
kc get ns "$NS" >/dev/null 2>&1 || { echo "FAIL: namespace $NS not found"; exit 1; }
NSC=$(kc -n "$NS" get namespaceconfigs -o json | jq -c '.items[0] // empty')
[ -z "$NSC" ] && { echo "FAIL: no NamespaceConfig in $NS (not an e6data workspace namespace?)"; exit 1; }
WS=$(jq -r '.spec.workspace' <<<"$NSC"); NSCN=$(jq -r '.metadata.name' <<<"$NSC")
NP=$(jq -r '.spec.karpenterNodePool // empty' <<<"$NSC")
STORE=$(jq -r '.spec.storageBackend // empty' <<<"$NSC")
echo "   workspace $WS, NamespaceConfig $NSCN, nodepool ${NP:-none}, storage ${STORE:-?}"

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
# row for each built-in check
row_of(){ case $1 in
  operator-running|operator-permissions|workspace-config|kubernetes-version) echo 2.1;;
  karpenter-*|nodepool-*|nodeclass-ready|workspace-placement|instance-offerings|cloud-quota|subnet-ips) echo 2.2;;
  cloud-account|encryption-key) echo 2.4;;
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
         why=$(grep "\"check\":\"$c\"" <<<"$LOGS" | tail -1 | jq -r '.detail // empty' 2>/dev/null | sed -E 's/, https response error.*//' | cut -c1-200)
         case $why in *"missing cloud permission"*) INFO "$row" "built-in check $c could not run: $why. That is e6data's console role (e6data-side, not your environment); this script's own checks cover the same ground";;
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
builtin 2.2
KR=$(kc -n kube-system get deploy karpenter -o jsonpath='{.status.readyReplicas}/{.spec.replicas}' 2>/dev/null)
[ -z "$KR" ] && KR=$(kc get deploy -A -o json 2>/dev/null | jq -r '[.items[]|select(any(.spec.template.spec.containers[]; .image|test("karpenter|dolphin")))][0]|select(.)|"\(.status.readyReplicas // 0)/\(.spec.replicas)"')
if [ -n "$KR" ]; then [ "${KR%/*}" = "${KR#*/}" ] && PASS 2.2 "Karpenter $KR ready" || FAIL 2.2 "Karpenter only $KR ready: no new nodes"
else FAIL 2.2 "no Karpenter deployment found (kube-system/karpenter or a karpenter / dolphin image): engine nodes can't be launched"; fi
for p in $NP $(kc get nodepools -o name 2>/dev/null | sed 's|.*/||' | grep "^$WS-platform" ); do
  st=$(kc get nodepool "$p" -o json 2>/dev/null | jq -r '[.status.conditions[]?|select(.type=="Ready")][0]|"\(.status)|\(.message)"')
  case $st in True*) PASS 2.2 "NodePool $p Ready";; "") FAIL 2.2 "NodePool $p not found";; *) FAIL 2.2 "NodePool $p not Ready: ${st#*|}";; esac
  # limits: cpu 0 (or below what is already running) = Karpenter launches nothing more; name who set it
  lim=$(kc get nodepool "$p" -o json 2>/dev/null | jq -r '"\(.spec.limits.cpu // "")|\(.status.resources.cpu // "0")|\(.metadata.annotations // {} | to_entries | map(select(.key|test("prior-limits|paused|suspend";"i"))|"\(.key)=\(.value)") | join(" "))"')
  lc=${lim%%|*}; rest=${lim#*|}; used=${rest%%|*}; note=${rest#*|}
  if [ "$lc" = 0 ] || [ "$lc" = 0m ]; then FAIL 2.2 "NodePool $p has limits.cpu=0: Karpenter launches no nodes, so workspace pods stay Pending${note:+ (set by: $note)}"
  elif [ -n "$lc" ]; then INFO 2.2 "NodePool $p limits.cpu=$lc (in use: $used)"; fi
  nc=$(kc get nodepool "$p" -o jsonpath='{.spec.template.spec.nodeClassRef.name}' 2>/dev/null)
  [ -n "$nc" ] && { st=$(kc get ec2nodeclass "$nc" -o json 2>/dev/null | jq -r '[.status.conditions[]?|select(.type=="Ready")][0]|"\(.status)|\(.message)"')
    case $st in True*) PASS 2.2 "EC2NodeClass $nc Ready";;
      *) why=$(kc get ec2nodeclass "$nc" -o json | jq -r '[.status.conditions[]?|select(.status=="False" and .type!="Ready" and .type!="ValidationSucceeded")|"\(.type): \(.message)"]|join("; ")')
         sel=$(kc get ec2nodeclass "$nc" -o json | jq -c '{subnets:.spec.subnetSelectorTerms,securityGroups:.spec.securityGroupSelectorTerms}')
         FAIL 2.2 "EC2NodeClass $nc not Ready: ${why:-${st#*|}} (selectors $sel): no new nodes for this workspace";; esac; }
done
# NodeClaims stuck (launch failed / not registered) for more than 10 minutes
kc get nodeclaims -o json 2>/dev/null | jq -r --arg ws "$WS" --argjson now "$(date +%s)" '.items[]|select((.metadata.labels["karpenter.sh/nodepool"]//"")|startswith($ws))|
  select(($now - (.metadata.creationTimestamp|fromdateiso8601)) > 600)|
  [.status.conditions[]?|select(.status!="True" and (.type=="Launched" or .type=="Registered" or .type=="Initialized"))][0] as $c|
  select($c)|"\(.metadata.name) \($c.type)=\($c.status): \($c.message|tostring|.[0:180])"' |
  while read -r line; do FAIL 2.2 "NodeClaim $line"; done
NCL=$(kc get nodeclaims -o json 2>/dev/null | jq --arg ws "$WS" '[.items[]|select((.metadata.labels["karpenter.sh/nodepool"]//"")|startswith($ws))]|length')
INFO 2.2 "${NCL:-0} NodeClaim(s) for this workspace"
# our pods tolerate the NodePool's taints
if [ -n "$NP" ]; then
  TAINTS=$(kc get nodepool "$NP" -o json | jq -c '[.spec.template.spec.taints[]?|{key,value,effect}]')
  TOL=$(jq -c '[.spec.tolerations[]?|{key,value,effect}]' <<<"$NSC")
  MISS=$(jq -rn --argjson t "$TAINTS" --argjson o "$TOL" '$t[]|. as $x|select([$o[]|select(.key==$x.key and ((.value//null)==null or .value==$x.value) and ((.effect//null)==null or .effect==$x.effect))]|length==0)|"\(.key)=\(.value):\(.effect)"')
  [ -z "$MISS" ] && PASS 2.2 "workspace tolerations match NodePool $NP taints" || FAIL 2.2 "NodePool $NP taint(s) not tolerated by the workspace: $MISS"
  # dry run: a pod shaped like ours on that nodepool passes admission (policies, quotas, PSA)
  cat >"$TMP/pod.yaml" <<EOF
apiVersion: v1
kind: Pod
metadata: {name: e6-preflight-nodecheck, namespace: $NS, labels: {app.kubernetes.io/part-of: e6data}}
spec:
  serviceAccountName: ${WS}-engine
  nodeSelector: {karpenter.sh/nodepool: $NP}
  tolerations: $(jq -c '.spec.tolerations // []' <<<"$NSC")
  containers: [{name: c, image: public.ecr.aws/docker/library/busybox:1.36, command: ["true"], resources: {requests: {cpu: 100m, memory: 64Mi}}}]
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

# ---------- 2.3 Identity ----------
if ! skip 2.3; then
echo; echo "== 2.3 Identity"
PIA=$(aw eks list-pod-identity-associations --cluster-name "$C" --namespace "$NS" 2>"$TMP/e") || { FAIL 2.3 "can't list Pod Identity associations: $(tail -1 "$TMP/e"|cut -c1-160)"; PIA='{"associations":[]}'; }
NEEDS_AWS="console data laminar metriq copilot"   # components that call AWS (S3 / KMS / EC2 / Pricing)
jq -r '.spec.serviceAccounts|to_entries[]|"\(.key) \(.value)"' <<<"$NSC" >"$TMP/sas"
while read -r comp sa; do
  kc -n "$NS" get sa "$sa" >/dev/null 2>&1 || { FAIL 2.3 "$comp: service account $sa missing"; continue; }
  aid=$(jq -r --arg s "$sa" '.associations[]|select(.serviceAccount==$s)|.associationId' <<<"$PIA" | head -1)
  irsa=$(kc -n "$NS" get sa "$sa" -o jsonpath='{.metadata.annotations.eks\.amazonaws\.com/role-arn}')
  need=no; case " $NEEDS_AWS " in *" $comp "*) need=yes;; esac
  if [ -z "$aid" ] && [ -z "$irsa" ]; then
    [ $need = yes ] && FAIL 2.3 "$comp ($sa): no Pod Identity association and no IRSA role: new pods get no AWS credentials, running ones lose them at the next refresh (within ~1h)" || INFO 2.3 "$comp ($sa): no AWS role (not needed)"
    continue; fi
  if [ -n "$aid" ]; then
    role=$(aw eks describe-pod-identity-association --cluster-name "$C" --association-id "$aid" | jq -r '.association.roleArn')
    rn=${role##*/}
    tr=$(aw iam get-role --role-name "$rn" 2>"$TMP/e") || { FAIL 2.3 "$comp: role $rn (Pod Identity) not found / not readable: $(tail -1 "$TMP/e"|cut -c1-120)"; continue; }
    ok=$(jq -r '.Role.AssumeRolePolicyDocument.Statement[]|select(.Effect=="Allow")|select((.Principal.Service|tostring)|test("pods.eks.amazonaws.com"))|(.Action|tostring)' <<<"$tr")
    if [ -z "$ok" ]; then FAIL 2.3 "$comp: role $rn doesn't trust pods.eks.amazonaws.com (Pod Identity can't assume it)"
    elif ! grep -q TagSession <<<"$ok"; then FAIL 2.3 "$comp: role $rn trust lacks sts:TagSession (Pod Identity needs it)"
    else PASS 2.3 "$comp ($sa) -> $rn (Pod Identity, trust ok)"; fi
    echo "$comp $rn" >>"$ROLES"
  else
    INFO 2.3 "$comp ($sa) uses IRSA ${irsa##*/} (serverless uses Pod Identity)"; echo "$comp ${irsa##*/}" >>"$ROLES"
  fi
  # running pods with this SA actually got credentials injected
  kc -n "$NS" get pods -o json | jq -r --arg s "$sa" '.items[]|select(.spec.serviceAccountName==$s and .status.phase=="Running")|
    select([.spec.containers[].env[]?.name]|index("AWS_CONTAINER_CREDENTIALS_FULL_URI") or index("AWS_ROLE_ARN")|not)|.metadata.name' |
    while read -r p; do FAIL 2.3 "$comp: pod $p has no AWS credentials injected (started before the association? restart it)"; done
done <"$TMP/sas"
# Kubernetes RBAC our service accounts rely on
OPSA=$(kc -n e6operator get deploy -o json | jq -r '[.items[]|select(.metadata.name|test("e6operator"))][0].spec.template.spec.serviceAccountName // "e6operator"')
CONSA=$(jq -r '.spec.serviceAccounts.console' <<<"$NSC")
canI(){ kc auth can-i "$2" "$3" -n "${4:-$NS}" --as="system:serviceaccount:$1" 2>/dev/null; }
# verbs taken from the e6operator-manager ClusterRole and the console's e6crds Role on serverless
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

# ---------- 2.4 Permissions ----------
if ! skip 2.4; then
echo; echo "== 2.4 Permissions"
[ -s "$ROLES" ] || INFO 2.4 "per-role permission checks need row 2.3 too: run ROWS=\"2.3 2.4\""
builtin 2.4
B=$(sed -E 's#^s3a?://([^/]+).*#\1#' <<<"$STORE")
if [ -z "$B" ]; then WARN 2.4 "no storageBackend on the NamespaceConfig; bucket checks skipped"
else
  BR=$(aw s3api get-bucket-location --bucket "$B" 2>"$TMP/e" | jq -r '.LocationConstraint // "us-east-1"') || { FAIL 2.4 "bucket $B not readable: $(tail -1 "$TMP/e"|cut -c1-150)"; BR=""; }
  [ -n "$BR" ] && { [ "$BR" = "$R" ] && PASS 2.4 "bucket $B in $R" || WARN 2.4 "bucket $B is in $BR, cluster in $R (cross-region traffic cost)"; }
  KEY=$(aw s3api get-bucket-encryption --bucket "$B" 2>/dev/null | jq -r '.ServerSideEncryptionConfiguration.Rules[0].ApplyServerSideEncryptionByDefault|select(.SSEAlgorithm|test("kms"))|.KMSMasterKeyID // "aws/s3"')
  [ -n "$KEY" ] && INFO 2.4 "bucket encrypted with KMS key ${KEY##*/}" || INFO 2.4 "bucket uses S3-managed encryption (no KMS permission needed)"
  ACCT=$(aw sts get-caller-identity | jq -r .Account)
  BPOL=$(aw s3api get-bucket-policy --bucket "$B" 2>/dev/null | jq -r '.Policy // empty')
  # VPC endpoints in the cluster VPC (a bucket policy may only allow traffic through one of them)
  VPC=$(aw eks describe-cluster --name "$C" 2>/dev/null | jq -r '.cluster.resourcesVpcConfig.vpcId')
  VPCES=$(aw ec2 describe-vpc-endpoints --filters Name=vpc-id,Values="$VPC" Name=service-name,Values="com.amazonaws.$R.s3" 2>/dev/null | jq -r '[.VpcEndpoints[].VpcEndpointId]|join(",")')
  sim(){ # role actions resource -> prints "action decision detail"; includes the bucket policy, requests over TLS (like our SDKs)
    local extra=(--resource-owner "arn:aws:iam::$ACCT:root"); [ -n "$BPOL" ] && case $3 in arn:aws:s3:::*) extra=(--resource-policy "$BPOL" --resource-owner "arn:aws:iam::$ACCT:root");; esac
    local ctx=(--context-entries ContextKeyName=aws:SecureTransport,ContextKeyValues=true,ContextKeyType=boolean)
    [ -n "$VPCES" ] && ctx+=(ContextKeyName=aws:SourceVpce,ContextKeyValues="${VPCES%%,*}",ContextKeyType=string ContextKeyName=aws:SourceVpc,ContextKeyValues="$VPC",ContextKeyType=string)
    local out; out=$(aw iam simulate-principal-policy --policy-source-arn "$(role_arn "$1")" --action-names $2 --resource-arns "$3" "${extra[@]}" "${ctx[@]}" 2>&1)
    if ! jq -e . >/dev/null 2>&1 <<<"$out"; then echo "- error $(echo "$out" | grep -m1 -oE '\([A-Za-z]+\)' | tr -d '()' || echo unknown)"; return; fi
    jq -r '.EvaluationResults[]?|"\(.EvalActionName) \(.EvalDecision) \(if (.PermissionsBoundaryDecisionDetail.AllowedByPermissionsBoundary==false) then "permissions-boundary" elif .EvalDecision=="explicitDeny" then ([.MatchedStatements[]?|if (.SourcePolicyType|test("resource";"i")) then "the bucket policy" else "\(.SourcePolicyType|ascii_downcase) \(.SourcePolicyId)" end]|unique|join(", ")) else "" end)"' <<<"$out"; }
  # roles can live under a path: look up the real ARN (falls back to role/<name> in this account)
  role_arn(){ aws iam get-role --role-name "$1" --query Role.Arn --output text 2>/dev/null || echo "arn:aws:iam::$ACCT:role/$1"; }
  [ -n "$BPOL" ] && INFO 2.4 "bucket policy included in the simulation${VPCES:+ (as if through S3 endpoint ${VPCES%%,*})}"
  while read -r comp rn; do
    case $comp in data|console) ;; *) continue;; esac
    for spec in "s3:ListBucket arn:aws:s3:::$B" "s3:GetObject s3:PutObject s3:DeleteObject arn:aws:s3:::$B/$WS/x"; do
      res=${spec##* }; acts=${spec% *}
      sim "$rn" "$acts" "$res" | while read -r a d why; do
        [ "$a" = - ] && { WARN 2.4 "$comp: could not simulate $acts on ${res#arn:aws:s3:::} ($why): needs iam:SimulatePrincipalPolicy"; continue; }
        [ "$d" = allowed ] && PASS 2.4 "$comp: $a on ${res#arn:aws:s3:::}" \
          || FAIL 2.4 "$comp: $a on ${res#arn:aws:s3:::} is $d $( [ -n "$why" ] && echo "by $why" || echo "(no Allow in role $rn)" )"
      done
    done
    if [ -n "$KEY" ] && [ "$KEY" != aws/s3 ]; then
      sim "$rn" "kms:Decrypt kms:GenerateDataKey" "$KEY" | while read -r a d why; do
        [ "$a" = - ] && { WARN 2.4 "$comp: could not simulate KMS on the bucket key ($why)"; continue; }
        [ "$d" = allowed ] && PASS 2.4 "$comp: $a on the bucket key" || FAIL 2.4 "$comp: $a on the bucket key is $d${why:+ by $why}"; done
      ks=$(aw kms describe-key --key-id "$KEY" 2>/dev/null | jq -r .KeyMetadata.KeyState); [ "$ks" = Enabled ] || FAIL 2.4 "bucket KMS key state: ${ks:-unreadable}"
    fi
  done <"$ROLES"
  # upload-encryption rules (company standard "deny PutObject unless SSE-KMS / a specific key"): our services don't send
  # x-amz-server-side-encryption (tested Dec 14: UsageStack lakekeeper WAL writes and laminar failed with PermissionDenied)
  [ -n "$BPOL" ] && jq -r '.Statement[]|select(.Effect=="Deny")|select((.Action|tostring)|test("PutObject|s3:\\*"))
      |select((.Condition//{}|tostring)|test("x-amz-server-side-encryption"))|.Sid // "(no Sid)"' <<<"$BPOL" |
    while read -r sid; do FAIL 2.4 "BLOCKER: bucket policy statement $sid denies uploads without an SSE-KMS header (x-amz-server-side-encryption). Our services don't send it: metadata, query history and UsageStack writes fail (lakekeeper / laminar PermissionDenied). Exempt our roles from this statement (aws:PrincipalArn), or use default bucket encryption with KMS instead of a header rule"; done
  # name the bucket policy's Deny statements so a FAIL above can be traced to one
  [ -n "$BPOL" ] && jq -r '.Statement[]|select(.Effect=="Deny")|"bucket policy Deny \(.Sid//"(no Sid)"): \(.Action|tostring|.[0:60]) when \(.Condition|tostring|.[0:140])"' <<<"$BPOL" |
    while read -r line; do INFO 2.4 "$line"; done
fi
INFO 2.4 "customer buckets / catalogs are product checks (storage credentials, catalog refresh), not covered here; SCPs can't be read from a member account"
fi

# ---------- 2.5 Network ----------
if ! skip 2.5; then
echo; echo "== 2.5 Network"
[ -n "${EKSJ:-}" ] && sgp_check 2.5 kc "$(aw ec2 describe-vpcs --vpc-ids "$(jq -r .resourcesVpcConfig.vpcId <<<"$EKSJ")" | jq -r '.Vpcs[0].CidrBlock')" "$NS" e6operator
coredns_check 2.5 kc $(e6_hosts)
[ -n "${EKSJ:-}" ] && dnsfw_check 2.5 "$(jq -r .resourcesVpcConfig.vpcId <<<"$EKSJ")" $(e6_hosts)
builtin 2.5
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
kc -n kube-system get ds aws-node -o json 2>/dev/null | jq -r '.spec.template.spec.containers[].args[]?' | grep -q 'enable-network-policy=true' && ENF="VPC CNI"
kc get ds -A --no-headers 2>/dev/null | grep -qE 'calico-node|cilium ' && ENF="${ENF:+$ENF, }$(kc get ds -A --no-headers | grep -oE 'calico-node|cilium' | sort -u | tr '\n' ' ')"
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
CWNP_EKS_ENFORCED=no; grep -q 'VPC CNI' <<<"$ENF" && CWNP_EKS_ENFORCED=yes
cw_np 2.5 kc e6operator "$NS"
NPS=$(kc -n "$NS" get networkpolicies -o json 2>/dev/null)
NNP=$(jq '.items|length' <<<"${NPS:-{\"items\":[]\}}")
if [ "${NNP:-0}" = 0 ]; then INFO 2.5 "no NetworkPolicies in $NS${ENF:+ (enforced by $ENF)}"
elif [ -z "$ENF" ]; then WARN 2.5 "$NNP NetworkPolicy(ies) in $NS but nothing enforces them (VPC CNI network policy off, no Calico/Cilium): they have no effect today, and will block us the day enforcement is turned on"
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
  if ! OL=$(kc -n e6operator logs "$OP" -c otelcol --since=30m 2>&1); then WARN 2.5 "can't read monitoring collector logs ($OP): $(echo "$OL" | head -1 | cut -c1-120)"; OL=""; EX=skip; else
  EX=$(grep -iE 'Exporting failed|export.*(error|failed)|dropping data' <<<"$OL" | grep -vi greptime | tail -1 | cut -c1-220); fi
  [ "$EX" = skip ] || { [ -z "$EX" ] && PASS 2.5 "monitoring collector: no export errors in 30 min" || FAIL 2.5 "metrics/logs don't reach our monitoring: $EX"; }
fi
MS=$(kc -n "$NS" get monitoringservices --no-headers 2>/dev/null | wc -l | tr -d ' '); [ "$MS" -gt 0 ] || INFO 2.5 "no MonitoringServices in $NS"
if [ "${EGRESS:-0}" = 1 ]; then
  echo "   -- egress test pod in $NS (on our NodePool $NP)"
  TOLERATIONS=$(jq -c '.spec.tolerations // []' <<<"$NSC") NODE_SELECTOR=$( [ -n "$NP" ] && echo "{\"karpenter.sh/nodepool\":\"$NP\"}") \
  E6_ENV=${E6_ENV:-prod} bash "$HERE/egress-test.sh" "$R" "$NS" 2>&1 | sed 's/^/   /' | tee "$TMP/eg"
  NF=$(grep -cE '\[FAIL\]|^ *FAIL' "$TMP/eg"); NW=$(grep -cE '\[WARN\]' "$TMP/eg")
  if [ "$NF" -gt 0 ]; then FAIL 2.5 "egress test from $NS: $NF host(s) unreachable: $(grep -E '\[FAIL\]' "$TMP/eg" | awk '{print $3}' | head -6 | tr '\n' ' ')"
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
GD=""; [ "$MODE" = split ] && GD=$(jq -r '.grpcDomain // empty' <<<"$QRS")   # separate gRPC hostname only in split mode
INFO 2.6 "QueryRouter mode $MODE, hostname ${HD:-none}${GD:+, gRPC $GD}"
[ -z "$HD" ] && FAIL 2.6 "QueryRouter has no hostname (auth.domain / status.httpDomain): DNS, certificate and live endpoint checks below can't run"
SVC=$(kc -n "$NS" get svc -o json | jq -c '[.items[]|select(.spec.type=="LoadBalancer")][0] // empty')
if [ -z "$SVC" ]; then FAIL 2.6 "no LoadBalancer service in $NS"
else
  SN=$(jq -r .metadata.name <<<"$SVC"); LBH=$(jq -r '.status.loadBalancer.ingress[0].hostname // empty' <<<"$SVC")
  PORTS=$(jq -r '[.spec.ports[].port]|join(",")' <<<"$SVC"); SRC=$(jq -r '(.spec.loadBalancerSourceRanges//[])|join(",")' <<<"$SVC")
  INTERNAL=$( [ "$(jq -r '.metadata.annotations["service.beta.kubernetes.io/aws-load-balancer-scheme"] // .metadata.annotations["service.beta.kubernetes.io/aws-load-balancer-internal"] // ""' <<<"$SVC")" = internal ] || [ "$(jq -r '.metadata.annotations["service.beta.kubernetes.io/aws-load-balancer-internal"] // ""' <<<"$SVC")" = true ] && echo true || echo false)
  [ -z "$LBH" ] && FAIL 2.6 "service $SN has no load balancer address (LB controller couldn't create it? kubectl describe svc $SN)" || PASS 2.6 "service $SN -> $LBH (ports $PORTS$( [ "$INTERNAL" = true ] && echo ', internal NLB'))"
  for p in 443 5432; do grep -qw $p <<<"${PORTS//,/ }" || FAIL 2.6 "service $SN doesn't expose $p"; done
  [ -n "$SRC" ] && INFO 2.6 "allowed source ranges: $SRC" || INFO 2.6 "no loadBalancerSourceRanges: open to any source the LB scheme allows (IP allowlist enforced in Envoy)"
  if [ -n "$LBH" ]; then
    LB=$(aw elbv2 describe-load-balancers 2>/dev/null | jq -c --arg h "$LBH" '.LoadBalancers[]|select(.DNSName==$h)')
    if [ -z "$LB" ]; then WARN 2.6 "load balancer $LBH not found via elbv2 (classic ELB?)"
    else
      INFO 2.6 "LB scheme $(jq -r .Scheme <<<"$LB"), state $(jq -r .State.Code <<<"$LB")"
      [ "$(jq -r .State.Code <<<"$LB")" = active ] || FAIL 2.6 "LB state is $(jq -r .State.Code <<<"$LB")"
      for tg in $(aw elbv2 describe-target-groups --load-balancer-arn "$(jq -r .LoadBalancerArn <<<"$LB")" | jq -r '.TargetGroups[]|"\(.TargetGroupArn)"'); do
        th=$(aw elbv2 describe-target-health --target-group-arn "$tg" | jq -r '[.TargetHealthDescriptions[].TargetHealth|.State+":"+(.Reason//"")]')
        port=$(aw elbv2 describe-target-groups --target-group-arns "$tg" | jq -r '.TargetGroups[0].Port')
        h=$(jq '[.[]|select(startswith("healthy"))]|length' <<<"$th"); n=$(jq length <<<"$th")
        if [ "$h" -gt 0 ]; then PASS 2.6 "target group port $port: $h/$n targets healthy"
        else FAIL 2.6 "target group port $port: no healthy targets ($(jq -r 'unique|join(" ")' <<<"$th"))"; fi
      done
      # subnet NACLs on the path (stateless): LB subnets let users in on 443 / 5432 and replies out; target subnets let the LB in
      VPCID=$(jq -r .VpcId <<<"$LB"); VPCCIDR=$(aw ec2 describe-vpcs --vpc-ids "$VPCID" | jq -r '.Vpcs[0].CidrBlock')
      NACLS=$(aw ec2 describe-network-acls --filters Name=vpc-id,Values="$VPCID" 2>/dev/null | jq -c '.NetworkAcls')
      if [ -z "$NACLS" ] || [ "$NACLS" = null ]; then WARN 2.6 "could not read network ACLs (ec2:DescribeNetworkAcls): NACL checks skipped"
      else
        nacl_of(){ jq -c --arg s "$1" '([.[]|select(any(.Associations[]?; .SubnetId==$s))][0]) // ([.[]|select(.IsDefault)][0])' <<<"$NACLS"; }
        nchk(){ local nj r n; nj=$(nacl_of "$1"); r=$(nacl_dec "$nj" "$2" "$3" "$4"); set -- "$@" $r
          if [ "$6" = deny ]; then n=$(nacl_narrow "$nj" "$2" "$3" "$7"); NBAD=1
            if [ -n "$n" ]; then WARN 2.6 "subnet $1 NACL $(jq -r .NetworkAclId <<<"$nj") $( [ "$2" = true ] && echo out || echo in)bound port $3 only for $n (rule $7 denies the rest of $4): $5 for anyone else"
            else FAIL 2.6 "subnet $1 NACL $(jq -r .NetworkAclId <<<"$nj") denies $( [ "$2" = true ] && echo out || echo in)bound port $3 $( [ "$2" = true ] && echo to || echo from) $4 (rule $7): $5"; fi; fi; }
        NBAD=0; USRC=0.0.0.0/0; [ "$INTERNAL" = true ] && USRC=$VPCCIDR
        for sn in $(jq -r '.AvailabilityZones[].SubnetId' <<<"$LB"); do
          nchk "$sn" false 443 "$USRC" "users can't reach the LB (HTTPS / JDBC / ODBC) though LB and targets look healthy"
          nchk "$sn" false 5432 "$USRC" "PostgreSQL-wire clients can't reach the LB"
          nchk "$sn" true 33000 "$USRC" "replies to users (ephemeral ports) are dropped: connections hang"
        done
        TIPS=$(for tg in $(aw elbv2 describe-target-groups --load-balancer-arn "$(jq -r .LoadBalancerArn <<<"$LB")" | jq -r '.TargetGroups[].TargetGroupArn'); do aw elbv2 describe-target-health --target-group-arn "$tg" | jq -r '.TargetHealthDescriptions[].Target.Id'; done | sort -u | paste -sd, -)
        for sn in $( [ -n "$TIPS" ] && aw ec2 describe-network-interfaces --filters Name=addresses.private-ip-address,Values="$TIPS" | jq -r '.NetworkInterfaces[].SubnetId' | sort -u); do
          nchk "$sn" false 8443 "$VPCCIDR" "the LB can't reach Envoy (target port 8443): targets go unhealthy"
          nchk "$sn" false 5432 "$VPCCIDR" "the LB can't reach Envoy on 5432"
        done
        [ "$NBAD" = 0 ] && PASS 2.6 "subnet NACLs allow users -> LB (443 / 5432 + replies) and LB -> Envoy"
      fi
      TINST=$( [ -n "$TIPS" ] && aw ec2 describe-network-interfaces --filters Name=addresses.private-ip-address,Values="$TIPS" | jq -r '[.NetworkInterfaces[].Attachment.InstanceId // empty]|unique|join(" ")')
      tsg_check 2.6 "$C" $TINST
      # what the LB controller itself complains about (SG rules, target registration) in the last hour
      # warnings count only if the binding hasn't reconciled successfully since (old events linger for an hour)
      TGBW=$(kc -n "$NS" get events --field-selector involvedObject.kind=TargetGroupBinding -o json 2>/dev/null | jq -r --argjson now "$(date +%s)" '
        def ts: ((.lastTimestamp // .eventTime // "1970-01-01T00:00:00Z")|sub("\\..*Z$";"Z")|fromdateiso8601);
        [.items[]|select(ts > ($now-3600))]|group_by(.involvedObject.name)[]
        | (map(select(.type=="Normal"))|map(ts)|max // 0) as $ok
        | map(select(.type=="Warning" and ts > $ok))|.[]|"\(.reason): \(.message)"' | sort -u | head -2 | paste -sd'|' -)
      [ -n "$TGBW" ] && FAIL 2.6 "AWS LB controller can't reconcile our targets: $(cut -c1-300 <<<"$TGBW")" || PASS 2.6 "AWS LB controller reconciles our target groups (no open warnings)"
    fi
  fi
fi
# hostname -> LB
for d in $HD $GD; do
  ip=$(dig +short "$d" | grep -E '^[0-9.]+$' | sort | tr '\n' ' '); lip=$(dig +short "$LBH" | grep -E '^[0-9.]+$' | sort | tr '\n' ' ')
  if [ -n "$ip" ] && { [ "$ip" = "$lip" ] || [ -n "$(comm -12 <(tr ' ' '\n' <<<"$ip" | sort) <(tr ' ' '\n' <<<"$lip" | sort) | grep .)" ]; }; then PASS 2.6 "$d -> our LB"
  elif [ "${INTERNAL:-}" = true ] && [ -z "$ip" ]; then WARN 2.6 "$d doesn't resolve from here: with an internal NLB the record usually lives in their private DNS (Route 53 private zone); from inside it must point to $LBH"
  elif [ -z "$ip" ]; then FAIL 2.6 "$d doesn't resolve (DNS record missing?)"
  elif [ "${INTERNAL:-}" = true ]; then FAIL 2.6 "$d resolves to $ip, not our internal NLB ($lip): a public / stale record; their (private) DNS must point it to $LBH"
  else FAIL 2.6 "$d resolves to $ip, not our LB ($lip)"; fi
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
    else FAIL 2.6 "$d:443 connection timed out from here: something drops traffic before Envoy (subnet NACL, firewall or SG in front of the LB, or a network policy blocking Envoy; see the NACL and 2.5 lines)"; fi
    tcp "$d" 5432 5 2>/dev/null && PASS 2.6 "$d:5432 (PostgreSQL wire) open" || WARN 2.6 "$d:5432 not reachable from here"
    continue
  fi
  out=$(echo | openssl s_client -connect "$d:443" -servername "$d" -verify_return_error 2>&1 </dev/null | grep -E 'Verify return code|errno|refused|timed out' | head -1)
  case $out in *"return code: 0"*) PASS 2.6 "https://$d:443 answers with a trusted certificate";;
    "") WARN 2.6 "$d:443 no TLS answer from here (private LB? run from inside the network)";;
    *) FAIL 2.6 "$d:443 TLS: $out";; esac
  tcp "$d" 5432 5 2>/dev/null && PASS 2.6 "$d:5432 (PostgreSQL wire) open" || WARN 2.6 "$d:5432 not reachable from here"
done
# internal NLB: try the LB itself (only answers from inside their network)
if [ "${INTERNAL:-}" = true ] && [ -n "${LBH:-}" ]; then
  tcp "$LBH" 443 5 2>/dev/null && PASS 2.6 "internal NLB $LBH:443 answers from here" || WARN 2.6 "internal NLB $LBH:443 not reachable from here: expected outside their network (VPN / Direct Connect / peering); rerun ROWS=2.6 from inside it"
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
