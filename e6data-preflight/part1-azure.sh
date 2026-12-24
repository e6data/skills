#!/usr/bin/env bash
# Preflight Part 1 (before deployment), Azure AKS.
# Read-only: az show / list, kubectl get / can-i / server-side dry run (nothing saved).
# The egress test (egress-test.sh, CLOUD=azure) is separate: it starts one short-lived pod.
# Expected values come from our serverless setup (e6data's install).
# Usage: part1-azure.sh <resource-group> <cluster>    (az logged in to the subscription, KUBECONFIG set)
set -u
G=${1:?resource group}; C=${2:?cluster}; DIR=$(cd "$(dirname "$0")" && pwd)
SUB=${SUB:-$(az account show --query id -o tsv)}
Z(){ az "$@" --subscription "$SUB" -o json; }   # az needs the subcommand first
K="kubectl"
SUM=()
hr(){ printf '\n===== %s =====\n' "$1"; }
v(){ printf '[%s] %s: %s\n' "$1" "$2" "$3"; SUM+=("$1|$2|$3"); }

# What e6data needs on Azure (serverless: e6data's install)
OUR_KP=1.7.1                      # KARPENTER_VERSION (Dolphin build of karpenter-provider-azure)
# the Karpenter our install steps (docs) install: Microsoft's chart, version $OUR_KP, as kube-system/karpenter
DOC_KP_IMG=mcr.microsoft.com/aks/karpenter/controller; DOC_KP_K8S=1.34   # newest Kubernetes it works on: on 1.35 its nodes never join
OUR_CM=v1.20.0; OUR_CM_REL=cert-manager/cert-manager   # production: v1.20.0 (19 envs), v1.17.2 (10)
PINNED=${PINNED_SKUS:-Standard_E32pds_v6 Standard_E32ps_v6}   # engine / metadata VM sizes releases pin (arm64 Cobalt)
FAMS=${FAMS:-D E F L}             # required VM families (karpenter.azure.com/sku-family; serverless NODEPOOL_INSTANCE_FAMILIES)
MIN_VCPU=${MIN_VCPU:-1000}        # total regional vCPU quota e6data recommends (engine clusters scale out)
FAIL_VCPU=${FAIL_VCPU:-200}       # below this nothing useful runs
OUR_TAINTS="workspace-name e6data-node-type"

CL=$(Z aks show -g "$G" -n "$C") || { echo "can't read AKS cluster $G/$C in subscription $SUB (az login / subscription / name?)"; exit 1; }
LOC=$(jq -r .location <<<"$CL"); VER=$(jq -r '.currentKubernetesVersion // .kubernetesVersion' <<<"$CL"); MINOR=$(echo "$VER" | cut -d. -f1,2)

hr "1.1 Cluster basics"
SUPPORTED=$(Z aks get-versions --location "$LOC" --query 'values[].version' | jq -r '.[]' | sort -V)
OLDEST=$(echo "$SUPPORTED" | head -1); PLAN=$(jq -r '.supportPlan // "KubernetesOfficial"' <<<"$CL")
echo "version $VER ($PLAN)  location $LOC  supported in $LOC: $(echo $SUPPORTED)"
if ! grep -qx "$MINOR" <<<"$SUPPORTED"; then v WARN 1.1 "(version checks are not blockers yet) Kubernetes $MINOR is not a supported AKS version in $LOC (supported: $(echo $SUPPORTED))"
elif [ "$MINOR" = "$OLDEST" ] && [ "$PLAN" != AKSLongTermSupport ]; then v WARN 1.1 "Kubernetes $MINOR is the oldest supported AKS version in $LOC: upgrade soon"
else v PASS 1.1 "Kubernetes $VER supported ($PLAN)"; fi
PRIV=$(jq -r '.apiServerAccessProfile.enablePrivateCluster // false' <<<"$CL"); AIPS=$(jq -r '(.apiServerAccessProfile.authorizedIpRanges // []) | join(",")' <<<"$CL")
AAD=$(jq -r 'if .aadProfile then (if .aadProfile.enableAzureRbac then "Entra ID + Azure RBAC" else "Entra ID + Kubernetes RBAC" end) else "local accounts only" end' <<<"$CL")
echo "private=$PRIV authorizedIPs=${AIPS:-any} auth=$AAD localAccountsDisabled=$(jq -r '.disableLocalAccounts // false' <<<"$CL")"
[ "$(jq -r '.disableLocalAccounts // false' <<<"$CL")" = true ] && v INFO 1.1 "local accounts disabled ($AAD): the installer / CI must log in through Entra with kubelogin (az login, service principal or workload identity) and hold $( [ "$(jq -r '.aadProfile.enableAzureRbac // false' <<<"$CL")" = true ] && echo 'the Azure Kubernetes Service RBAC Cluster Admin role on the cluster' || echo 'a cluster-admin binding for their Entra group'); 'az aks get-credentials --admin' won't work. 1.8 checks what this identity can do"
# API allowlist must include the cluster's OWN egress IPs: nodes (kubelet, AKS bootstrap) reach the public API through them.
# Tested Dec 14: allowlist without them -> AKS update failed, nodes "could not reach API server" (VMExtensionError_K8SAPIServerConnFail)
if [ -n "$AIPS" ] && [ "$PRIV" != true ]; then
  EIPS=$( { for i in $(jq -r '.networkProfile.loadBalancerProfile.effectiveOutboundIPs[]?.id' <<<"$CL"); do Z network public-ip show --ids "$i" | jq -r .ipAddress; done
            for i in $(jq -r '.networkProfile.natGatewayProfile.effectiveOutboundIPs[]?.id' <<<"$CL"); do Z network public-ip show --ids "$i" | jq -r .ipAddress; done; } 2>/dev/null | grep -E '^[0-9.]+$' | sort -u)
  MISSIP=$(for ip in $EIPS; do jq -rn --arg ip "$ip" --arg r "$AIPS" '
      def ip2n: split(".")|map(tonumber)|.[0]*16777216+.[1]*65536+.[2]*256+.[3];
      def net($n;$l): ($n / pow(2;32-$l)|floor);
      ($r|split(",")|map(if test("/") then . else .+"/32" end)) as $cs
      | if any($cs[]; (split("/")) as $c|($c[1]|tonumber) as $l|net($c[0]|ip2n;$l)==net($ip|ip2n;$l)) then empty else $ip end'; done | paste -sd' ' -)
  if [ -z "$EIPS" ]; then v WARN 1.1 "API server only allows $AIPS; couldn't read the cluster's outbound IPs (outbound type $(jq -r .networkProfile.outboundType <<<"$CL")): make sure the nodes' egress IPs are in it"
  elif [ -n "$MISSIP" ]; then v FAIL 1.1 "BLOCKER: API server allowlist ($AIPS) leaves out the cluster's own outbound IP(s) $MISSIP: nodes can't reach the API (new nodes never join, AKS updates fail). Add them"
  else v PASS 1.1 "API server allowlist includes the cluster's outbound IPs ($EIPS); the machine that installs must be in it too"; fi
fi
# kubeconfig must point at THIS cluster: a wrong context makes every Kubernetes check read another cluster
KSRV=$($K config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null); KH=$(sed -E 's#^https?://##; s#[:/].*##' <<<"$KSRV" | tr A-Z a-z)
if [ -z "${KUBE_SERVER_OK:-}" ] && ! jq -r '.fqdn, .privateFqdn, .azurePortalFqdn' <<<"$CL" | tr A-Z a-z | grep -qxF "${KH:-none}"; then
  v FAIL 1.1 "kubeconfig points at ${KSRV:-nothing}, not $C ($(jq -r '.fqdn // .privateFqdn' <<<"$CL")): every Kubernetes check would read the wrong cluster. Run: az aks get-credentials -g $G -n $C (tunnel / proxy on purpose? set KUBE_SERVER_OK=1)"; exit 1; fi
KERR=$($K --request-timeout=10s get --raw /version 2>&1 >/dev/null) && KERR=""   # judge by exit code: plugin warnings on stderr are not failures
if [ -n "$KERR" ] && ! grep -qiE 'unauthorized|forbidden|must be logged in' <<<"$KERR"; then
  KOK=0
  if [ "$PRIV" = true ]; then WHY="private cluster: run preflight/install from inside the VNet (bastion, VPN, self-hosted runner) or use 'az aks command invoke'"
  elif [ -n "$AIPS" ]; then WHY="API server only allows $AIPS: add this machine's IP or run from inside"
  else WHY="$(echo "$KERR" | head -1 | cut -c1-150)"; fi
  v FAIL 1.1 "API not reachable from here: $WHY. Kubernetes checks skipped"
elif grep -qiE 'unauthorized|must be logged in' <<<"$KERR"; then KOK=0; v FAIL 1.1 "API reachable, but $(az account show --query user.name -o tsv) is not authorized in the cluster ($AAD): Kubernetes checks skipped"
elif [ "$($K auth can-i list nodes 2>/dev/null)" != yes ]; then KOK=1; v WARN 1.1 "API reachable, but this identity can't list nodes: Kubernetes checks will be incomplete"
else KOK=1; v PASS 1.1 "API reachable and authorized"; fi
NODES_OK=0; [ "$KOK" = 1 ] && [ "$($K auth can-i list nodes 2>/dev/null)" = yes ] && NODES_OK=1
# cluster-wide read: without it "not found" means "can't see", not "missing" (scoped installers, namespace-only access)
RK=0; [ "$KOK" = 1 ] && [ "$($K auth can-i list deployments --all-namespaces 2>/dev/null)" = yes ] && [ "$($K auth can-i list daemonsets --all-namespaces 2>/dev/null)" = yes ] && RK=1
[ "$KOK" = 1 ] && [ "$RK" != 1 ] && v WARN 1.1 "this identity can't list Deployments / DaemonSets cluster-wide: add-on and identity-agent checks (1.3, 1.4) are skipped instead of reported missing. Rerun as the identity that will install, with cluster-wide read"
if [ "$KOK" = 1 ]; then
$K get nodes -o custom-columns='NAME:.metadata.name,SIZE:.metadata.labels.node\.kubernetes\.io/instance-type,ARCH:.status.nodeInfo.architecture,ZONE:.metadata.labels.topology\.kubernetes\.io/zone,CPU:.status.allocatable.cpu,MEM:.status.allocatable.memory'
# our base add-ons on AKS tolerate CriticalAddonsOnly (they run on the system pool); virtual nodes (ACI) don't count
UNTAINTED=$($K get nodes -o json | jq '[.items[] | select(.metadata.labels.type!="virtual-kubelet") | select(((.spec.taints // []) | map(select((.effect=="NoSchedule" or .effect=="NoExecute") and (.key|startswith("node.kubernetes.io/")|not) and .key!="CriticalAddonsOnly")) | length)==0)] | length')
NOTREADY=$([ "$NODES_OK" = 1 ] && $K get nodes -o json | jq -r '.items[] | select(any(.status.conditions[]; .type=="Ready" and .status!="True")) | "\(.metadata.name): \([.status.conditions[] | select(.type=="Ready") | .message][0] | .[0:110])"' | paste -sd';' -)
OSES=$([ "$NODES_OK" = 1 ] && $K get nodes -o json | jq -r '[.items[].status.nodeInfo.osImage | select(. != null and . != "")] | unique | join(", ")')
[ -n "$OSES" ] && v INFO 1.1 "node OS: $OSES"
# Windows nodes: our e6-operator (base install) has no kubernetes.io/os selector, only a preferred affinity, so a replica can
# be scheduled on an untainted Windows node and never start (Linux image). A NoSchedule taint on the Windows pool keeps us off.
WINJ=$($K get nodes -l kubernetes.io/os=windows -o json 2>/dev/null)
WIN_ALL=$(jq -r '[.items[].metadata.name] | join(",")' <<<"${WINJ:-{\"items\":[]\}}")
WIN_OPEN=$(jq -r '[.items[] | select([(.spec.taints // [])[] | select(.effect=="NoSchedule" or .effect=="NoExecute")] | length == 0) | .metadata.name] | join(",")' <<<"${WINJ:-{\"items\":[]\}}")
if [ -n "$WIN_OPEN" ]; then v WARN 1.1 "Windows nodes without a NoSchedule taint ($WIN_OPEN): our e6-operator has no Linux node selector, so a replica can land there and never start. Taint the Windows pool (e.g. os=windows:NoSchedule) or add nodeSelector kubernetes.io/os=linux to our operator values"
elif [ -n "$WIN_ALL" ]; then v PASS 1.1 "Windows nodes ($WIN_ALL) are tainted NoSchedule: our pods stay on Linux nodes"; fi
[ -n "$NOTREADY" ] && v FAIL 1.1 "nodes NotReady (fix this first, most other failures follow from it): $NOTREADY"
if [ "$NODES_OK" != 1 ]; then v INFO 1.1 "node checks skipped (this identity can't list nodes)"
elif [ "$UNTAINTED" -gt 0 ]; then v PASS 1.1 "$UNTAINTED node(s) without blocking taints for add-ons"
else
  TAINTS=$($K get nodes -o json | jq -r '[.items[].spec.taints[]? | select((.effect=="NoSchedule" or .effect=="NoExecute") and (.key|startswith("node.kubernetes.io/")|not)) | "\(.key)=\(.value // ""):\(.effect)"] | unique | join(", ")')
  if jq -e 'any(.agentPoolProfiles[]; .enableAutoScaling) or (.nodeProvisioningProfile.mode=="Auto")' <<<"$CL" >/dev/null || $K get deploy -A -o name | grep -q karpenter; then
    v WARN 1.1 "every node is tainted ($TAINTS): our add-ons stay Pending until their autoscaler adds a node they tolerate"
  else v FAIL 1.1 "every node is tainted ($TAINTS) and there is no autoscaler: our operator and add-ons have nowhere to run (add an untainted node pool, or tolerate $TAINTS)"; fi
fi
fi  # KOK

SYSP=$(jq -r '[.agentPoolProfiles[] | select(.mode=="System") | "\(.name)(\(.count))"] | join(",")' <<<"$CL")
[ -n "$SYSP" ] && v PASS 1.1 "system-mode pool: $SYSP (our operator requires kubernetes.azure.com/mode=system)" || v FAIL 1.1 "no system-mode pool: our operator has required affinity to kubernetes.azure.com/mode=system"

hr "1.2 Node provisioning"
# older az CLIs don't return nodeProvisioningProfile: read it from ARM with a newer API version
NAP=$(jq -r '.nodeProvisioningProfile.mode // empty' <<<"$CL")
[ -z "$NAP" ] && NAP=$(az resource show --ids "$(jq -r .id <<<"$CL")" --api-version 2025-07-01 --query properties.nodeProvisioningProfile.mode -o tsv 2>/dev/null)
NAP=${NAP:-Manual}
echo "$CL" | jq -r '.agentPoolProfiles[] | "  pool \(.name): \(.mode) \(.vmSize) \(.osSKU) \(if .scaleSetPriority=="Spot" then "Spot" else "Regular" end) autoscale=\(.enableAutoScaling) \(.minCount // "-")-\(.maxCount // "-") count=\(.count) taints=\((.nodeTaints // [])|join(","))"'
if [ "$NAP" = Auto ]; then
  v FAIL 1.2 "AKS node auto-provisioning (NAP) is on: AKS runs Karpenter and owns the karpenter.sh / karpenter.azure.com CRDs. Our base install's Karpenter step (CRDs with --force-conflicts + our controller) would overwrite them silently: skip it"
  if [ "$KOK" = 1 ]; then  # NAP uses the same AKSNodeClass API as our template: does ours fit its version?
    NPO=$($K apply --dry-run=server -f "$DIR/dryrun-karpenter-azure-nodeclass.yaml" -f "$DIR/dryrun-karpenter-azure-nodepool.yaml" 2>&1)
    BADF=$(grep -oE 'unknown field "[^"]+"' <<<"$NPO" | sort -u | paste -sd, -)
    if [ -n "$BADF" ]; then v FAIL 1.2 "NAP's AKSNodeClass rejects our template ($BADF): drop it to use NAP (instanceStorePolicy=RAID0 is our local-NVMe scratch; without it emptyDir scratch lands on the OS disk)"
    elif grep -qiE 'error' <<<"$NPO"; then v FAIL 1.2 "NAP rejects our AKSNodeClass/NodePool: $(grep -iE error <<<"$NPO" | head -1 | cut -c1-200)"
    else v PASS 1.2 "NAP accepts our AKSNodeClass + NodePool templates (dry run)"; fi
  fi
fi
if [ "$KOK" = 1 ]; then
KPD=$($K get deploy -A -o json | jq -r '.items[] | select(any(.spec.template.spec.containers[]; .image|test("karpenter|/dolphin"))) | "\(.metadata.namespace)/\(.metadata.name)"' | head -1)
if [ -n "$KPD" ]; then
  KPIMG=$($K -n "${KPD%%/*}" get deploy "${KPD#*/}" -o jsonpath='{.spec.template.spec.containers[0].image}'); KPVER=$(echo "$KPIMG" | sed -E 's/@.*//; s/.*://')
  if echo "$KPIMG" | grep -q dolphin; then v INFO 1.2 "Karpenter in $KPD ($KPVER) comes from an earlier e6data install"
  else
    if [ "$KPD" = kube-system/karpenter ] && [ "${KPIMG%%[:@]*}" = "$DOC_KP_IMG" ] && [ "${KPVER#v}" = "$OUR_KP" ]; then
      KPDOC=1; KPN=Karpenter   # same source, version and place as our install steps: not a conflict
      if [ "$(printf '%s\n' "$MINOR" "$DOC_KP_K8S" | sort -V | tail -1)" != "$DOC_KP_K8S" ]; then
        v FAIL 1.2 "Karpenter $KPVER ($KPD) works up to Kubernetes $DOC_KP_K8S and this cluster runs $MINOR: the nodes it creates never join. Use a Kubernetes $DOC_KP_K8S cluster"
      else v PASS 1.2 "Karpenter $KPVER ($KPD) is the one our install steps install. If it was here before e6data, skip the Karpenter step and reuse it"; fi
    else
      KPN="their Karpenter"
      [ "${KPVER#v}" = "$OUR_KP" ] && v INFO 1.2 "their Karpenter $KPVER ($KPD) = our version" || v WARN 1.2 "their Karpenter $KPVER ($KPD); ours is v$OUR_KP"
      v FAIL 1.2 "our base install would overwrite their Karpenter CRDs with v$OUR_KP (kubectl --server-side --force-conflicts, no error) and add a second controller: skip our Karpenter step and reuse theirs (external node provisioning), or agree to replace theirs"
    fi
    # customers' nodes always use the templates from our install steps (no instanceStorePolicy), whoever installed Karpenter
    NPO=$($K apply --dry-run=server -f "$DIR/dryrun-karpenter-azure-install-steps.yaml" 2>&1)
    if grep -qiE 'error|unknown field' <<<"$NPO"; then v FAIL 1.2 "$KPN rejects the AKSNodeClass / NodePool from our install steps: $(grep -iE 'error|unknown field' <<<"$NPO" | head -1 | cut -c1-200)"
    else v PASS 1.2 "$KPN accepts the AKSNodeClass + NodePool from our install steps (dry run)"; fi
  fi
fi
fi  # KOK
CA_POOLS=$(jq -r '[.agentPoolProfiles[] | select(.enableAutoScaling) | .name] | join(",")' <<<"$CL")
# our engine pods get their own nodes, never the system pool: an autoscaling system pool (our install steps create one) doesn't decide who scales the engine
CA_USER=$(jq -r '[.agentPoolProfiles[] | select(.enableAutoScaling and .mode!="System") | .name] | join(",")' <<<"$CL")
if [ -n "$CA_USER" ] && [ "$NAP" != Auto ] && [ "$KOK" != 1 ]; then
  v INFO 1.2 "cluster autoscaler on pools: $CA_USER; can't tell if Karpenter also runs (Kubernetes API not usable from here), so autoscaler fit checks skipped"
elif [ -n "$CA_USER" ] && [ "$NAP" != Auto ] && [ -z "${KPD:-}" ]; then
  v INFO 1.2 "cluster autoscaler on pools: $CA_USER (it can only grow existing pools)"
  for s in $PINNED; do
    # a pool of the size only helps if it can still grow: room = maxCount - count (round 3, A29)
    ROOM=$(jq -r --arg s "$s" '[.agentPoolProfiles[] | select(.enableAutoScaling and .vmSize==$s) | "\(.name)=\(.maxCount - .count)/\(.maxCount)"] | join(" ")' <<<"$CL")
    if [ -z "$ROOM" ]; then v FAIL 1.2 "cluster autoscaler: no autoscaling pool uses $s (our release pins it): those pods stay Pending"
    elif echo "$ROOM" | tr ' ' '\n' | grep -qvE '=0/'; then v PASS 1.2 "an autoscaling pool uses $s with room to grow (free/max: $ROOM)"
    else v FAIL 1.2 "cluster autoscaler: the pool(s) of $s are at their max count (free/max: $ROOM): the autoscaler can't add a node, so new $s pods stay Pending. Raise maxCount"; fi
  done
  # AKS taints Spot pools kubernetes.azure.com/scalesetpriority=spot:NoSchedule; only our MetadataServices tolerate it
  SPOTP=$(jq -r '[.agentPoolProfiles[] | select(.enableAutoScaling and .scaleSetPriority=="Spot") | .name] | join(",")' <<<"$CL")
  [ -n "$SPOTP" ] && v FAIL 1.2 "autoscaling Spot pools ($SPOTP) carry AKS's kubernetes.azure.com/scalesetpriority=spot taint: our MetadataServices tolerate it, our engine (QueryService) pods don't (e6-operator), so engine pods stay Pending there. Use Regular pools for the engine or add the toleration"
  jq -e 'any(.agentPoolProfiles[]; (.nodeLabels // {})["karpenter.sh/capacity-type"])' <<<"$CL" >/dev/null \
    || v FAIL 1.2 "cluster autoscaler: our releases require node label karpenter.sh/capacity-type; no pool sets it, so pinned pods stay Pending even on the right size (we found no code that drops this pin in external mode)"
elif [ -z "$CA_USER" ] && [ "$NAP" != Auto ] && [ -z "${KPD:-}" ]; then
  if [ "$KOK" != 1 ]; then v INFO 1.2 "can't tell if Karpenter runs here (Kubernetes API not usable from here); checking what Karpenter $OUR_KP from our install steps needs below"
  else v INFO 1.2 "nothing here creates engine nodes yet (no Karpenter, NAP or autoscaling user pool$([ -n "$CA_POOLS" ] && echo "; the autoscaler on system pool $CA_POOLS is fine")): the install adds Karpenter $OUR_KP; checking what it needs below"; fi
  # our Karpenter gets VNET_SUBNET_ID, VNET_GUID, NODE_RESOURCE_GROUP, a bootstrap-token Secret and the kubelet identity (e6data's install)
  NSID=$(jq -r '[.agentPoolProfiles[] | select(.mode=="System") | .vnetSubnetId // empty][0] // empty' <<<"$CL")
  if [ -n "$NSID" ]; then
    VNETID=${NSID%/subnets/*}
    v PASS 1.2 "node subnet for our Karpenter: $(basename "$NSID") (custom VNet)"
    CLID=$(jq -r '.identity.principalId // ([.identity.userAssignedIdentities[]?.principalId][0]) // empty' <<<"$CL")   # system- or user-assigned
    NC=$(az role assignment list --subscription "$SUB" --assignee "$CLID" --scope "$VNETID" --include-inherited --query "[?roleDefinitionName=='Network Contributor' || roleDefinitionName=='Owner' || roleDefinitionName=='Contributor'].roleDefinitionName" -o tsv 2>/dev/null | head -1)
    if [ -z "$CLID" ]; then v WARN 1.2 "could not read the cluster identity: VNet role not checked"
    elif [ -n "$NC" ]; then v PASS 1.2 "cluster identity has $NC on the VNet"; else v WARN 1.2 "cluster identity has no Network Contributor on VNet $(basename "$VNETID") yet: the install steps grant it (Part 2, \"Grant the cluster identity network access\"). Without it, load balancers / NICs in a custom VNet fail"; fi
  else v PASS 1.2 "node subnet for our Karpenter: AKS-managed VNet in $(jq -r .nodeResourceGroup <<<"$CL")"; fi
  if [ "$KOK" = 1 ]; then
    [ "$($K auth can-i create secrets -n kube-system 2>/dev/null)" = yes ] && v PASS 1.2 "can create the bootstrap-token Secret in kube-system (our Karpenter's nodes join with it)" || v FAIL 1.2 "can't create Secrets in kube-system: our Karpenter needs a bootstrap-token Secret there for its nodes to join"
  fi
fi
# our pinned arm64 sizes: offered in this region/zones (no restrictions), and vCPU quota (Regular + Spot)
SKUS=$(Z vm list-skus --location "$LOC" --resource-type virtualMachines --query "[?contains('$(echo $PINNED)', name)]")
USAGE=$(Z vm list-usage --location "$LOC")
for s in $PINNED; do
  row=$(jq -c --arg s "$s" '.[] | select(.name==$s)' <<<"$SKUS")
  if [ -z "$row" ]; then v FAIL 1.2 "$s is not offered in $LOC"; continue; fi
  zones=$(jq -r '[.locationInfo[0].zones[]?] | sort | join(",")' <<<"$row"); restr=$(jq -r '[.restrictions[]? | .reasonCode] | unique | join(",")' <<<"$row")
  fam=$(jq -r .family <<<"$row"); cpus=$(jq -r '.capabilities[] | select(.name=="vCPUs") | .value' <<<"$row")
  read -r used lim <<<"$(jq -r --arg f "$fam" '.[] | select(.name.value==$f) | "\(.currentValue) \(.limit)"' <<<"$USAGE")"
  locr=$(jq -r '[.restrictions[]? | select(.type=="Location")] | length' <<<"$row")
  bad=$(jq -r '[.restrictions[]? | select(.type=="Zone") | .restrictionInfo.zones[]?] | unique | join(",")' <<<"$row")
  ok=$(jq -r --arg b "$bad" '[.locationInfo[0].zones[]? | select(. as $z | ($b|split(",")|index($z))|not)] | sort | join(",")' <<<"$row")
  if [ "$locr" -gt 0 ]; then v FAIL 1.2 "$s in $LOC is restricted for this subscription ($restr)"
  elif [ -n "$bad" ] && [ -z "$ok" ]; then v FAIL 1.2 "$s in $LOC is restricted in every zone for this subscription ($restr)"
  elif [ -n "$bad" ]; then v WARN 1.2 "$s in $LOC only in zone(s) $ok for this subscription (zones $bad restricted: $restr): our nodes can only land there"
  else v PASS 1.2 "$s offered in $LOC (zones ${zones:-none})"; fi
  free=$(( ${lim:-0} - ${used:-0} ))
  [ "$free" -ge "$cpus" ] && v PASS 1.2 "quota $fam: $free vCPUs free (~$((free / cpus)) x $s)" || v FAIL 1.2 "quota $fam: $free vCPUs free, one $s needs $cpus: request a quota increase"
done
LP=$(jq -r '.[] | select(.name.value=="lowPriorityCores") | "\(.currentValue) \(.limit)"' <<<"$USAGE"); read -r lpu lpl <<<"$LP"
v INFO 1.2 "Spot vCPU quota: $(( ${lpl:-0} - ${lpu:-0} )) free (production NodePools are on-demand; Spot only matters if enabled)"
# required VM families: at least one size of each must be offered here without a subscription restriction
ALLSKU=$(Z vm list-skus --location "$LOC" --resource-type virtualMachines --query "[?length(restrictions[?type=='Location'])==\`0\`].name" 2>/dev/null | jq -r '.[]?')
if [ -z "$ALLSKU" ]; then v WARN 1.2 "couldn't list VM sizes in $LOC; e6data needs families: $FAMS"
else
  FMISS=""; FHAVE=""
  for f in $FAMS; do n=$(grep -c "^Standard_${f}[0-9]" <<<"$ALLSKU"); [ "$n" -gt 0 ] && FHAVE="$FHAVE $f($n)" || FMISS="$FMISS $f"; done
  [ -n "$FMISS" ] && v WARN 1.2 "VM families e6data uses are not available in $LOC for this subscription:$FMISS. e6data generally needs: $FAMS (mainly E for engine and metadata). Add them (or use a region that has them), or engine nodes may not come up" \
    || v PASS 1.2 "required VM families available in $LOC:$FHAVE"
fi
# total regional vCPU quota ("Total Regional vCPUs")
read -r tcu tcl <<<"$(jq -r '.[] | select(.name.value=="cores") | "\(.currentValue) \(.limit)"' <<<"$USAGE")"
if [ -z "$tcl" ]; then v WARN 1.2 "couldn't read the total regional vCPU quota in $LOC; e6data recommends at least $MIN_VCPU free vCPUs"
else
  tcf=$((tcl - tcu)); TTXT="quota $tcl, in use $tcu, free $tcf"
  if [ "$tcf" -lt "$FAIL_VCPU" ]; then v FAIL 1.2 "BLOCKER: total regional vCPUs in $LOC: $TTXT. Too little free for e6data (one Standard_E32pds_v6 is 32 vCPUs). Request an increase so at least $MIN_VCPU are free (Usage + quotas, Total Regional vCPUs)"
  elif [ "$tcf" -lt "$MIN_VCPU" ]; then v WARN 1.2 "total regional vCPUs in $LOC: $TTXT. Enough for small clusters, but e6data recommends at least $MIN_VCPU free so clusters can autoscale. Request an increase (Usage + quotas, Total Regional vCPUs)"
  else v PASS 1.2 "total regional vCPUs in $LOC: $TTXT (meets the $MIN_VCPU free e6data recommends to start; raise it as clusters grow and autoscale)"; fi
fi
if [ "$KOK" = 1 ]; then
USED=$($K get nodes -o json | jq -r --arg t "$OUR_TAINTS" '[.items[] | (.spec.taints // [])[] | select(.key as $k | ($t|split(" ")) | index($k)) | .key] | unique | join(",")')
[ "$NODES_OK" != 1 ] || { [ -n "$USED" ] && v INFO 1.2 "nodes already carry our taint keys ($USED): a pool made for e6data, or a clash if another team uses them" || v PASS 1.2 "our taint keys not used by others"; }
fi  # KOK

hr "1.3 Add-ons"
echo "AKS add-ons enabled: $(jq -r '[.addonProfiles // {} | to_entries[] | select(.value.enabled) | .key] | join(" ")' <<<"$CL")"
[ "$(jq -r '.networkProfile.loadBalancerSku // "standard"' <<<"$CL" | tr A-Z a-z)" = standard ] && v PASS 1.3 "Standard load balancer (AKS built-in cloud provider handles our internal LB Service)" || v FAIL 1.3 "Basic load balancer SKU: retired and not supported for our internal LB"
[ "$(jq -r '.storageProfile.diskCsiDriver.enabled // true' <<<"$CL")" = true ] && v PASS 1.3 "Azure Disk CSI driver enabled (we add StorageClass managed-csi-e6)" || v FAIL 1.3 "Azure Disk CSI driver disabled: our PVCs (lakekeeper, metriq) won't provision"
if [ "$KOK" = 1 ] && [ "$RK" = 1 ]; then
DEP=$($K get deploy,ds -A -o json | jq -r '.items[] | "\(.metadata.namespace)/\(.metadata.name) \(.spec.template.spec.containers[0].image|split("/")|last) ready=\(.status.readyReplicas // .status.numberReady // 0)/\(.spec.replicas // .status.desiredNumberScheduled // 0)"')
find_dep(){ grep -E "$1" <<<"$DEP" | head -1; }
# healthy "<ns/name image ready=a/b>": all replicas ready. If not, re-check for up to a minute (nodes joining or a
# rollout in progress), and for a DaemonSet don't count pods on nodes that are NotReady or under 5 minutes old.
healthy(){ local r id ns n i j young; r=$(grep -oE 'ready=[0-9]+/[0-9]+' <<<"$1"); r=${r#ready=}
  [ -n "$r" ] && [ "${r%/*}" = "${r#*/}" ] && [ "${r#*/}" != 0 ] && return 0
  id=${1%% *}; ns=${id%%/*}; n=${id#*/}
  for i in 1 2 3 4 5 6; do sleep 10
    j=$($K -n "$ns" get deploy "$n" -o json 2>/dev/null || $K -n "$ns" get ds "$n" -o json 2>/dev/null) || return 1
    young=$($K get nodes -o json 2>/dev/null | jq --arg now "$(date -u +%s)" '[.items[] | select(any(.status.conditions[]; .type=="Ready" and .status!="True")
             or (($now|tonumber) - (.metadata.creationTimestamp|fromdateiso8601) < 300))] | length' 2>/dev/null || echo 0)
    jq -e --argjson y "${young:-0}" 'if .kind=="DaemonSet" then (.status.desiredNumberScheduled // 0) > 0 and (.status.numberReady // 0) >= ((.status.desiredNumberScheduled // 0) - $y)
         else (.spec.replicas // 1) > 0 and (.status.readyReplicas // 0) >= (.spec.replicas // 1) end' <<<"$j" >/dev/null && return 0
  done; return 1; }
CNI=$(grep -oE '^kube-system/(azure-cns|cilium|calico-node|azure-npm)\b' <<<"$DEP" | head -1)
[ -z "$CNI" ] && CNI=$(grep -oE '/(calico-node|cilium) ' <<<"$DEP" | head -1)
if [ -z "$CNI" ] && [ "$(jq -r '.networkProfile.networkPlugin' <<<"$CL")" = kubenet ]; then
  v INFO 1.3 "kubenet: pod networking is node routing + bridge, no CNI pods to check (1.6 says whether kubenet fits our Karpenter)"
else
[ -n "$CNI" ] && v PASS 1.3 "CNI plugin: ${CNI#*/} ($(jq -r '"\(.networkProfile.networkPlugin) \(.networkProfile.networkPluginMode // "") \(.networkProfile.networkDataplane // "")"' <<<"$CL"))" || v FAIL 1.3 "no CNI plugin pods found (azure-cns / Cilium / Calico): nodes stay NotReady"
fi
DCSI=$(find_dep 'csi-azuredisk-node ')
[ -n "$DCSI" ] && { healthy "$DCSI" && v PASS 1.3 "Azure Disk CSI node driver healthy: $DCSI" || v FAIL 1.3 "Azure Disk CSI node driver not healthy: $DCSI"; }
# cert-manager by controller image (customers name releases anything)
CMJ=$($K get deploy -A -o json | jq -r '.items[] | select(any(.spec.template.spec.containers[]; .image|test("cert-manager-controller"))) | "\(.metadata.namespace) \(.metadata.name) \(.spec.template.spec.containers[0].image|split(":")|last) \(.metadata.annotations["meta.helm.sh/release-name"] // "-")"' | head -1)
if [ -n "$CMJ" ]; then
  read -r CNS CNAME CVER CREL <<<"$CMJ"; CM=$(find_dep "^$CNS/$CNAME ")
  healthy "$CM" && v PASS 1.3 "cert-manager $CVER found: $CNS/$CNAME (release $CREL)" || v FAIL 1.3 "cert-manager $CVER found but not healthy: $CM"
  CMIN=$(echo "$CVER" | sed -E 's/^v?1\.([0-9]+).*/\1/'); KMIN=${MINOR#1.}
  # A version we install and run ourselves is known to work on this Kubernetes, even when it is newer than
  # cert-manager officially lists (serverless Azure stacks run v1.17.2 and v1.20.0). Warn only below that.
  OUR_CM_TESTED=v1.17.2
  if [ "$(printf '%s\n%s\n' "${OUR_CM_TESTED#v}" "${CVER#v}" | sort -V | head -n1)" = "${OUR_CM_TESTED#v}" ]; then
    v PASS 1.3 "cert-manager $CVER: same as or newer than what e6data runs ($OUR_CM_TESTED), works on Kubernetes $MINOR"
  elif [ -n "$CMIN" ] && [ $((CMIN+15)) -lt "$KMIN" ]; then
    v WARN 1.3 "cert-manager $CVER is older than Kubernetes $MINOR supports (needs about v1.$((KMIN-15))+) and older than what e6data runs ($OUR_CM_TESTED); upgrade to $OUR_CM or newer"
  fi
  [ "$CNS/$CREL" != "$OUR_CM_REL" ] && v WARN 1.3 "cert-manager is release '$CREL' in ns '$CNS': installing ours ($OUR_CM_REL) fails on CRD Helm ownership; reuse theirs (if version OK) or use a certificate option from the In-VPC docs"
else v INFO 1.3 "no cert-manager: we install ours (Let's Encrypt DNS01 on Azure DNS), or they pick a certificate option from the In-VPC docs"; fi
DNS=$(find_dep '^kube-system/coredns ')
[ -n "$DNS" ] && { healthy "$DNS" && v PASS 1.3 "CoreDNS healthy: $DNS" || v FAIL 1.3 "CoreDNS not healthy: $DNS"; } || v FAIL 1.3 "CoreDNS not found"
MS=$(find_dep 'metrics-server')
[ -n "$MS" ] && { healthy "$MS" && v PASS 1.3 "metrics-server healthy: $MS" || v WARN 1.3 "metrics-server not healthy: $MS"; } || v WARN 1.3 "no metrics-server: Envoy HPA can't scale"
BAD=$($K get apiservices -o json | jq -r '.items[] | select(any(.status.conditions[]?; .type=="Available" and .status!="True")) | .metadata.name')
[ -n "$BAD" ] && v FAIL 1.3 "API services not available: $BAD" || v PASS 1.3 "all API services available"
WH=$( { $K get validatingwebhookconfigurations -o json; $K get mutatingwebhookconfigurations -o json; } | jq -rs '
  [ .[].items[] | .metadata.name as $n | .webhooks[]? | select(.clientConfig.service)
    | {n:$n, ns:.clientConfig.service.namespace, svc:.clientConfig.service.name, fail:(.failurePolicy=="Fail"), res:[.rules[]?.resources[]?]} ]
  | group_by(.n+.ns+.svc)[] | "\(.[0].n) \(.[0].ns) \(.[0].svc) \(any(.[]; .fail)) \([.[].res[]]|unique|join(","))"')
while read -r n ns svc fail res; do
  [ -z "$n" ] && continue
  ready=$($K -n "$ns" get endpointslices -l kubernetes.io/service-name="$svc" -o json 2>/dev/null | jq '[.items[].endpoints[]? | select(.conditions.ready)] | length')
  [ "${ready:-0}" -gt 0 ] && continue
  if [ "$fail" = true ]; then v FAIL 1.3 "webhook $n ($ns/$svc) has no ready endpoints and failurePolicy=Fail: every create of [$res] is rejected cluster-wide"
  else v WARN 1.3 "webhook $n ($ns/$svc) has no ready endpoints (failurePolicy=Ignore, slows creates of [$res])"; fi
done <<<"$WH"
fi  # KOK

hr "1.4 Identity"
OIDC=$(jq -r '.oidcIssuerProfile.enabled // false' <<<"$CL"); WI=$(jq -r '.securityProfile.workloadIdentity.enabled // false' <<<"$CL")
echo "OIDC issuer: $OIDC ($(jq -r '.oidcIssuerProfile.issuerUrl // "-"' <<<"$CL"))  Workload Identity: $WI"
# serverless binds our identities with Workload Identity federated credentials (e6data's install)
if [ "$OIDC" = true ] && [ "$WI" = true ]; then v PASS 1.4 "OIDC issuer + Workload Identity enabled (what our identities use)"
else v FAIL 1.4 "OIDC issuer=$OIDC, Workload Identity=$WI: both needed for our pods' Azure identities (az aks update --enable-oidc-issuer --enable-workload-identity)"; fi
if [ "$KOK" = 1 ] && [ "${RK:-0}" = 1 ] && [ "$WI" = true ]; then
  WIW=$(find_dep 'azure-wi-webhook')
  [ -n "$WIW" ] && { healthy "$WIW" && v PASS 1.4 "Workload Identity webhook healthy: $WIW" || v FAIL 1.4 "Workload Identity webhook not healthy: $WIW (pods get no Azure token)"; } || v FAIL 1.4 "Workload Identity enabled but its webhook isn't running"
  # proof, not settings: does a pod labelled like ours (azure.workload.identity/use=true) get the token injected?
  WIOUT=$($K -n "${DRYRUN_NS:-default}" run e6-preflight-wi --image=e6labs.azurecr.io/e6data/e6-preflight:dryrun --restart=Never --labels=azure.workload.identity/use=true --dry-run=server -o json --command -- true 2>&1)
  if grep -q 'violates PodSecurity' <<<"$WIOUT"; then v INFO 1.4 "Workload Identity injection not tested: Pod Security in ${DRYRUN_NS:-default} rejected the test pod first (see 1.5)"
  elif grep -q 'failed calling webhook' <<<"$WIOUT" && ! grep -q 'azure-wi' <<<"$WIOUT"; then v INFO 1.4 "Workload Identity injection not tested: another webhook rejected the test pod first ($(grep -oE 'failed calling webhook "[^"]+"' <<<"$WIOUT" | head -1); see 1.3)"
  elif jq -e '.spec.containers[0].env[]? | select(.name=="AZURE_FEDERATED_TOKEN_FILE")' <<<"$WIOUT" >/dev/null 2>&1; then v PASS 1.4 "Workload Identity token is injected into a pod labelled like ours (dry run)"
  else v FAIL 1.4 "Workload Identity token NOT injected into a pod labelled like ours: $(echo "$WIOUT" | grep -oE 'failed calling webhook[^:]*|denied.*' | head -1 | cut -c1-150)"; fi
fi

hr "1.5 Cluster policies"
if [ "$KOK" = 1 ]; then
# e6data already installed and running here (a re-check / upgrade, not a fresh install): our own CRDs, VPA, Karpenter are expected
E6RUN=$($K get deploy -A -o json 2>/dev/null | jq '[.items[]|select(any(.spec.template.spec.containers[]; .image|test("e6-operator")))|select((.status.readyReplicas//0)>0)]|length')
CRDS=$($K get crd -o json | jq -r '.items[] | select(.metadata.name|test("karpenter\\.(sh|azure\\.com)$|cert-manager\\.io$")) | "\(.metadata.name) owner=\(.metadata.annotations["meta.helm.sh/release-name"] // "none")/\(.metadata.annotations["meta.helm.sh/release-namespace"] // "-")"')
[ "${KPDOC:-0}" = 1 ] && CRDS=$(grep -v karpenter <<<"$CRDS")   # they belong to the Karpenter from our install steps
[ -n "$CRDS" ] && { echo "$CRDS"; v $( [ "${E6RUN:-0}" -gt 0 ] && echo INFO || echo WARN ) 1.5 "CRDs we also install already exist$( [ "${E6RUN:-0}" -gt 0 ] && echo " (from the e6data install running here)"): $(echo "$CRDS" | awk '{d=$1; sub(/^[^.]*\./,"",d); o=$2; sub(/owner=/,"",o); print d" (owner "o")"}' | sort -u | paste -sd, -); agree reuse or they conflict"; } || v PASS 1.5 "no CRD overlap with ours"
STUCK=$($K get ns -o json | jq -r '.items[] | select(.status.phase=="Terminating") | "\(.metadata.name) (\([.status.conditions[]? | select(.type=="NamespaceFinalizersRemaining" and .status=="True") | .message][0] // "terminating"))"' | paste -sd';' -)
[ -n "$STUCK" ] && v WARN 1.5 "namespaces stuck in Terminating: $STUCK. If one of them is a name we use, our install can't recreate it"
E6CRD=$($K get crd -o name | grep -cE 'e6data\.io$')
if [ "$E6CRD" -gt 0 ]; then
  E6WH=$( { $K get validatingwebhookconfigurations -o name; $K get mutatingwebhookconfigurations -o name; } | grep -E 'e6-operator|e6data' | sed 's#.*/##' | paste -sd' ' -)
  E6NS=$($K get ns -o name | sed 's#namespace/##' | grep -E '^e6operator$|^e6-|e6data' | paste -sd' ' -)
  E6OBJ=$(for r in namespaceconfigs.e6data.io queryservices.e6data.io metadataservices.e6data.io; do $K get $r -A --no-headers 2>/dev/null; done | wc -l | tr -d ' ')
  E6OP=$($K get deploy -A -o json 2>/dev/null | jq '[.items[]|select(any(.spec.template.spec.containers[]; .image|test("e6-operator")))|select((.status.readyReplicas//0)>0)]|length')
  if [ "${E6OP:-0}" -gt 0 ]; then v INFO 1.5 "e6data is already installed and running here (operator ready; $E6CRD CRDs, $E6OBJ e6data objects): this run re-checks an existing install. For a fresh install, clean it up first"
  else  v WARN 1.5 "earlier e6data install found: $E6CRD e6data CRDs, webhooks [${E6WH:-none}], namespaces [${E6NS:-none}], $E6OBJ e6data objects, operator running=$E6OP. Upgrade it, or clean up before a fresh install"; fi
fi
# policy engines: VAP, Kyverno (classic + CEL), Gatekeeper (incl. the AKS Azure Policy add-on); skip AKS-managed VAPs
POL=$( { $K get validatingadmissionpolicies -o name 2>/dev/null | grep -vE '/(aks-|azure-)';
         for k in clusterpolicies.kyverno.io validatingpolicies.policies.kyverno.io imagevalidatingpolicies.policies.kyverno.io mutatingpolicies.policies.kyverno.io; do $K get $k -o name 2>/dev/null; done;
         $K get constraints -o name 2>/dev/null; } | sed 's#.*/##' | paste -sd' ' -)
# Gatekeeper (incl. Azure Policy add-on): only enforcementAction=deny blocks; dryrun/warn are audit (compliance reports)
GKJ=$($K get constraints -o json 2>/dev/null)
GKWH=$($K get validatingwebhookconfigurations -o name 2>/dev/null | grep -c gatekeeper)
if [ -n "$GKJ" ] && [ "$GKWH" -eq 0 ] && [ "$(jq '.items|length' <<<"$GKJ")" -gt 0 ]; then
  v INFO 1.5 "$(jq '.items|length' <<<"$GKJ") Gatekeeper constraints left behind but no Gatekeeper webhook is running: inert (e.g. Azure Policy add-on was disabled)"; GKJ=""
  POL=$($K get validatingadmissionpolicies -o name 2>/dev/null | grep -vE '/(aks-|azure-)' | sed 's#.*/##' | paste -sd' ' -)
fi
if [ -n "$GKJ" ]; then
  GKD=$(jq -r '[.items[] | select((.spec.enforcementAction // "deny")=="deny") | .kind] | unique | join(", ")' <<<"$GKJ")
  GKA=$(jq -r '[.items[] | select((.spec.enforcementAction // "deny")!="deny")] | length' <<<"$GKJ")
  [ -n "$GKD" ] && v INFO 1.5 "Gatekeeper / Azure Policy constraints that DENY: $GKD (the dry run shows if they block us)"
  [ "$GKA" -gt 0 ] && v INFO 1.5 "$GKA audit-only constraints (dryrun/warn, e.g. Defender for Cloud baseline): don't block, but will report our pods as non-compliant (hostPath, privileged, limits...)"
  POL=$(echo "$POL" | tr ' ' '\n' | grep -v '^azurepolicy-' | paste -sd' ' -)
fi
[ -n "$POL" ] && v INFO 1.5 "other admission policies: $POL (the dry run shows which block us)"
PSA=$($K get ns -o json | jq -r '.items[] | select(.metadata.labels["pod-security.kubernetes.io/enforce"] and .metadata.labels["pod-security.kubernetes.io/enforce"]!="privileged") | "\(.metadata.name)=\(.metadata.labels["pod-security.kubernetes.io/enforce"])"' | paste -sd' ' -)
[ -n "$PSA" ] && v INFO 1.5 "Pod Security enforced on: $PSA"
MUT=$($K get mutatingwebhookconfigurations -o json | jq -r --arg ours "$( [ "${E6RUN:-0}" -gt 0 ] && echo 1 || echo 0)" '.items[] | select(.metadata.name|test("^(azure-wi-webhook|aks-|azure-policy|gatekeeper|cert-manager)")|not) | select(($ours=="1" and .metadata.name=="vpa-webhook-config")|not) | select(any(.webhooks[]?.rules[]?; (.resources // []) | any(.=="pods" or .=="*"))) | .metadata.name' | paste -sd' ' -)
[ -n "$MUT" ] && v WARN 1.5 "third-party mutating webhooks that change pods (sidecars, defaults): $MUT" || v PASS 1.5 "no third-party mutating webhooks"
NP=$($K get networkpolicy -A --no-headers 2>/dev/null | wc -l | tr -d ' ')
ENF=$(jq -r '.networkProfile.networkPolicy // "none"' <<<"$CL"); [ "$ENF" = none ] || [ "$ENF" = null ] && ENF=""
if [ "$NP" -gt 0 ]; then
  DENY=$($K get networkpolicy -A -o json | jq -r '.items[] | select((.spec.podSelector|length)==0) | select((("Egress" as $e | (.spec.policyTypes // []) | index($e)) and ((.spec.egress // [])|length)==0) or (("Ingress" as $i | (.spec.policyTypes // ["Ingress"]) | index($i)) and ((.spec.ingress // [])|length)==0)) | "\(.metadata.namespace)/\(.metadata.name)"' | paste -sd' ' -)
  if [ -z "$ENF" ]; then v INFO 1.5 "$NP NetworkPolicies exist but the cluster has no network policy engine"
  elif [ -n "$DENY" ]; then v WARN 1.5 "default-deny NetworkPolicies enforced by $ENF: $DENY. If our namespaces get these, our pods can't reach DNS, the control plane or each other: we need allow rules"
  else v INFO 1.5 "$NP NetworkPolicies enforced by $ENF (no default-deny found)"; fi
elif [ -n "$ENF" ]; then v INFO 1.5 "network policy engine: $ENF, no policies yet; a default-deny added later would block us"; fi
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
[ "${KOK:-0}" = 1 ] && cw_np 1.5 "$K" e6operator ${DRYRUN_NS:-}
DRYRUN_NS=${DRYRUN_NS:-default}
echo "-- dry run of our objects in namespace $DRYRUN_NS"
OUT1=$($K apply --dry-run=server -f "$DIR/dryrun-objects.yaml" 2>&1)
OUT2=$($K apply --dry-run=server -n "$DRYRUN_NS" -f "$DIR/dryrun-ns-objects-azure.yaml" 2>&1)
printf '%s\n%s\n' "$OUT1" "$OUT2"
ERR=$(printf '%s\n%s\n' "$OUT1" "$OUT2" | grep -iE 'error|denied|forbidden|violat')
if grep -qE 'is forbidden: User' <<<"$ERR"; then v INFO 1.5 "dry run not possible with this identity (it can't create these objects, see 1.8): rerun preflight as the identity that will install"
elif [ -n "$ERR" ]; then
  # read the whole output: Gatekeeper puts each violation on its own line, without "error/denied" words
  REASONS=$(printf '%s\n%s\n' "$OUT1" "$OUT2" | grep -oE "Policy [a-zA-Z0-9-]+ failed: [^;]*|\[[a-z0-9-]+\] [^\[]*|ValidatingAdmissionPolicy '[^']+'[^:]*: [^\"]*|failed calling webhook \"[^\"]+\"|maximum [a-z]+ usage per [A-Za-z]+ is [^,]+, but [a-z]+ is [0-9A-Za-z]+|exceeded quota: [^\"]*|violates PodSecurity \"[a-z]+:[a-z0-9.]+\"" | sort -u)
  [ -z "$REASONS" ] && REASONS=$(echo "$ERR" | head -2 | cut -c1-250)
  while read -r r; do [ -z "$r" ] && continue
    case "$r" in "maximum "*) v FAIL 1.5 "BLOCKER: LimitRange in namespace $DRYRUN_NS: $r. Our engine pods (at least 8 CPU / 16Gi, more in production) are rejected at creation: raise the max or exempt our namespaces";;
      "exceeded quota"*loadbalancers*) v FAIL 1.5 "BLOCKER: ResourceQuota in namespace $DRYRUN_NS forbids LoadBalancer services ($r): our Envoy LoadBalancer Service (443 / 5432) can't be created, so the workspace has no endpoint. Allow 1 LoadBalancer service in our namespace, or agree an ingress through their gateway";;
      "exceeded quota"*) v FAIL 1.5 "BLOCKER: ResourceQuota in namespace $DRYRUN_NS: $r. Engine clusters need room to scale out: raise or exempt";;
      "violates PodSecurity"*) v FAIL 1.5 "BLOCKER: Pod Security Admission in namespace $DRYRUN_NS rejects our pods ($r). Our engine pods mount hostPath (local NVMe scratch), which both baseline and restricted forbid: label the namespaces e6data installs into pod-security.kubernetes.io/enforce=privileged (audit / warn can stay restricted)";;
      "failed calling webhook"*) v FAIL 1.5 "BLOCKER: dry run of our objects in $DRYRUN_NS rejected: $r is unreachable or failing, so our pods / Services can't be created (see 1.3 for its endpoints). Fix the webhook, or set failurePolicy=Ignore / exclude our namespaces";;
      *) v FAIL 1.5 "dry run rejected: $r";; esac; done <<<"$REASONS"
else v PASS 1.5 "dry run of our objects accepted"; fi
MUTOUT=$($K -n "$DRYRUN_NS" run e6-preflight-mutation --image=e6labs.azurecr.io/e6data/e6-preflight:dryrun --restart=Never --dry-run=server -o json --command -- true 2>/dev/null)
if [ -n "$MUTOUT" ]; then
  ADDED=$(jq -r '[.spec.initContainers[]?.name, .spec.containers[].name] | map(select(. != "e6-preflight-mutation")) | join(",")' <<<"$MUTOUT")
  IMG=$(jq -r '.spec.containers[] | select(.name=="e6-preflight-mutation") | .image' <<<"$MUTOUT")
  [ -n "$ADDED" ] && v WARN 1.5 "mutating webhooks add containers to our pods in ns $DRYRUN_NS: [$ADDED] (e.g. a mesh sidecar intercepts Envoy 443/5432 and gRPC)"
  [ "$IMG" != "e6labs.azurecr.io/e6data/e6-preflight:dryrun" ] && v WARN 1.5 "a mutating webhook rewrites our image to $IMG (registry mirror/proxy?): make sure our images exist there"
fi
WARNS=$(printf '%s\n%s\n' "$OUT1" "$OUT2" | grep -i '^warning' | sort -u)
[ -n "$WARNS" ] && v WARN 1.5 "dry run warnings: $(echo "$WARNS" | head -2 | tr '\n' ' ' | cut -c1-300)"
fi  # KOK

hr "1.6 Network"
NPJ=$(jq -c .networkProfile <<<"$CL")
PLUG=$(jq -r '.networkPlugin' <<<"$NPJ"); MODE=$(jq -r '.networkPluginMode // ""' <<<"$NPJ"); OUT=$(jq -r '.outboundType' <<<"$NPJ")
echo "plugin=$PLUG mode=${MODE:-none} dataplane=$(jq -r '.networkDataplane // "-"' <<<"$NPJ") policy=$(jq -r '.networkPolicy // "none"' <<<"$NPJ") podCidr=$(jq -r '.podCidr // "-"' <<<"$NPJ") serviceCidr=$(jq -r '.serviceCidr' <<<"$NPJ") outbound=$OUT"
# overlay + Cilium: who scales the nodes decides whether it's a must
#  - our Karpenter (e6data's install): overlay is a MUST
#  - NAP: Azure itself requires overlay + Cilium
#  - their Karpenter / cluster autoscaler: not our requirement; without overlay only subnet IPs matter (measured below)
DP=$(jq -r '.networkDataplane // "azure"' <<<"$NPJ"); POLICY=$(jq -r '.networkPolicy // "none"' <<<"$NPJ")
if [ "$NAP" = Auto ]; then WHO=nap; elif [ -n "${KPD:-}" ]; then WHO=theirs; elif [ -n "${CA_USER:-}" ]; then WHO=ca; else WHO=ours; fi
case "$WHO" in
  ours)
    if [ "$PLUG" != azure ]; then v FAIL 1.6 "network plugin '$PLUG': our Karpenter only supports Azure CNI (NETWORK_PLUGIN=azure)$([ "$PLUG" = kubenet ] && echo ". AKS migrates kubenet in place: az aks update --network-plugin azure --network-plugin-mode overlay (pods restart; kubenet retires in 2028 anyway)")"
    elif [ "$MODE" != overlay ]; then v FAIL 1.6 "Azure CNI without overlay: our Karpenter (which we install, no other node provisioner found) creates nodes for overlay mode; overlay is a must"
    else v PASS 1.6 "Azure CNI overlay (what our Karpenter needs)"; fi
    [ "$POLICY" != cilium ] && v WARN 1.6 "network policy '$POLICY' (dataplane '$DP'): our Karpenter values default to cilium; set NETWORK_POLICY=$POLICY for this cluster"
    [ "$POLICY" = cilium ] && [ "$DP" = cilium ] && v PASS 1.6 "Cilium dataplane + policy (same as serverless)" ;;
  nap)
    [ "$MODE" = overlay ] && [ "$DP" = cilium ] && v PASS 1.6 "overlay + Cilium (required by NAP)" || v FAIL 1.6 "NAP requires Azure CNI overlay + Cilium dataplane (have: $PLUG ${MODE:-} $DP)" ;;
  theirs|ca)
    [ "$MODE" = overlay ] && v INFO 1.6 "Azure CNI overlay; nodes come from $([ $WHO = ca ] && echo 'the cluster autoscaler' || echo Karpenter), so overlay/Cilium is not our requirement" \
      || v INFO 1.6 "not overlay ($PLUG ${MODE:-}): fine with $([ $WHO = ca ] && echo 'the cluster autoscaler' || echo Karpenter), but each node reserves subnet IPs (see subnet capacity below)" ;;
esac
# node subnets: IP capacity. Azure CNI (non-overlay) reserves maxPods IPs per node from the subnet; overlay only 1 per node.
SUBNETS=$(jq -r '[.agentPoolProfiles[].vnetSubnetId // empty] | unique | .[]' <<<"$CL"); [ -n "${NODE_SUBNETS:-}" ] && SUBNETS=$NODE_SUBNETS
MAXPODS=$(jq -r '[.agentPoolProfiles[].maxPods] | max' <<<"$CL")
if [ -z "$SUBNETS" ]; then
  # AKS-managed VNet: it lives in the node resource group (MC_...), with its own NSG / route table
  NRG=$(jq -r .nodeResourceGroup <<<"$CL")
  SUBNETS=$(Z network vnet list -g "$NRG" | jq -r '.[].subnets[] | select(.name=="aks-subnet") | .id')
  v INFO 1.6 "node pools use the AKS-managed VNet in $NRG"
fi
if [ -n "$SUBNETS" ]; then
  for sid in $SUBNETS; do
    SN=$(Z network vnet subnet show --ids "$sid" 2>/dev/null) || { v WARN 1.6 "can't read subnet $sid"; continue; }
    PFX=$(jq -r '.addressPrefix // .addressPrefixes[0]' <<<"$SN"); BITS=${PFX#*/}; TOTAL=$(( (1 << (32 - BITS)) - 5 ))
    USEDIP=$(jq '[.ipConfigurations[]?] | length' <<<"$SN"); FREE=$((TOTAL - USEDIP))
    if [ "$PLUG" = azure ] && [ "$MODE" != overlay ]; then
      # measured beats guessed: IPs actually held per node on this subnet (AKS: ~maxPods-1), else maxPods
      NN=$(jq --arg s "$sid" '[.agentPoolProfiles[] | select(.vnetSubnetId==$s) | .count] | add // 0' <<<"$CL")
      if [ "$NN" -gt 0 ] && [ "$USEDIP" -gt 0 ]; then PER=$(( (USEDIP + NN - 1) / NN )); HOW="Azure CNI: ~$PER IPs per node, measured on $NN node(s)"
      else PER=$MAXPODS; HOW="Azure CNI: ~$PER IPs per node (maxPods)"; fi
    else PER=1; HOW="$PLUG${MODE:+ $MODE}: 1 IP per node"; fi
    FIT=$((FREE / PER))
    if [ "$FIT" -eq 0 ]; then v FAIL 1.6 "subnet $(basename "$sid") ($PFX): ~$FREE free IPs fits 0 more nodes ($HOW)"
    elif [ "$FIT" -lt "${MIN_NODES_PER_SUBNET:-5}" ]; then v WARN 1.6 "subnet $(basename "$sid") ($PFX): ~$FREE free IPs fits ~$FIT more nodes ($HOW)"
    else v PASS 1.6 "subnet $(basename "$sid") ($PFX): ~$FREE free IPs fits ~$FIT more nodes ($HOW)"; fi
    NSG=$(jq -r '.networkSecurityGroup.id // empty' <<<"$SN")
    if [ -n "$NSG" ]; then
      DENYOUT=$(Z network nsg show --ids "$NSG" | jq -r '[.securityRules[] | select(.direction=="Outbound" and .access=="Deny" and (.destinationAddressPrefix=="Internet" or .destinationAddressPrefix=="*" or .destinationAddressPrefix=="0.0.0.0/0")) | "\(.name)(prio \(.priority))"] | join(",")')
      [ -n "$DENYOUT" ] && v WARN 1.6 "subnet NSG denies outbound to the internet: $DENYOUT; only allowed paths work (1.7 decides)"
      # inbound to our public Envoy LB passes this NSG too (AKS only manages its own NSG, never the customer's subnet NSG).
      # Evaluated like Azure: custom + default rules by priority, first match wins. Our LB IP doesn't exist yet, so rules
      # aimed at one specific IP are skipped; "*" / Internet destinations count.
      NJ=$(Z network nsg show --ids "$NSG")
      # AKS's own NSG (aks-agentpool-*-nsg in the node RG, on the managed VNet's subnet): AKS adds the allow rules for our
      # LoadBalancer Service when it's created, so "no allow rule yet" before deploy is normal (round 3 baseline, plain AKS)
      NODERG=$(jq -r '.nodeResourceGroup // "" | ascii_downcase' <<<"$CL")
      if [[ "$(basename "$NSG")" == aks-agentpool-*-nsg ]] && [ "$(echo "$NSG" | cut -d/ -f5 | tr '[:upper:]' '[:lower:]')" = "$NODERG" ]; then
        v PASS 1.6 "subnet NSG $(basename "$NSG") is AKS-managed: AKS opens 443 / 5432 on it when our LoadBalancer Service is created"
      else
      USRC=Internet; [ "${LB_SCHEME:-}" = internal ] && USRC=VirtualNetwork   # internal LB: users come from their VNet / peering / VPN
      for src in $USRC AzureLoadBalancer; do for p in 443 5432; do
        [ $src = AzureLoadBalancer ] && [ $p = 5432 ] && continue
        r=$(jq -r --argjson p $p --arg src $src '
          def pm: (. as $x|if $x=="*" then true elif ($x|test("-")) then (($x|split("-")|map(tonumber)) as $r|$p>=$r[0] and $p<=$r[1]) else ($x|tonumber)==$p end);
          def anyof(f): (f|map(select(.!=null and .!="")));
          [(.securityRules//[])[],(.defaultSecurityRules//[])[]]|map(select(.direction=="Inbound" and (.protocol=="*" or .protocol=="Tcp")))
          |map(select(anyof([.destinationPortRange]+(.destinationPortRanges//[]))|any(pm)))
          |map(select(anyof([.sourceAddressPrefix]+(.sourceAddressPrefixes//[]))|any(.=="*" or .==$src or ($src=="Internet" and .=="0.0.0.0/0"))))
          |map(select(anyof([.destinationAddressPrefix]+(.destinationAddressPrefixes//[]))|any(.=="*" or .=="Internet" or .=="0.0.0.0/0" or ($src=="VirtualNetwork" and .=="VirtualNetwork"))))
          |sort_by(.priority)|first|"\(.access) \(.name) \(.priority)"' <<<"$NJ")
        set -- ${r:-none}
        # Internet denied, but a higher-priority rule lets their own ranges in (corporate CIDRs / VPN): that's a choice, not a blocker
        LIM=""; [ "$1" = Deny ] && [ $src = Internet ] && LIM=$(jq -r --argjson p $p --argjson dp "$3" '
          def pm: (. as $x|if $x=="*" then true elif ($x|test("-")) then (($x|split("-")|map(tonumber)) as $r|$p>=$r[0] and $p<=$r[1]) else ($x|tonumber)==$p end);
          def anyof(f): (f|map(select(.!=null and .!="")));
          [(.securityRules//[])[]|select(.direction=="Inbound" and .access=="Allow" and .priority<$dp and (.protocol=="*" or .protocol=="Tcp"))
          |select(anyof([.destinationPortRange]+(.destinationPortRanges//[]))|any(pm))
          |select(anyof([.destinationAddressPrefix]+(.destinationAddressPrefixes//[]))|any(.=="*" or .=="Internet" or .=="0.0.0.0/0" or .=="VirtualNetwork"))
          |(anyof([.sourceAddressPrefix]+(.sourceAddressPrefixes//[]))|join(","))]|unique|join(",")' <<<"$NJ")
        if [ -n "$LIM" ]; then v WARN 1.6 "subnet NSG $(basename "$NSG") lets $p in only from $LIM (internet denied by rule $2): fine if all users / SQL clients are in those ranges"
        elif [ "$1" = Deny ] && [ $src = Internet ]; then v FAIL 1.6 "BLOCKER: subnet NSG $(basename "$NSG") drops inbound $p from the internet: rule $2 (priority $3) wins, so users / SQL clients can't reach our public Envoy LB (LB and Envoy look healthy). Allow TCP 443, 5432 from the users' ranges (Internet) to the LB. Ignore only if users connect privately through an internal LB and the NSG allows their ranges"
        elif [ "$1" = Deny ] && [ $src = VirtualNetwork ]; then v FAIL 1.6 "BLOCKER: subnet NSG $(basename "$NSG") drops inbound $p from VirtualNetwork: rule $2 (priority $3) wins, so users on their network / VPN can't reach our internal Envoy LB. Allow TCP 443, 5432 from the users' ranges"
        elif [ "$1" = Deny ]; then v FAIL 1.6 "BLOCKER: subnet NSG $(basename "$NSG") drops Azure Load Balancer health probes: rule $2 (priority $3) wins, so the LB marks every node down and nothing reaches Envoy. Allow source AzureLoadBalancer"
        elif [ "$1" = Allow ]; then v PASS 1.6 "subnet NSG $(basename "$NSG") lets $src reach port $p (rule $2)"
        else v INFO 1.6 "subnet NSG $(basename "$NSG"): no rule decides $src -> $p with an any-destination (rules for specific IPs only)"; fi
      done; done
      fi  # AKS-managed NSG
    fi
    RT=$(jq -r '.routeTable.id // empty' <<<"$SN")
    if [ -n "$RT" ]; then
      HOP=$(Z network route-table show --ids "$RT" | jq -r '[.routes[] | select(.addressPrefix=="0.0.0.0/0") | "\(.nextHopType) \(.nextHopIpAddress // "")"] | first // ""')
      case "$HOP" in
        VirtualAppliance*|VirtualNetworkGateway*)
          if [ "${LB_SCHEME:-}" = internal ]; then v INFO 1.6 "subnet $(basename "$sid") sends 0.0.0.0/0 to $HOP: fine for an internal LB (LB_SCHEME=internal); the firewall must allow our egress (1.7)"; continue; fi
          # replies from our nodes to internet users go out through the firewall instead of back through the public LB:
          # asymmetric routing, the firewall drops them (Azure: public LB + UDR 0.0.0.0/0 to an NVA)
          v FAIL 1.6 "BLOCKER: subnet $(basename "$sid") sends 0.0.0.0/0 to $HOP: replies to users of our public Envoy LB leave through that firewall, not the LB (asymmetric routing), so connections from the internet hang. Use an internal LB behind the firewall (DNAT on the firewall), or route the users' ranges back via Internet. Ignore only if users connect privately through an internal LB" ;;
        "") ;;
        *) v INFO 1.6 "subnet default route: $HOP (1.7 decides egress)" ;;
      esac
    fi
  done
fi
[ "${LB_SCHEME:-}" = internal ] && v INFO 1.6 "LB_SCHEME=internal: our Envoy LB will be internal (users reach it over VPN / ExpressRoute / peering, DNS in their private zone); no public IP needed" \
  || v INFO 1.6 "our Envoy LB is public on production (Standard LB + public IP); if policy forbids public IPs, rerun with LB_SCHEME=internal (1.8 lists Azure Policy assignments)"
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
[ "${KOK:-0}" = 1 ] && [ "${RK:-0}" = 1 ] && coredns_check 1.6 "$K" $(az_hosts)
case "$OUT" in
  loadBalancer|managedNATGateway|userAssignedNATGateway) v PASS 1.6 "outbound type $OUT" ;;
  userDefinedRouting) v WARN 1.6 "outbound type userDefinedRouting: traffic goes through their firewall/NVA; it must allow our endpoints (1.7)" ;;
  none|block) v WARN 1.6 "outbound type $OUT: no internet egress; needs private endpoints / proxy for everything we reach (1.7)" ;;
  *) v INFO 1.6 "outbound type $OUT" ;;
esac

hr "1.7 Egress"
v INFO 1.7 "run CLOUD=azure egress-test.sh $LOC (one short-lived pod) for DNS + HTTPS from inside the cluster"

hr "1.8 Cloud account"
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
lock_check 1.8 "$G" "$(jq -r .nodeResourceGroup <<<"$CL")" $( (jq -r '.agentPoolProfiles[].vnetSubnetId // empty' <<<"$CL"; [ "${KOK:-0}" = 1 ] && $K get aksnodeclass -o json 2>/dev/null | jq -r '.items[].spec.vnetSubnetID // empty') | sort -fu)
if [ "$KOK" = 1 ]; then
for x in customresourcedefinitions clusterroles clusterrolebindings namespaces validatingwebhookconfigurations mutatingwebhookconfigurations; do
  a=$($K auth can-i create "$x" 2>/dev/null); [ "$a" = yes ] || v FAIL 1.8 "deployer can't create $x"; done
v INFO 1.8 "kubectl can-i checked for CRDs, ClusterRoles, bindings, namespaces, webhooks"
fi  # KOK
[ "$KOK" = 1 ] || v INFO 1.8 "kubectl permission checks skipped (no cluster access)"
for p in Microsoft.ContainerService Microsoft.Compute Microsoft.Network Microsoft.Storage Microsoft.KeyVault Microsoft.ManagedIdentity; do
  st=$(az provider show --subscription "$SUB" -n "$p" --query registrationState -o tsv 2>/dev/null)
  [ "$st" = Registered ] || v FAIL 1.8 "resource provider $p is ${st:-unknown}: register it"
done
v INFO 1.8 "resource providers checked (ContainerService, Compute, Network, Storage, KeyVault, ManagedIdentity)"
# deployer roles: we create managed identities, role assignments (Workload Identity), storage, Key Vault, DNS records
ME=$(az ad signed-in-user show --query id -o tsv 2>/dev/null || az account show --query user.name -o tsv)
SCOPE_RG=$(az group show --subscription "$SUB" -n "$G" --query id -o tsv)
ROLES=$(az role assignment list --subscription "$SUB" --assignee "$ME" --all --include-inherited --include-groups --query "[?scope=='/subscriptions/$SUB' || scope=='$SCOPE_RG' || starts_with(scope, '/providers/Microsoft.Management/managementGroups/')].roleDefinitionName" -o tsv 2>/dev/null | sort -u | paste -sd, -)
has(){ tr ',' '\n' <<<"$ROLES" | grep -qxE "$1"; }   # exact role name (not "Storage Blob Data Owner" for Owner)
echo "deployer: $ME roles (subscription / RG): ${ROLES:-none}"
if has Owner; then v PASS 1.8 "deployer is Owner (can create resources and role assignments)"
elif has Contributor && has 'User Access Administrator|Role Based Access Control Administrator'; then v PASS 1.8 "deployer has Contributor + role-assignment rights"
elif has Contributor; then v FAIL 1.8 "deployer is Contributor but can't create role assignments (needs User Access Administrator / RBAC Administrator): our Workload Identity role assignments will fail"
elif [ -n "$ROLES" ] && ! has 'Reader|.*Data (Reader|Contributor|Owner)|Network Contributor|Storage Account Contributor|Virtual Machine Contributor|Azure Kubernetes Service .*'; then v WARN 1.8 "deployer has custom role(s) at subscription / RG / management group: $ROLES; check they cover create resources + role assignments"
else v FAIL 1.8 "deployer roles at subscription / RG / management group: ${ROLES:-none}: needs Owner, or Contributor + User Access Administrator"; fi
# Azure Policy (readable, unlike AWS SCPs): list assignments that apply to this RG; denies show up at deploy time
# Azure Policy: find DENY policies that hit what AKS / our Karpenter / our Envoy Service create. Scopes: the cluster RG and
# the node resource group (MC_..., where VMs, disks, NICs and the LB public IP land), with everything inherited from above.
NRGID=$(az group show --subscription "$SUB" -n "$(jq -r .nodeResourceGroup <<<"$CL")" --query id -o tsv 2>/dev/null)
PREAD=1; PAJ=$(for sc in "$SCOPE_RG" $NRGID; do az policy assignment list --subscription "$SUB" --scope "$sc" --disable-scope-strict-match -o json 2>/dev/null || echo '"ERR"'; done)
grep -q '"ERR"' <<<"$PAJ" && PREAD=0
PAJ=$(jq -s '[.[]|arrays] | add // [] | unique_by(.id) | map(select((.enforcementMode // "Default")=="Default"))' <<<"$PAJ")
UNRD=$(mktemp); trap 'rm -f "$UNRD"' EXIT   # definitions we could not read (no Microsoft.Authorization/policyDefinitions/read)
arm(){ az rest --method get --url "https://management.azure.com$1?api-version=2023-04-01" 2>/dev/null || { echo x >>"$UNRD"; return 1; }; }
# effect of a definition: literal, or "[parameters('x')]" looked up in the values given, then the definition's default
eff(){ jq -r --argjson vals "$2" '.properties as $p | ($p.policyRule.then.effect // "") as $e
  | if ($e|test("^\\[parameters\\(")) then ($e|capture("parameters\\(.(?<n>[^\u0027]+).\\)").n) as $n | ($vals[$n].value // $p.parameters[$n].defaultValue // "?") else $e end' <<<"$1"; }
kind(){ jq -r --argjson vals "${2:-null}" '((.properties.policyRule.if | tostring) + ($vals | tostring) + ((.properties.parameters // {}) | map_values(.defaultValue) | tostring)) | ascii_downcase
  | if test("diskencryptionset|encryption.type|customerkey") then "disk encryption"
    elif test("publicnetworkaccess|networkacls.defaultaction") and test("storageaccounts") then "storage public access"
    elif test("publicipaddresses") then "public IPs"
    elif test("tags\\[|tags\\.|\\[\u0027tags") then "required tags"
    elif test("sku.name|vmsize|virtualmachines/sku") then "VM sizes"
    elif test("\"field\":\"location\"") then "locations"
    elif test("\"field\":\"type\"") then "resource types"
    else "other" end' <<<"$1"; }
DENIES=""
NPA=$(jq length <<<"$PAJ")
i=-1; while [ $((i+=1)) -lt "$NPA" ]; do
  A1=$(jq -c ".[$i]" <<<"$PAJ"); AN=$(jq -r '.displayName // .name' <<<"$A1"); PD=$(jq -r .policyDefinitionId <<<"$A1"); AP=$(jq -c '.parameters // {}' <<<"$A1")
  if grep -q policySetDefinitions <<<"$PD"; then
    SETJ=$(arm "$PD"); [ -z "$SETJ" ] && continue
    # resolve set-level parameter values (assignment, else set default)
    SV=$(jq -c --argjson ap "$AP" '.properties.parameters // {} | with_entries(.value = {value: ($ap[.key].value // .value.defaultValue)})' <<<"$SETJ")
    NM=$(jq '.properties.policyDefinitions | length' <<<"$SETJ")
    j=-1; while [ $((j+=1)) -lt "${NM:-0}" ]; do
      M=$(jq -c ".properties.policyDefinitions[$j]" <<<"$SETJ")
      # member parameter values, with "[parameters('setParam')]" resolved against the set values
      MV=$(jq -c --argjson sv "$SV" '.parameters // {} | with_entries(.value = {value: (.value.value | if (type=="string" and test("^\\[parameters\\(")) then (capture("parameters\\(.(?<n>[^\u0027]+).\\)").n as $n | $sv[$n].value) else . end)})' <<<"$M")
      QE=$(jq -r '[.[] | .value | strings | ascii_downcase] | map(select(.=="deny")) | length' <<<"$MV")
      ME=$(jq -r '.effect.value // empty' <<<"$MV" | tr 'A-Z' 'a-z')
      # cheap skip: an effect parameter that resolves to something other than deny
      [ -n "$ME" ] && [ "$ME" != deny ] && continue
      DJ=$(arm "$(jq -r .policyDefinitionId <<<"$M")"); [ -z "$DJ" ] && continue
      E=$(eff "$DJ" "$MV" | tr 'A-Z' 'a-z'); [ "$E" = deny ] || continue
      TG=$(jq -r '.tagName.value // empty' <<<"$MV")
      PV=$MV; DENIES="$DENIES$(kind "$DJ" "$MV")|$AN / $(jq -r .properties.displayName <<<"$DJ")${TG:+, tag $TG}|$(jq -r --argjson d "$(jq -c '.properties.parameters // {}' <<<"$DJ")" '(([.[]?.value|arrays|.[]|strings|select(test("^Standard_";"i"))]) as $v | if ($v|length)>0 then $v else [$d[]?.defaultValue|arrays|.[]|strings|select(test("^Standard_";"i"))] end)|join(",")' <<<"$PV")\n"
    done
  else
    DJ=$(arm "$PD"); [ -z "$DJ" ] && continue
    E=$(eff "$DJ" "$AP" | tr 'A-Z' 'a-z'); [ "$E" = deny ] || continue
    TG=$(jq -r '.tagName.value // empty' <<<"$AP")
    PV=$AP; DENIES="$DENIES$(kind "$DJ" "$AP")|$AN${TG:+, tag $TG}|$(jq -r --argjson d "$(jq -c '.properties.parameters // {}' <<<"$DJ")" '(([.[]?.value|arrays|.[]|strings|select(test("^Standard_";"i"))]) as $v | if ($v|length)>0 then $v else [$d[]?.defaultValue|arrays|.[]|strings|select(test("^Standard_";"i"))] end)|join(",")' <<<"$PV")\n"
  fi
done
DENIES=$(printf "%b" "$DENIES" | sort -u)
UN=$(wc -l <"$UNRD" | tr -d ' ')
if [ "$PREAD" = 0 ]; then v WARN 1.8 "could not list Azure Policy assignments (needs Microsoft.Authorization/policyAssignments/read): policy denies not checked"
elif [ "$NPA" -eq 0 ]; then v PASS 1.8 "no enforced Azure Policy assignments on the cluster or node resource group"
elif [ -z "$DENIES" ] && [ "$UN" -gt 0 ]; then v WARN 1.8 "$NPA enforced Azure Policy assignment(s); $UN policy definition(s) could not be read, so their effect is unknown (needs policyDefinitions / policySetDefinitions read)"
elif [ -z "$DENIES" ]; then v PASS 1.8 "$NPA enforced Azure Policy assignment(s), none with a deny effect"
else
  while IFS='|' read -r k n sk; do case "$k" in
    "public IPs") [ "${LB_SCHEME:-}" = internal ] && { v INFO 1.8 "Azure Policy denies public IPs ($n): fine, LB_SCHEME=internal (no public IP)"; continue; }; v FAIL 1.8 "BLOCKER: Azure Policy denies public IPs ($n): our Envoy LB Service gets no IP, so users can't reach the workspace. Exempt the node resource group, or use an internal LB (ignore only if users connect privately)";;
    "required tags") v FAIL 1.8 "BLOCKER: Azure Policy requires tags ($n): VMs, disks and NICs our Karpenter / AKS create don't carry the customer's tags, so node launches are denied (no engine nodes). Add the tag to our AKSNodeClass spec.tags (ours today: ManagedBy, Name, app, environment, namespace, tenant, type, created_by) and the AKS node pools, use a modify (inherit tag) policy instead, or exempt the node resource group";;
    "disk encryption") v FAIL 1.8 "BLOCKER: Azure Policy requires customer-managed-key disk encryption ($n): every node VM / disk we create must reference their disk encryption set. Our AKSNodeClass and node pools set none today, so node launches are denied (no engine nodes). Create the AKS cluster with their DES (diskEncryptionSetID) and confirm our Karpenter inherits it, or exempt the node resource group";;
    "storage public access") v FAIL 1.8 "BLOCKER: Azure Policy denies storage accounts with public network access ($n): our metadata storage account is created with public access + firewall rules today, so creation (or later updates) is denied. Agree a private-endpoint storage design (see AB6: private DNS link) or an exemption for our resource group";;
    "VM sizes") if [ -n "$sk" ]; then MISS=$(for t in $PINNED; do tr ',' '\n' <<<"$sk" | grep -qix "$t" || echo "$t"; done | paste -sd' ' -)
        if [ -n "$MISS" ]; then v FAIL 1.8 "BLOCKER: Azure Policy allows only listed VM sizes ($n) and leaves out what our releases pin: $MISS. Karpenter can't create engine / metadata VMs (RequestDisallowedByPolicy), so clusters never start. Add them to the allowed list, or exempt the node resource group"
        else v PASS 1.8 "Azure Policy allowed VM sizes ($n) include our pinned sizes ($PINNED)"; fi
      else v WARN 1.8 "Azure Policy restricts VM sizes ($n), allowed list not readable: check $PINNED are allowed"; fi;;
    "locations"|"resource types") v WARN 1.8 "Azure Policy restricts $k ($n): check our VM sizes ($PINNED), location $LOC, and resource types (VMs, disks, NICs, LB, public IP, managed identities, storage) are allowed";;
    *) case "$n" in *"Multi Factor Authentication"*|*"MFA"*) v INFO 1.8 "Azure Policy $n: applies to people signing in without MFA, not to service principals / managed identities (our Karpenter, AKS, deploy pipeline); install as an MFA-signed-in user or a service principal";;
         *) v WARN 1.8 "Azure Policy deny assignment: $n: check it doesn't hit what we create";; esac;;
  esac; done <<<"$DENIES"
fi

# our images come from e6labs.azurecr.io: the cluster's kubelet identity needs AcrPull there (production: aks_acr_pull, granted on e6data's ACR)
KUBID=$(jq -r '.identityProfile.kubeletidentity.objectId // empty' <<<"$CL")
if [ -n "$KUBID" ]; then
  ACR=$(for s2 in $SUB $(az account list --query "[?state=='Enabled'].id" -o tsv 2>/dev/null | grep -v "$SUB" | head -15); do az role assignment list --assignee "$KUBID" --all --subscription "$s2" --query "[?roleDefinitionName=='AcrPull' && contains(scope,'e6labs')].scope" -o tsv 2>/dev/null; done | head -1)
  [ -n "$ACR" ] && v PASS 1.8 "kubelet identity has AcrPull on e6labs" || v INFO 1.8 "kubelet identity $KUBID: no AcrPull on e6labs.azurecr.io visible from your subscriptions (e6data's registry is in e6data's subscription; e6data grants it at onboarding: e6data must grant it on our ACR, or images must be mirrored into their registry"
fi

# RESULTS_FILE=<path>: also write every verdict as VERDICT|row|message (for CI, or to send to e6data)
[ -n "${RESULTS_FILE:-}" ] && printf "%s\n" "${SUM[@]}" >"$RESULTS_FILE"
hr "SUMMARY"
printf '%s\n' "${SUM[@]}" | awk -F'|' '{printf "%-5s %-4s %s\n",$1,$2,$3}'
printf '\nPASS=%s WARN=%s FAIL=%s INFO=%s\n' \
  "$(printf '%s\n' "${SUM[@]}" | grep -c '^PASS')" "$(printf '%s\n' "${SUM[@]}" | grep -c '^WARN')" \
  "$(printf '%s\n' "${SUM[@]}" | grep -c '^FAIL')" "$(printf '%s\n' "${SUM[@]}" | grep -c '^INFO')"
# exit code for pipelines: 1 = at least one FAIL (not ready), 0 = no FAIL (WARNs still need a look)
printf '%s\n' "${SUM[@]}" | grep -q '^FAIL' && exit 1
exit 0
