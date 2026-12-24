#!/usr/bin/env bash
# Preflight Part 1 (before deployment), AWS EKS.
# Read-only: describe / list / get / can-i / server-side dry run (nothing saved).
# The egress test (egress-test.sh) is separate: it starts one short-lived pod.
# Expected values come from our serverless setup (e6data's install).
# Usage: part1-aws.sh <cluster> <region>     (AWS creds + KUBECONFIG already set)
set -u
C=${1:?cluster}; R=${2:?region}; DIR=$(cd "$(dirname "$0")" && pwd)
A="aws --region $R --output json"
K="kubectl"
SUM=()
hr(){ printf '\n===== %s =====\n' "$1"; }
v(){ printf '[%s] %s: %s\n' "$1" "$2" "$3"; SUM+=("$1|$2|$3"); }   # verdict line

# What e6data needs (serverless defaults, e6data's install)
FAM="t4g c7g c6g c7gd c6gd c8g r8g r8gd m7g m8g m6g r7g r7gd r6g r6gd i8g"   # required arm64 Graviton families (serverless NODEPOOL_INSTANCE_FAMILIES)
MIN_VCPU=${MIN_VCPU:-1000}   # On-Demand Standard vCPU quota e6data recommends (engine clusters scale out)
FAIL_VCPU=${FAIL_VCPU:-200}   # below this nothing useful runs
MAIN_FAM="r7gd r8gd r7g i8g t4g c7g"   # the families e6data uses most
OUR_TAINTS="workspace-name e6data-node-type"
PINNED=${PINNED_TYPES:-r8gd.16xlarge r8gd.4xlarge r8g.2xlarge}   # instance types recent AWS releases pin (executor, planner, queue)

# does a controller's service account have its own IAM role? (else it falls back to the node role -> AccessDenied)
iam_role(){ # ns deploy
  local sa pia irsa; sa=$($K -n "$1" get deploy "$2" -o jsonpath='{.spec.template.spec.serviceAccountName}' 2>/dev/null)
  [ -z "$sa" ] && return 2
  pia=$($A eks list-pod-identity-associations --cluster-name "$C" --namespace "$1" --service-account "$sa" --query 'associations[0].associationId' --output text 2>/dev/null | grep -v None)
  irsa=$($K -n "$1" get sa "$sa" -o jsonpath='{.metadata.annotations.eks\.amazonaws\.com/role-arn}' 2>/dev/null)
  echo "${irsa:-${pia:+pod-identity:$pia}}"; [ -n "$irsa$pia" ]
}

if ! CL=$($A eks describe-cluster --name "$C" --query cluster 2>&1) || ! jq -e .name <<<"$CL" >/dev/null 2>&1; then
  echo "[FAIL] 1.1: can't describe EKS cluster $C in $R: $(echo "$CL" | head -1 | cut -c1-200)"; exit 1; fi

hr "1.1 Cluster basics"
VER=$(jq -r .version <<<"$CL")
VS=$($A eks describe-cluster-versions --cluster-versions "$VER" --query 'clusterVersions[0].[versionStatus,endOfStandardSupportDate]' --output text 2>/dev/null)
echo "version $VER  support: $VS  platform: $(jq -r .platformVersion <<<"$CL")"
case "${VS%%[[:space:]]*}" in
  STANDARD_SUPPORT) v PASS 1.1 "Kubernetes $VER in standard support" ;;
  EXTENDED_SUPPORT) v WARN 1.1 "Kubernetes $VER is in EXTENDED support (extra AWS cost, upgrade soon)" ;;
  "") v WARN 1.1 "Kubernetes $VER: could not read support status (old AWS CLI, or no eks:DescribeClusterVersions)" ;;
  *) v WARN 1.1 "Kubernetes $VER support status: $VS (version checks are not blockers yet)" ;;
esac
echo "endpoint public=$(jq -r .resourcesVpcConfig.endpointPublicAccess <<<"$CL") private=$(jq -r .resourcesVpcConfig.endpointPrivateAccess <<<"$CL") publicCidrs=$(jq -c .resourcesVpcConfig.publicAccessCidrs <<<"$CL") auth=$(jq -r .accessConfig.authenticationMode <<<"$CL")"
# kubeconfig must point at THIS cluster: a wrong context makes every Kubernetes check read another cluster
KSRV=$($K config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null); EP=$(jq -r .endpoint <<<"$CL")
if [ -z "${KUBE_SERVER_OK:-}" ] && [ "$(tr A-Z a-z <<<"${KSRV%/}")" != "$(tr A-Z a-z <<<"${EP%/}")" ]; then
  v FAIL 1.1 "kubeconfig points at ${KSRV:-nothing}, not $C ($EP): every Kubernetes check would read the wrong cluster. Run: aws eks update-kubeconfig --name $C --region $R (tunnel / proxy on purpose? set KUBE_SERVER_OK=1)"; exit 1; fi
KERR=$($K --request-timeout=10s get --raw /version 2>&1 >/dev/null) && KERR=""   # judge by exit code: plugin warnings on stderr are not failures
if [ -n "$KERR" ] && ! grep -qiE 'unauthorized|forbidden|must be logged in' <<<"$KERR"; then
  KOK=0; PUB=$(jq -r .resourcesVpcConfig.endpointPublicAccess <<<"$CL"); CIDRS=$(jq -r '.resourcesVpcConfig.publicAccessCidrs|join(",")' <<<"$CL")
  if [ "$PUB" = false ]; then WHY="endpoint is private only: run preflight/install from inside the VPC (bastion, VPN, in-VPC CI runner)"
  elif [ "$CIDRS" != "0.0.0.0/0" ]; then WHY="public endpoint only allows $CIDRS: add this machine's IP or run from inside"
  else WHY="$(echo "$KERR" | head -1 | cut -c1-150)"; fi
  v FAIL 1.1 "API not reachable from here: $WHY. Kubernetes checks skipped"
elif grep -qiE 'unauthorized|must be logged in' <<<"$KERR"; then KOK=0; v FAIL 1.1 "API reachable, but $(aws sts get-caller-identity --query Arn --output text) is not authorized in the cluster (no EKS access entry / aws-auth mapping): Kubernetes checks skipped"
elif [ "$($K auth can-i list nodes 2>/dev/null)" != yes ]; then KOK=1; v WARN 1.1 "API reachable, but this identity can't list nodes: Kubernetes checks will be incomplete"
else KOK=1; v PASS 1.1 "API reachable and authorized"; fi
NODES_OK=0; [ "$KOK" = 1 ] && [ "$($K auth can-i list nodes 2>/dev/null)" = yes ] && NODES_OK=1
# cluster-wide read: without it "not found" means "can't see", not "missing" (scoped installers, namespace-only access)
RK=0; [ "$KOK" = 1 ] && [ "$($K auth can-i list deployments --all-namespaces 2>/dev/null)" = yes ] && [ "$($K auth can-i list daemonsets --all-namespaces 2>/dev/null)" = yes ] && RK=1
[ "$KOK" = 1 ] && [ "$RK" != 1 ] && v WARN 1.1 "this identity can't list Deployments / DaemonSets cluster-wide: add-on and identity-agent checks (1.3, 1.4) are skipped instead of reported missing. Rerun as the identity that will install, with cluster-wide read"
[ "$(jq -r .accessConfig.authenticationMode <<<"$CL")" = CONFIG_MAP ] && v WARN 1.1 "auth mode CONFIG_MAP only: access entries not available"
if [ "$KOK" = 1 ]; then
$K get nodes -o custom-columns='NAME:.metadata.name,TYPE:.metadata.labels.node\.kubernetes\.io/instance-type,ARCH:.status.nodeInfo.architecture,ZONE:.metadata.labels.topology\.kubernetes\.io/zone,CPU:.status.allocatable.cpu,MEM:.status.allocatable.memory'
# room on nodes we can schedule on (no taints we don't tolerate)
UNTAINTED=$($K get nodes -o json | jq '[.items[] | select(((.spec.taints // []) | map(select((.effect=="NoSchedule" or .effect=="NoExecute") and (.key|startswith("node.kubernetes.io/")|not))) | length)==0)] | length')
# NotReady nodes first: every other symptom (taints, DEGRADED add-ons, Pending pods) follows from it
NOTREADY=$([ "$NODES_OK" = 1 ] && $K get nodes -o json | jq -r '.items[] | select(any(.status.conditions[]; .type=="Ready" and .status!="True")) | "\(.metadata.name|split(".")[0]): \([.status.conditions[] | select(.type=="Ready") | .message][0] | .[0:110])"' | paste -sd';' -)
OSES=$([ "$NODES_OK" = 1 ] && $K get nodes -o json | jq -r '[.items[].status.nodeInfo.osImage | select(. != null and . != "") | split(" (")[0]] | unique | join(", ")')
[ -n "$OSES" ] && v INFO 1.1 "node OS: $OSES"
# Windows nodes: our e6-operator (base install) has no kubernetes.io/os selector, only a preferred affinity, so a replica can
# be scheduled on an untainted Windows node and never start (Linux image). A NoSchedule taint on the Windows pool keeps us off.
WINJ=$($K get nodes -l kubernetes.io/os=windows -o json 2>/dev/null)
WIN_ALL=$(jq -r '[.items[].metadata.name] | join(",")' <<<"${WINJ:-{\"items\":[]\}}")
WIN_OPEN=$(jq -r '[.items[] | select([(.spec.taints // [])[] | select(.effect=="NoSchedule" or .effect=="NoExecute")] | length == 0) | .metadata.name] | join(",")' <<<"${WINJ:-{\"items\":[]\}}")
if [ -n "$WIN_OPEN" ]; then v WARN 1.1 "Windows nodes without a NoSchedule taint ($WIN_OPEN): our e6-operator has no Linux node selector, so a replica can land there and never start. Taint the Windows pool (e.g. os=windows:NoSchedule) or add nodeSelector kubernetes.io/os=linux to our operator values"
elif [ -n "$WIN_ALL" ]; then v PASS 1.1 "Windows nodes ($WIN_ALL) are tainted NoSchedule: our pods stay on Linux nodes"; fi
grep -q Bottlerocket <<<"$OSES" && v WARN 1.1 "Bottlerocket nodes (read-only root): keep NamespaceConfig/QueryService nvme=false (default, emptyDir scratch). nvme=true uses hostPath /app/tmp, which fails with 'mkdir /app: read-only file system'"
[ -n "$NOTREADY" ] && v FAIL 1.1 "nodes NotReady (fix this first, most other failures follow from it): $NOTREADY"
if [ "$NODES_OK" != 1 ]; then v INFO 1.1 "node checks skipped (this identity can't list nodes)"
elif [ "$UNTAINTED" -gt 0 ]; then v PASS 1.1 "$UNTAINTED node(s) without blocking taints for add-ons"
else
  TAINTS=$($K get nodes -o json | jq -r '[.items[].spec.taints[]? | select((.effect=="NoSchedule" or .effect=="NoExecute") and (.key|startswith("node.kubernetes.io/")|not)) | "\(.key)=\(.value // ""):\(.effect)"] | unique | join(", ")')
  if $K get deploy -A -o name | grep -qE 'karpenter|cluster-autoscaler'; then
    v WARN 1.1 "every node is tainted ($TAINTS): our add-ons stay Pending until their autoscaler adds a node they tolerate"
  else v FAIL 1.1 "every node is tainted ($TAINTS) and there is no autoscaler: our operator and add-ons have nowhere to run (add an untainted node group, or tolerate $TAINTS)"; fi
fi

fi  # KOK
hr "1.2 Node provisioning"
# Fargate profiles that match our namespaces: those pods go to Fargate (no hostPath, no DaemonSets, no instance pins)
OURNS=${E6_NAMESPACES:-e6operator cert-manager keda ${DRYRUN_NS:-default}}; FPN=0; FPHIT=0
for fp in $($A eks list-fargate-profiles --cluster-name "$C" --query 'fargateProfileNames[]' --output text 2>/dev/null); do
  FPJ=$($A eks describe-fargate-profile --cluster-name "$C" --fargate-profile-name "$fp" --query fargateProfile)
  [ "$(jq -r .status <<<"$FPJ")" = ACTIVE ] || continue; FPN=$((FPN+1))
  while IFS='|' read -r pat labels; do
    for ns in $OURNS; do
      [[ "$ns" == $pat ]] || continue; FPHIT=1
      if [ -z "$labels" ]; then v FAIL 1.2 "BLOCKER: Fargate profile $fp selects namespace $pat (matches our namespace $ns) for every pod: our pods there run on Fargate, which has no hostPath, DaemonSets or our instance types, so they are rejected or never get our nodes. Exclude $ns from the profile, or install into a namespace no profile matches"
      else v WARN 1.2 "Fargate profile $fp selects namespace $pat (matches our namespace $ns) for pods labelled $labels: our pods with those labels would go to Fargate"; fi
    done
  done < <(jq -r '.selectors[] | "\(.namespace)|\((.labels // {}) | to_entries | map("\(.key)=\(.value)") | join(","))"' <<<"$FPJ")
done
[ "$FPN" -gt 0 ] && [ "$FPHIT" = 0 ] && v PASS 1.2 "$FPN Fargate profile(s), none match our namespaces ($OURNS)"
if [ "$KOK" = 1 ]; then
PROV=$($K get deploy -A -o json | jq -r '.items[] | select(.metadata.name|test("karpenter|cluster-autoscaler")) | "\(.metadata.namespace)/\(.metadata.name) \(.spec.template.spec.containers[0].image|split("/")|last) ready=\(.status.readyReplicas // 0)/\(.spec.replicas)"')
AUTO=$(jq -r '.computeConfig.enabled // false' <<<"$CL")
if [ "$AUTO" = true ]; then
  v FAIL 1.2 "EKS Auto Mode is on: AWS runs Karpenter and owns the karpenter.sh CRDs. Our base install's Karpenter step (CRDs with --force-conflicts + our controller) would overwrite them: skip it"
  $K get crd ec2nodeclasses.karpenter.k8s.aws >/dev/null 2>&1 || v FAIL 1.2 "Auto Mode has no EC2NodeClass: our workspace NodePool template (nodeClassRef karpenter.k8s.aws/EC2NodeClass) can't launch nodes; it must point at eks.amazonaws.com/NodeClass (not proven to work yet)"
  AMARCH=$($K get nodepools.karpenter.sh -o json 2>/dev/null | jq -r '[.items[].spec.template.spec.requirements[]? | select(.key=="kubernetes.io/arch") | .values[]] | unique | join(",")')
  echo "$AMARCH" | grep -q arm64 || v WARN 1.2 "Auto Mode NodePools allow arch [${AMARCH:-any}] only: our arm64 pods need an arm64 NodePool"
elif [ -n "$PROV" ]; then echo "$PROV"; v PASS 1.2 "node autoscaler found: $(echo "$PROV" | awk '{print $1, $2}' | paste -sd ';' -)"
else v INFO 1.2 "nothing here creates engine nodes yet (no Karpenter, Cluster Autoscaler or Auto Mode): the install adds Karpenter 1.8.1; checking what it needs below"; fi
# their own Karpenter: version, what our install would do to it, can it launch nodes, will our NodePool fit
OUR_KP=1.8.1   # serverless KARPENTER_VERSION (e6data's install); our build = Dolphin
# the Karpenter our install steps (docs) install: the public chart, version $OUR_KP, as kube-system/karpenter
DOC_KP_IMG=public.ecr.aws/karpenter/controller
KPD=$(echo "$PROV" | awk '{print $1}' | grep -E '/karpenter[a-z0-9-]*$' | head -1)
if [ -n "$KPD" ]; then
  KPIMG=$($K -n "${KPD%%/*}" get deploy "${KPD#*/}" -o jsonpath='{.spec.template.spec.containers[0].image}')
  KPVER=$(echo "$KPIMG" | sed -E 's/@.*//; s/.*://'); KPREL=$($K -n "${KPD%%/*}" get deploy "${KPD#*/}" -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}')
  if echo "$KPIMG" | grep -q dolphin; then v INFO 1.2 "Karpenter in $KPD ($KPVER) comes from an earlier e6data install"
  else
    if [ "$KPD" = kube-system/karpenter ] && [ "${KPIMG%%[:@]*}" = "$DOC_KP_IMG" ] && [ "${KPVER#v}" = "$OUR_KP" ]; then
      KPDOC=1; KPN=Karpenter   # same source, version and place as our install steps: not a conflict
      v PASS 1.2 "Karpenter $KPVER ($KPD) is the one our install steps install. If it was here before e6data, skip the Karpenter step and reuse it"
    else
      KPN="their Karpenter"
      [ "${KPVER#v}" = "$OUR_KP" ] && v INFO 1.2 "their Karpenter $KPVER ($KPD, release ${KPREL:-none}) = our version" || v WARN 1.2 "their Karpenter $KPVER ($KPD, release ${KPREL:-none}); ours is v$OUR_KP"
      v FAIL 1.2 "our base install would overwrite their Karpenter CRDs with v$OUR_KP (kubectl --server-side --force-conflicts, no error) and then fail on Helm ownership of the Karpenter ClusterRoles, leaving their Karpenter on our CRDs. Skip our Karpenter step and reuse theirs (external node provisioning), or agree to replace theirs"
    fi
    KR=$(iam_role "${KPD%%/*}" "${KPD#*/}") && v PASS 1.2 "$KPN has an IAM role ($KR)" || v FAIL 1.2 "$KPN has no IAM role: it can't launch nodes (for us or them)"
    NPS=$($K get nodepools.karpenter.sh -o json 2>/dev/null | jq -r --arg fam "$FAM" '($fam|split(" ")) as $need | .items[] | ([.spec.template.spec.requirements[]? | select(.key=="karpenter.k8s.aws/instance-family" and .operator=="In") | .values[]]) as $f | "\(.metadata.name) arch=\([.spec.template.spec.requirements[]? | select(.key=="kubernetes.io/arch") | .values[]] | join(",") | if .=="" then "any" else . end) families=\(if ($f|length)==0 then "any" else ($f|join(",")) + (($need - $f) as $m | if ($m|length)>0 then " (missing ours: \($m|join(",")))" else "" end) end)"' | paste -sd';' -)
    v INFO 1.2 "their NodePools: ${NPS:-none}"
    NPOUT=$($K apply --dry-run=server -f "$DIR/dryrun-karpenter-nodeclass.yaml" -f "$DIR/dryrun-karpenter-nodepool.yaml" 2>&1)
    grep -qiE 'error|invalid|unknown field' <<<"$NPOUT" && v FAIL 1.2 "$KPN CRDs reject our NodePool/EC2NodeClass: $(echo "$NPOUT" | grep -iE 'error|invalid' | head -1 | cut -c1-200)" || v PASS 1.2 "$KPN CRDs accept our NodePool/EC2NodeClass (dry run)"
  fi
fi
# Cluster Autoscaler: it can only grow existing node groups, so they must fit our pods
CAD=$(echo "$PROV" | awk '{print $1}' | grep 'cluster-autoscaler' | head -1)
if [ -n "$CAD" ]; then
  CR=$(iam_role "${CAD%%/*}" "${CAD#*/}") && v PASS 1.2 "Cluster Autoscaler has an IAM role ($CR)" || v FAIL 1.2 "Cluster Autoscaler has no IAM role: it can't change node group sizes"
  NGJ=$(for ng in $($A eks list-nodegroups --cluster-name "$C" --query nodegroups --output text); do $A eks describe-nodegroup --cluster-name "$C" --nodegroup-name "$ng" --query nodegroup; done | jq -s .)
  echo "$NGJ" | jq -r '.[] | "  node group \(.nodegroupName): \(.amiType) \(.capacityType) types=\(.instanceTypes|join(",")) max=\(.scalingConfig.maxSize) labels=\(.labels|keys|join(",")) taints=\([.taints[]?.key]|join(","))"'
  ARMNG=$(echo "$NGJ" | jq -r '[.[] | select(.amiType|test("ARM"))] | length')
  [ "$ARMNG" -gt 0 ] || v FAIL 1.2 "Cluster Autoscaler: no arm64 node group; it can only grow existing groups and we run on arm64 Graviton"
  for t in $PINNED; do
    # a group that offers the type only helps if it can still grow: room = maxSize - desiredSize (round 3, AWS-36)
    ROOM=$(echo "$NGJ" | jq -r --arg t "$t" '[.[] | select((.amiType|test("ARM")) and (.instanceTypes|index($t))) | "\(.nodegroupName)=\(.scalingConfig.maxSize - .scalingConfig.desiredSize)/\(.scalingConfig.maxSize)"] | join(" ")')
    if [ -z "$ROOM" ]; then v FAIL 1.2 "Cluster Autoscaler: no arm64 node group offers $t (our release pins it): those pods stay Pending"
    elif echo "$ROOM" | tr ' ' '\n' | grep -qvE '=0/'; then v PASS 1.2 "Cluster Autoscaler: a node group offers $t with room to grow (free/max: $ROOM)"
    else v FAIL 1.2 "Cluster Autoscaler: the node group(s) offering $t are at their max size (free/max: $ROOM): Cluster Autoscaler can't add a node, so new $t pods stay Pending. Raise maxSize"; fi
  done
  echo "$NGJ" | jq -e 'any(.[]; .labels["karpenter.sh/capacity-type"])' >/dev/null \
    || v FAIL 1.2 "Cluster Autoscaler: our releases require node label karpenter.sh/capacity-type (on-demand); no node group sets it, so pinned pods stay Pending even on the right type (we found no code that drops this pin in external mode)"
fi
ARM=$($K get nodes -l kubernetes.io/arch=arm64 --no-headers 2>/dev/null | wc -l | tr -d ' ')

fi  # KOK
# who brings up nodes decides which requirements are ours
if [ "${AUTO:-false}" = true ]; then WHO=auto; elif echo "${PROV:-}" | grep -q karpenter; then WHO=theirs; elif echo "${PROV:-}" | grep -q cluster-autoscaler; then WHO=ca; elif [ "${KOK:-0}" = 1 ]; then WHO=ours; else WHO=unknown; fi
VPC=$(jq -r .resourcesVpcConfig.vpcId <<<"$CL")
if [ "$WHO" = ours ] || [ "$WHO" = unknown ]; then
  NEED=$([ "$WHO" = unknown ] && echo " (if our Karpenter is used)")
  # our EC2NodeClass: subnetSelectorTerms karpenter.sh/discovery=<cluster>, securityGroupSelectorTerms aws:eks:cluster-name=<cluster> (e6data's install)
  DSUB=$($A ec2 describe-subnets --filters "Name=vpc-id,Values=$VPC" "Name=tag:karpenter.sh/discovery,Values=$C" --query 'length(Subnets)' --output text)
  [ "${DSUB:-0}" -gt 0 ] && v PASS 1.2 "$DSUB subnet(s) tagged karpenter.sh/discovery=$C (where our Karpenter puts nodes)" || v FAIL 1.2 "no subnet tagged karpenter.sh/discovery=$C$NEED: our EC2NodeClass selects node subnets by this tag; tag the private node subnets"
  DSG=$($A ec2 describe-security-groups --filters "Name=vpc-id,Values=$VPC" "Name=tag:aws:eks:cluster-name,Values=$C" --query 'SecurityGroups[].GroupId' --output text | tr '\t' ' ')
  [ -n "$DSG" ] && v PASS 1.2 "security group tagged aws:eks:cluster-name=$C ($DSG): our Karpenter nodes get it" || v FAIL 1.2 "no security group tagged aws:eks:cluster-name=$C$NEED: our EC2NodeClass selects node security groups by this tag (EKS's cluster security group normally has it)"
fi
# always-on node group without taints: Karpenter / LB controller / CoreDNS can't run on Karpenter nodes
NGS=$($A eks list-nodegroups --cluster-name "$C" --query nodegroups --output text)
OKNG=""; for ng in $NGS; do t=$($A eks describe-nodegroup --cluster-name "$C" --nodegroup-name "$ng" --query 'length(nodegroup.taints || `[]`)' --output text); [ "$t" = 0 ] && OKNG="$OKNG $ng"; done
[ -n "$OKNG" ] && v PASS 1.2 "always-on node group without taints:$OKNG (runs Karpenter, LB controller, CoreDNS)" || v FAIL 1.2 "no managed node group without taints (found: ${NGS:-none}): Karpenter, the LB controller and CoreDNS need nodes Karpenter doesn't manage"
OFF=$($A ec2 describe-instance-type-offerings --location-type availability-zone \
  --filters "Name=instance-type,Values=$(for f in $FAM; do printf '%s.*,' "$f"; done | sed 's/,$//')" \
  --query 'InstanceTypeOfferings[].[Location,InstanceType]' --output text | awk '{split($2,a,"."); print $1, a[1]}' | sort -u)
for z in $($A ec2 describe-subnets --filters Name=vpc-id,Values="$(jq -r .resourcesVpcConfig.vpcId <<<"$CL")" --query 'Subnets[].AvailabilityZone' --output text | tr '\t' '\n' | sort -u); do
  have=$(awk -v z="$z" '$1==z{print $2}' <<<"$OFF" | sort -u | paste -sd' ' -)
  miss=$(for f in $FAM; do grep -qw "$f" <<<"$have" || printf '%s ' "$f"; done)
  if [ -z "$have" ]; then v FAIL 1.2 "$z: none of our arm64 families offered"
  elif [ -n "$miss" ]; then v WARN 1.2 "$z doesn't offer ${miss% } (e6data uses it); Karpenter places those nodes in the other zones. If engine nodes don't come up, add a subnet in a zone that offers it"
  else v PASS 1.2 "$z: all our arm64 families offered"; fi
done
NOWHERE=$(for f in $FAM; do awk '{print $2}' <<<"$OFF" | grep -qx "$f" || printf '%s ' "$f"; done)
[ -n "$NOWHERE" ] && v WARN 1.2 "instance families e6data uses are not offered in any zone of $R: ${NOWHERE% }. e6data generally needs: $FAM (mainly $MAIN_FAM). If engine nodes don't come up, use a region/zones that offer them"
for t in $PINNED; do
  zs=$($A ec2 describe-instance-type-offerings --location-type availability-zone --filters Name=instance-type,Values="$t" --query 'InstanceTypeOfferings[].Location' --output text | tr '\t' ' ')
  [ -n "$zs" ] && v PASS 1.2 "release instance type $t offered in: $zs" || v FAIL 1.2 "release instance type $t is not offered in $R"
done
AMI=$(aws --region "$R" ssm get-parameter --name "/aws/service/eks/optimized-ami/$VER/amazon-linux-2023/arm64/standard/recommended/image_id" --query Parameter.Value --output text 2>/dev/null)
DRSN=$($A ec2 describe-subnets --filters Name=vpc-id,Values="$(jq -r .resourcesVpcConfig.vpcId <<<"$CL")" --query 'Subnets[0].SubnetId' --output text 2>/dev/null)   # no default VPC in many accounts: give a subnet
DR=$(aws --region "$R" ec2 run-instances --dry-run --image-id "$AMI" --instance-type m7g.large ${DRSN:+--subnet-id "$DRSN"} --metadata-options HttpTokens=required,HttpPutResponseHopLimit=2,HttpEndpoint=enabled 2>&1 | grep -oE 'DryRunOperation|UnauthorizedOperation|[A-Za-z]+Exception' | head -1)
# an explicit deny (SCP / permission boundary / tag policy): decode it to say which statement and what it wants
DRM=$(aws --region "$R" ec2 run-instances --dry-run --image-id "$AMI" --instance-type m7g.large ${DRSN:+--subnet-id "$DRSN"} --metadata-options HttpTokens=required,HttpPutResponseHopLimit=2,HttpEndpoint=enabled 2>&1 | sed -n 's/.*Encoded authorization failure message: //p')
DEC=""; [ "$DR" = UnauthorizedOperation ] && [ -n "$DRM" ] && DEC=$(aws sts decode-authorization-message --encoded-message "$DRM" --query DecodedMessage --output text 2>/dev/null)
if [ "$DR" = DryRunOperation ]; then v PASS 1.2 "can launch arm64 (m7g.large) here with our node settings (IMDSv2, hop limit 2) (dry run)"
elif [ -n "$DEC" ] && jq -e .explicitDeny <<<"$DEC" >/dev/null 2>&1; then
  SIDS=$(jq -r '[.matchedStatements.items[]?.statementId|select(.!=null and .!="")]|unique|join(", ")|if .=="" then "unnamed" else . end' <<<"$DEC")
  TAGK=$(jq -r '[.matchedStatements.items[]?.conditions.items[]?|select(.key=="aws:TagKeys" or (.key|startswith("aws:RequestTag/")))|(if .key=="aws:TagKeys" then .values.items[].value else (.key|sub("aws:RequestTag/";"")) end)]|unique|join(", ")' <<<"$DEC")
  if [ -n "$TAGK" ]; then v INFO 1.2 "a tag policy (statement $SIDS) requires tags [$TAGK] on new instances; it denied this dry run, which ran as you, not as Karpenter. If the policy also covers Karpenter's node role, add these tags to our EC2NodeClass spec.tags, or engine nodes can't launch"
  elif jq -e '[.matchedStatements.items[]?.conditions.items[]?.key]|any(test("MetadataHttpPutResponseHopLimit|MetadataHttpTokens"))' <<<"$DEC" >/dev/null; then v FAIL 1.2 "BLOCKER: launch dry run denied by an IMDS policy (statement $SIDS): our EC2NodeClass launches nodes with IMDSv2 hop limit 2; a policy forcing hop limit 1 blocks every engine node. Exempt Karpenter's node launches, or we set hop limit 1 in our EC2NodeClass (our pods don't need hop 2: they use Pod Identity + AWS_REGION, tested)"
  else v FAIL 1.2 "BLOCKER: launch dry run explicitly denied (statement $SIDS: SCP / permission boundary). If it covers Karpenter's role too, engine nodes can't launch"; fi
else v FAIL 1.2 "arm64 launch dry run: ${DR:-no answer}$( [ "$DR" = UnauthorizedOperation ] && echo ' (no IAM permission, or an SCP; allow sts:DecodeAuthorizationMessage to see which)')"; fi
# Is each required family (and each machine our releases pin) allowed by policy? Launch-dry-run one of each; on a
# deny, decode it and count it as a family block only if the deny is about the instance type (ec2:InstanceType),
# not tags / IMDS (reported above).
fam_dry(){ # instance-type -> allowed | blocked:<statement> | notoffered | other:<reason>
  local t=$1 out msg dec sid
  out=$(aws --region "$R" ec2 run-instances --dry-run --image-id "$AMI" --instance-type "$t" ${DRSN:+--subnet-id "$DRSN"} 2>&1)
  case "$out" in
    *DryRunOperation*) echo allowed; return;;
    *Unsupported*|*InvalidParameterValue*|*"is not supported"*) echo notoffered; return;;
    *UnauthorizedOperation*)
      msg=$(sed -n 's/.*Encoded authorization failure message: \([^ ]*\).*/\1/p' <<<"$out")
      dec=$([ -n "$msg" ] && aws sts decode-authorization-message --encoded-message "$msg" --query DecodedMessage --output text 2>/dev/null)
      if [ -n "$dec" ] && jq -e '[.matchedStatements.items[]?.conditions.items[]?.key]|any(test("ec2:InstanceType|ec2:InstanceFamily";"i"))' <<<"$dec" >/dev/null 2>&1; then
        sid=$(jq -r '[.matchedStatements.items[]?.statementId|select(.!=null and .!="")]|unique|join(",")|if .=="" then "unnamed" else . end' <<<"$dec"); echo "blocked:$sid"
      elif [ -n "$dec" ]; then echo "allowed-by-type"   # denied for tags / IMDS (reported above), not for the type
      else echo "other:denied, reason not readable"; fi; return;;
    *) echo "other:$(grep -oE '\(([A-Za-z.]+)\)' <<<"$out" | head -1)";;
  esac
}
if [ -n "$AMI" ]; then
  FBLOCK=""; FOK=""; FUNK=""
  for f in $FAM; do r=$(fam_dry "$f.large")
    case $r in allowed|allowed-by-type) FOK="$FOK $f";; blocked:*) FBLOCK="$FBLOCK $f(${r#blocked:})";; notoffered) ;; *) FUNK="$FUNK $f";; esac; done
  if [ -n "$FBLOCK" ]; then v WARN 1.2 "a policy blocks these instance families:$FBLOCK. e6data generally needs: $FAM (mainly $MAIN_FAM). Add them to what Karpenter's role is allowed to launch, or engine nodes may not come up"
  elif [ -n "$FOK" ]; then v PASS 1.2 "no policy blocks these instance families by type (dry run of each:$FOK)$([ -n "$FUNK" ] && echo "; not verified:$FUNK")"
  else v INFO 1.2 "instance families not verified by dry run (denied for other reasons, see above): $FAM"; fi
  for t in $PINNED; do r=$(fam_dry "$t")
    case $r in blocked:*) v FAIL 1.2 "BLOCKER: a policy (${r#blocked:}) blocks $t, which our releases pin for engine nodes";;
      allowed|allowed-by-type) v PASS 1.2 "release instance type $t not blocked by any policy (dry run)";; esac; done
fi
# vCPU quota: every Graviton family we use (c, i, m, r, t) counts against "Running On-Demand Standard instances"
VQ=$($A service-quotas get-service-quota --service-code ec2 --quota-code L-1216C47A --query 'Quota.Value' --output text 2>/dev/null | cut -d. -f1)
# vCPUs already in use (their own nodes count too): the usage metric Service Quotas shows for this quota
VU=$($A cloudwatch get-metric-statistics --namespace AWS/Usage --metric-name ResourceCount \
  --dimensions Name=Service,Value=EC2 Name=Type,Value=Resource Name=Resource,Value=vCPU Name=Class,Value=Standard/OnDemand \
  --start-time "$(date -u -v-15M +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '-15 min' +%Y-%m-%dT%H:%M:%SZ)" --end-time "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --period 300 --statistics Maximum --query 'max(Datapoints[].Maximum)' --output text 2>/dev/null | cut -d. -f1)
case "$VU" in ''|None|null) VU=0; VUN=" (in-use not readable: needs cloudwatch:GetMetricStatistics; counted as 0)";; *) VUN="";; esac
if [ -z "$VQ" ] || [ "$VQ" = None ]; then v WARN 1.2 "couldn't read the On-Demand Standard vCPU quota (needs servicequotas:GetServiceQuota); e6data recommends at least $MIN_VCPU free vCPUs"
else
  VF=$((VQ - VU)); VTXT="quota $VQ, in use $VU, free $VF$VUN"
  if [ "$VF" -lt "$FAIL_VCPU" ]; then v FAIL 1.2 "BLOCKER: On-Demand Standard vCPUs in $R: $VTXT. Too little free for e6data (one r8gd.16xlarge executor alone is 64 vCPUs). Request an increase so at least $MIN_VCPU are free (Service Quotas, L-1216C47A)"
  elif [ "$VF" -lt "$MIN_VCPU" ]; then v WARN 1.2 "On-Demand Standard vCPUs in $R: $VTXT. Enough for small clusters, but e6data recommends at least $MIN_VCPU free so clusters can autoscale. Request an increase (Service Quotas, L-1216C47A)"
  else v PASS 1.2 "On-Demand Standard vCPUs in $R: $VTXT (meets the $MIN_VCPU free e6data recommends to start; raise it as clusters grow and autoscale)"; fi
fi
SQ=$($A service-quotas get-service-quota --service-code ec2 --quota-code L-34B43A08 --query 'Quota.Value' --output text 2>/dev/null | cut -d. -f1)
[ -n "$SQ" ] && [ "$SQ" != None ] && v INFO 1.2 "Spot vCPU quota: $SQ (production NodePools are on-demand; Spot only matters if enabled)"
# account-wide EBS encryption with a customer KMS key: every node volume uses it, and the launch dry run above doesn't
# check KMS. Our Karpenter controller role has no KMS permissions (e6data's install), so the key policy itself
# must let EC2 use the key for principals in this account, else every Karpenter launch fails (instance terminates on start).
ACCT=${ACCT:-$(aws sts get-caller-identity --query Account --output text 2>/dev/null)}
EBSENC=$($A ec2 get-ebs-encryption-by-default --query EbsEncryptionByDefault --output text 2>/dev/null)
if [ "$EBSENC" = True ]; then
  EBSKEY=$($A ec2 get-ebs-default-kms-key-id --query KmsKeyId --output text 2>/dev/null)
  KM=$($A kms describe-key --key-id "$EBSKEY" --query 'KeyMetadata.[KeyManager,KeyState,Arn]' --output text 2>/dev/null)
  read -r KMGR KSTATE KARN <<<"$KM"
  if [ -z "$KMGR" ]; then v WARN 1.2 "EBS encryption by default is on with key $EBSKEY, which this identity can't read (kms:DescribeKey): check our Karpenter / node roles may use it"
  elif [ "$KMGR" = AWS ]; then v PASS 1.2 "EBS encryption by default uses the AWS managed key ($EBSKEY): usable by our nodes"
  elif [ "$KSTATE" != Enabled ]; then v FAIL 1.2 "BLOCKER: EBS encryption by default uses customer key $KARN, which is $KSTATE: no node can launch with it"
  else
    KP=$($A kms get-key-policy --key-id "$KARN" --policy-name default --query Policy --output text 2>/dev/null)
    # usable if a statement allows kms:CreateGrant (or kms:*) to any principal in the account (principal * / root of this
    # account is NOT enough on its own: that only delegates to IAM, and our roles have no KMS permissions)
    OKST=$(jq -r --arg acct "$ACCT" '.Statement | (if type=="array" then . else [.] end)[] | select(.Effect=="Allow")
      | select(((.Action|if type=="array" then . else [.] end) | any(.=="kms:*" or .=="kms:CreateGrant")))
      | select((.Principal=="*") or ((.Principal.AWS? // "") | (if type=="array" then . else [.] end) | any(.=="*")))
      | (.Sid // "statement")' <<<"$KP" 2>/dev/null | head -1)
    if [ -z "$KP" ]; then v WARN 1.2 "EBS encryption by default uses customer key $KARN; can't read its key policy (kms:GetKeyPolicy). Our Karpenter controller and node roles have no KMS permissions: the key policy must allow EC2 (kms:ViaService ec2) for principals in this account, or launches fail"
    elif [ -n "$OKST" ]; then v PASS 1.2 "EBS encryption by default uses customer key $KARN; its policy lets principals in the account use it (statement $OKST)"
    else v FAIL 1.2 "BLOCKER: EBS encryption by default uses customer key $KARN, and its policy doesn't let our roles use it (only IAM delegation; our Karpenter controller and node roles have no KMS permissions). Every Karpenter node launch fails (instance terminates on start). Allow our Karpenter controller role kms:CreateGrant / Decrypt / GenerateDataKey* / ReEncrypt* / DescribeKey on it, or add a key-policy statement for EC2 in this account"; fi
  fi
else v PASS 1.2 "EBS encryption by default is off (our EC2NodeClass sets no disk encryption, so node disks follow this account default)"; fi
if [ "$KOK" = 1 ]; then
USED=$($K get nodes -o json | jq -r --arg t "$OUR_TAINTS" '[.items[] | (.spec.taints // [])[] | select(.key as $k | ($t|split(" ")) | index($k)) | .key] | unique | join(",")')
[ "$NODES_OK" != 1 ] || { [ -n "$USED" ] && v INFO 1.2 "nodes already carry our taint keys ($USED): a node group made for e6data, or a clash if another team uses them" || v PASS 1.2 "our taint keys not used by others"; }
fi  # KOK


hr "1.3 Add-ons"
if [ "$KOK" = 1 ] && [ "$RK" = 1 ]; then
echo "EKS add-ons: $($A eks list-addons --cluster-name "$C" --query addons --output text | tr '\t' ' ')"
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
# EKS-managed add-ons must be ACTIVE (CREATING/DEGRADED for long = broken, e.g. missing IAM)
for ad in $($A eks list-addons --cluster-name "$C" --query addons --output text); do
  st=$($A eks describe-addon --cluster-name "$C" --addon-name "$ad" --query 'addon.[status,join(`;`,health.issues[].code)]' --output text)
  case "$st" in ACTIVE*) ;; *) v FAIL 1.3 "EKS add-on $ad not ACTIVE: $st" ;; esac
done
CNI=$($K -n kube-system get ds -o name 2>/dev/null | grep -oE 'aws-node|calico-node|cilium$' | head -1)
[ -z "$CNI" ] && CNI=$($K get ds -A -o name 2>/dev/null | grep -oE 'calico-node|/cilium$' | head -1)
[ -n "$CNI" ] && v PASS 1.3 "CNI plugin: ${CNI#/}" || v FAIL 1.3 "no CNI plugin (aws-node / Calico / Cilium): nodes stay NotReady. On EKS add the vpc-cni add-on"
CSI=$($K get csidrivers -o name | sed 's#.*/##' | paste -sd' ' -)
echo "CSI drivers: ${CSI:-none}"; $K get sc
if grep -qw ebs.csi.aws.com <<<"$CSI"; then
  EBC=$(find_dep 'ebs-csi-controller ')
  if healthy "$EBC"; then v PASS 1.3 "EBS CSI controller healthy: $EBC"
  else v FAIL 1.3 "EBS CSI driver registered but controller not healthy (${EBC:-not found}): usually no IAM role; PVCs won't provision"; fi
  # IAM for the controller: Pod Identity association or IRSA annotation
  ESA=$($K -n kube-system get deploy ebs-csi-controller -o jsonpath='{.spec.template.spec.serviceAccountName}' 2>/dev/null); ESA=${ESA:-ebs-csi-controller-sa}
  PIAS=$($A eks list-pod-identity-associations --cluster-name "$C" --namespace kube-system --service-account "$ESA" --query 'associations[].associationId' --output text 2>/dev/null)
  IRSA=$($K -n kube-system get sa "$ESA" -o jsonpath='{.metadata.annotations.eks\.amazonaws\.com/role-arn}' 2>/dev/null)
  [ -n "$PIAS$IRSA" ] && v PASS 1.3 "EBS CSI controller has an IAM role (${IRSA:-Pod Identity association})" || v FAIL 1.3 "EBS CSI controller SA $ESA has no IAM role (no Pod Identity association, no IRSA annotation)"
else v FAIL 1.3 "no EBS CSI driver: StorageClass $($K get sc -o name | sed 's#.*/##' | paste -sd, -) has nothing behind it, our PVCs (lakekeeper, metriq) stay Pending"; fi
LBC=$(find_dep 'aws-load-balancer-controller')
[ -n "$LBC" ] && { healthy "$LBC" && v PASS 1.3 "AWS LB Controller healthy: $LBC" || v FAIL 1.3 "AWS LB Controller not healthy: $LBC"
  LNS=${LBC%%/*}; LDN=$(awk '{print $1}' <<<"${LBC#*/}"); LR=$(iam_role "$LNS" "$LDN") && v PASS 1.3 "AWS LB Controller has an IAM role ($LR)" || v FAIL 1.3 "AWS LB Controller has no IAM role: it falls back to the node role, NLB creation gets AccessDenied"; } || v FAIL 1.3 "no AWS LB Controller: Envoy Service would get a Classic LB, our NLB annotations ignored"
# cert-manager: find it by its controller image (customers name releases anything), not by name
OUR_CM=v1.19.2; OUR_CM_REL=cert-manager/cert-manager   # serverless: helm release cert-manager in ns cert-manager
CMJ=$($K get deploy -A -o json | jq -r '.items[] | select(any(.spec.template.spec.containers[]; .image|test("cert-manager-controller"))) | "\(.metadata.namespace) \(.metadata.name) \(.spec.template.spec.containers[0].image|split(":")|last) \(.metadata.annotations["meta.helm.sh/release-name"] // "-")"' | head -1)
if [ -n "$CMJ" ]; then
  read -r CNS CNAME CVER CREL <<<"$CMJ"
  CM=$(find_dep "^$CNS/$CNAME ")
  healthy "$CM" && v PASS 1.3 "cert-manager $CVER found: $CNS/$CNAME (release $CREL)" || v FAIL 1.3 "cert-manager $CVER found but not healthy: $CM"
  CMIN=$(echo "$CVER" | sed -E 's/^v?1\.([0-9]+).*/\1/'); KMIN=${VER#1.}
  # cert-manager 1.N supports Kubernetes up to about 1.(N+15) (cert-manager supported-releases table)
  # A version we install and run ourselves is known to work on this Kubernetes, even when it is newer than
  # cert-manager officially lists (serverless AWS stacks install v1.19.2). Warn only below that.
  OUR_CM_TESTED=v1.19.2
  if [ "$(printf '%s\n%s\n' "${OUR_CM_TESTED#v}" "${CVER#v}" | sort -V | head -n1)" = "${OUR_CM_TESTED#v}" ]; then
    v PASS 1.3 "cert-manager $CVER: same as or newer than what e6data runs ($OUR_CM_TESTED), works on Kubernetes $VER"
  elif [ -n "$CMIN" ] && [ $((CMIN+15)) -lt "$KMIN" ]; then
    v WARN 1.3 "cert-manager $CVER is older than Kubernetes $VER supports (needs about v1.$((KMIN-15))+) and older than what e6data runs ($OUR_CM_TESTED); upgrade to $OUR_CM or newer"
  fi
  [ "$CNS/$CREL" != "$OUR_CM_REL" ] && v WARN 1.3 "cert-manager is release '$CREL' in ns '$CNS': installing ours ($OUR_CM_REL) fails on CRD Helm ownership; reuse theirs (if version OK) or use a certificate option from the In-VPC docs"
else v INFO 1.3 "no cert-manager: we install ours, or they pick a certificate option from the In-VPC docs"; fi
DNS=$(find_dep '^kube-system/coredns ')
[ -n "$DNS" ] && { healthy "$DNS" && v PASS 1.3 "CoreDNS healthy: $DNS" || v FAIL 1.3 "CoreDNS not healthy: $DNS"; } || v FAIL 1.3 "CoreDNS not found"
MS=$(find_dep 'metrics-server')
[ -n "$MS" ] && { healthy "$MS" && v PASS 1.3 "metrics-server healthy: $MS" || v FAIL 1.3 "metrics-server not healthy: $MS (Envoy HPA is on in every production workspace)"; } || v FAIL 1.3 "no metrics-server: Envoy HPA (on in every production workspace) can't scale"
# EKS add-ons production installs explicitly (bootstrap_self_managed_addons=false): add-on, or the same thing self-managed
ADDONS=$($A eks list-addons --cluster-name "$C" --query addons --output text)
for pair in vpc-cni:kube-system/aws-node coredns:kube-system/coredns kube-proxy:kube-system/kube-proxy; do
  ad=${pair%%:*}; wl=${pair#*:}
  if grep -qw "$ad" <<<"$ADDONS"; then :; elif grep -q "^$wl " <<<"$DEP"; then v INFO 1.3 "$ad runs self-managed ($wl), not as an EKS add-on"; else v FAIL 1.3 "required add-on $ad missing (neither EKS add-on nor $wl)"; fi
done
BAD=$($K get apiservices -o json | jq -r '.items[] | select(any(.status.conditions[]?; .type=="Available" and .status!="True")) | .metadata.name')
[ -n "$BAD" ] && v FAIL 1.3 "API services not available: $BAD" || v PASS 1.3 "all API services available"
# webhooks whose service has no ready endpoint: failurePolicy=Fail blocks every matching create (cluster-wide)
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
ISS=$(jq -r .identity.oidc.issuer <<<"$CL")
OIDC=no; aws iam list-open-id-connect-providers --output text | grep -q "${ISS##*/}" && OIDC=yes
PIA=no; $A eks list-addons --cluster-name "$C" --query addons --output text | grep -q eks-pod-identity-agent && PIA=yes
echo "issuer: $ISS  OIDC provider registered: $OIDC  Pod Identity agent: $PIA"
# serverless (e6data's install) binds workspace, Karpenter and LB controller roles with
# aws_eks_pod_identity_association; only the EBS CSI driver role uses IRSA (OIDC).
if [ $PIA = yes ]; then v PASS 1.4 "Pod Identity agent installed (what our workspace / Karpenter / LB controller roles use)"
elif [ $OIDC = yes ]; then v WARN 1.4 "only IRSA (OIDC) available: our roles use Pod Identity; add the eks-pod-identity-agent add-on or map our roles to IRSA"
else v FAIL 1.4 "no Pod Identity agent and no OIDC provider: our pods get no AWS credentials"; fi
if [ "$KOK" = 1 ] && [ "$RK" = 1 ]; then
if [ $PIA = yes ]; then  # add-on present is not enough: its DaemonSet must run on every node
  PDS=$($K -n kube-system get ds eks-pod-identity-agent -o jsonpath='{.status.numberReady}/{.status.desiredNumberScheduled}' 2>/dev/null)
  [ "${PDS%/*}" = "${PDS#*/}" ] && [ -n "$PDS" ] && v PASS 1.4 "Pod Identity agent ready on all nodes ($PDS)" || v FAIL 1.4 "Pod Identity agent not ready on all nodes (${PDS:-not found})"
fi
fi  # KOK
[ $PIA = yes ] && [ $OIDC = no ] && v INFO 1.4 "no OIDC provider: fine for our roles; EBS CSI driver role in serverless uses IRSA (can use Pod Identity instead)"

hr "1.5 Cluster policies"
if [ "$KOK" = 1 ]; then
# e6data already installed and running here (a re-check / upgrade, not a fresh install): our own CRDs, VPA, Karpenter are expected
E6RUN=$($K get deploy -A -o json 2>/dev/null | jq '[.items[]|select(any(.spec.template.spec.containers[]; .image|test("e6-operator")))|select((.status.readyReplicas//0)>0)]|length')
CRDS=$($K get crd -o json | jq -r '.items[] | select(.metadata.name|test("karpenter\\.(sh|k8s\\.aws)$|cert-manager\\.io$")) | "\(.metadata.name) owner=\(.metadata.annotations["meta.helm.sh/release-name"] // "none")/\(.metadata.annotations["meta.helm.sh/release-namespace"] // "-")"')
[ "${KPDOC:-0}" = 1 ] && CRDS=$(grep -v karpenter <<<"$CRDS")   # they belong to the Karpenter from our install steps
[ -n "$CRDS" ] && { echo "$CRDS"; v $( [ "${E6RUN:-0}" -gt 0 ] && echo INFO || echo WARN ) 1.5 "CRDs we also install already exist$( [ "${E6RUN:-0}" -gt 0 ] && echo " (from the e6data install running here)"): $(echo "$CRDS" | awk '{d=$1; sub(/^[^.]*\./,"",d); o=$2; sub(/owner=/,"",o); print d" (owner "o")"}' | sort -u | paste -sd, -); agree reuse or they conflict"; } || v PASS 1.5 "no CRD overlap with ours"
# namespaces stuck deleting (finalizers nobody removes, e.g. after disabling network policy enforcement or a failed install)
STUCK=$($K get ns -o json | jq -r '.items[] | select(.status.phase=="Terminating") | "\(.metadata.name) (\([.status.conditions[]? | select(.type=="NamespaceFinalizersRemaining" and .status=="True") | .message][0] // "terminating"))"' | paste -sd';' -)
[ -n "$STUCK" ] && v WARN 1.5 "namespaces stuck in Terminating: $STUCK. If one of them is a name we use, our install can't recreate it"
# leftovers from an earlier e6data install (CRDs, webhook configs, namespaces, our objects)
E6CRD=$($K get crd -o name | grep -cE 'e6data\.io$')
if [ "$E6CRD" -gt 0 ]; then
  E6WH=$( { $K get validatingwebhookconfigurations -o name; $K get mutatingwebhookconfigurations -o name; } | grep -E 'e6-operator|e6data' | sed 's#.*/##' | paste -sd' ' -)
  E6NS=$($K get ns -o name | sed 's#namespace/##' | grep -E '^e6operator$|^e6-|e6data' | paste -sd' ' -)
  E6OBJ=$(for r in namespaceconfigs.e6data.io queryservices.e6data.io metadataservices.e6data.io; do $K get $r -A --no-headers 2>/dev/null; done | wc -l | tr -d ' ')
  E6OP=$($K get deploy -A -o json 2>/dev/null | jq '[.items[]|select(any(.spec.template.spec.containers[]; .image|test("e6-operator")))|select((.status.readyReplicas//0)>0)]|length')
  if [ "${E6OP:-0}" -gt 0 ]; then v INFO 1.5 "e6data is already installed and running here (operator ready; $E6CRD CRDs, $E6OBJ e6data objects): this run re-checks an existing install. For a fresh install, clean it up first"
  else  v WARN 1.5 "earlier e6data install found: $E6CRD e6data CRDs, webhooks [${E6WH:-none}], namespaces [${E6NS:-none}], $E6OBJ e6data objects, operator running=$E6OP. Upgrade it, or clean up (delete objects, webhooks, CRDs) before a fresh install"; fi
fi
# policy engines: Kubernetes VAP, Kyverno (classic + 1.20 CEL kinds), Gatekeeper; skip AWS-managed ones
POL=$( { $K get validatingadmissionpolicies -o name 2>/dev/null | grep -vE '/(ebs-csi|eks-|aws-)';
         for k in clusterpolicies.kyverno.io validatingpolicies.policies.kyverno.io imagevalidatingpolicies.policies.kyverno.io mutatingpolicies.policies.kyverno.io; do $K get $k -o name 2>/dev/null; done;
         $K get constraints -o name 2>/dev/null; } | sed 's#.*/##' | paste -sd' ' -)
[ -n "$POL" ] && v INFO 1.5 "admission policies found: $POL (the dry run shows which block us)"
PSA=$($K get ns -o json | jq -r '.items[] | select(.metadata.labels["pod-security.kubernetes.io/enforce"] and .metadata.labels["pod-security.kubernetes.io/enforce"]!="privileged") | "\(.metadata.name)=\(.metadata.labels["pod-security.kubernetes.io/enforce"])"' | paste -sd' ' -)
[ -n "$PSA" ] && v INFO 1.5 "Pod Security enforced on: $PSA"
MUT=$($K get mutatingwebhookconfigurations -o json | jq -r --arg ours "$( [ "${E6RUN:-0}" -gt 0 ] && echo 1 || echo 0)" '.items[] | select(.metadata.name|test("^(pod-identity-webhook|vpc-resource-mutating-webhook|eks-|aws-load-balancer)|amazon-eks")|not) | select(($ours=="1" and .metadata.name=="vpa-webhook-config")|not) | select(any(.webhooks[]?.rules[]?; (.resources // []) | any(.=="pods" or .=="*"))) | .metadata.name' | paste -sd' ' -)
[ -n "$MUT" ] && v WARN 1.5 "third-party mutating webhooks that change pods (sidecars, defaults): $MUT" || v PASS 1.5 "no third-party mutating webhooks"
NP=$($K get networkpolicy -A --no-headers 2>/dev/null | wc -l | tr -d ' '); RQ=$($K get resourcequota,limitrange -A --no-headers 2>/dev/null | wc -l | tr -d ' ')
# NetworkPolicies only matter if something enforces them (VPC CNI policy agent, Calico, Cilium)
ENF=""
$A eks describe-addon --cluster-name "$C" --addon-name vpc-cni --query addon.configurationValues --output text 2>/dev/null | grep -qiE '"?enableNetworkPolicy"?\s*:\s*"?true' && ENF="VPC CNI network policy agent (mode $($K -n kube-system get ds aws-node -o json | jq -r '[.spec.template.spec.containers[].env[]? | select(.name=="NETWORK_POLICY_ENFORCING_MODE") | .value][0] // "standard"'))"
$K get ds -A -o name 2>/dev/null | grep -qE 'calico-node' && ENF="${ENF:+$ENF, }Calico"
$K get ds -A -o name 2>/dev/null | grep -qE '/cilium$' && ENF="${ENF:+$ENF, }Cilium"
if [ "$NP" -gt 0 ]; then
  # default-deny = empty podSelector with Ingress and/or Egress and no allow rules for that direction
  DENY=$($K get networkpolicy -A -o json | jq -r '.items[] | select((.spec.podSelector|length)==0) | select((("Egress" as $e | (.spec.policyTypes // []) | index($e)) and ((.spec.egress // [])|length)==0) or (("Ingress" as $i | (.spec.policyTypes // ["Ingress"]) | index($i)) and ((.spec.ingress // [])|length)==0)) | "\(.metadata.namespace)/\(.metadata.name)"' | paste -sd' ' -)
  if [ -z "$ENF" ]; then v INFO 1.5 "$NP NetworkPolicies exist but nothing enforces them (no VPC CNI policy agent / Calico / Cilium)"
  elif [ -n "$DENY" ]; then v WARN 1.5 "default-deny NetworkPolicies enforced by $ENF: $DENY. If our namespaces get these, our pods can't reach DNS, the control plane or each other: we need allow rules"
  else v INFO 1.5 "$NP NetworkPolicies enforced by $ENF (no default-deny found)"; fi
elif [ -n "$ENF" ]; then v INFO 1.5 "network policy enforcement on ($ENF), no policies yet; a default-deny added later would block us"; fi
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
[ "${KOK:-0}" = 1 ] && cw_np 1.5 "$K" e6operator ${DRYRUN_NS:-}
[ "$RQ" -gt 0 ] && v INFO 1.5 "$RQ ResourceQuota/LimitRange objects exist"
echo "-- dry run of our objects in namespace ${DRYRUN_NS:-default} (namespace, ClusterRole, webhook, SA, Deployment + Pod with hostPath, Envoy Service)"
OUT1=$($K apply --dry-run=server -f "$DIR/dryrun-objects.yaml" 2>&1); DRYRUN_NS=${DRYRUN_NS:-default}   # set to the namespace the customer created / exempted for e6data
OUT2=$($K apply --dry-run=server -n "$DRYRUN_NS" -f "$DIR/dryrun-ns-objects.yaml" 2>&1)
printf '%s\n%s\n' "$OUT1" "$OUT2"
ERR=$(printf '%s\n%s\n' "$OUT1" "$OUT2" | grep -iE 'error|denied|forbidden|violat' )
if grep -qE 'is forbidden: User' <<<"$ERR"; then v INFO 1.5 "dry run not possible with this identity (it can't create these objects, see 1.8): rerun preflight as the identity that will install"
elif [ -n "$ERR" ]; then
  # one line per blocking rule: Kyverno "Policy X failed: msg", Gatekeeper "[name] msg", VAP "ValidatingAdmissionPolicy 'x' ... denied"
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
# what mutating webhooks would actually do to our pod: dry-run it and compare what comes back
MUTOUT=$($K -n "$DRYRUN_NS" run e6-preflight-mutation --image=298655976287.dkr.ecr.us-east-1.amazonaws.com/e6-preflight:dryrun --restart=Never --dry-run=server -o json --command -- true 2>/dev/null)
if [ -n "$MUTOUT" ]; then
  ADDED=$(jq -r '[.spec.initContainers[]?.name, .spec.containers[].name] | map(select(. != "e6-preflight-mutation")) | join(",")' <<<"$MUTOUT")
  IMG=$(jq -r '.spec.containers[] | select(.name=="e6-preflight-mutation") | .image' <<<"$MUTOUT")
  [ -n "$ADDED" ] && v WARN 1.5 "mutating webhooks add containers to our pods in ns $DRYRUN_NS: [$ADDED] (e.g. a mesh sidecar intercepts Envoy 443/5432 and gRPC; exclude our namespaces or our ports)"
  [ "$IMG" != "298655976287.dkr.ecr.us-east-1.amazonaws.com/e6-preflight:dryrun" ] && v WARN 1.5 "a mutating webhook rewrites our image to $IMG (registry mirror/proxy?): make sure our images exist there"
fi
WARNS=$(printf '%s\n%s\n' "$OUT1" "$OUT2" | grep -i '^warning' | sort -u)
[ -n "$WARNS" ] && v WARN 1.5 "dry run warnings: $(echo "$WARNS" | head -2 | tr '\n' ' ' | cut -c1-300)"

fi  # KOK
hr "1.6 Network"
VPC=$(jq -r .resourcesVpcConfig.vpcId <<<"$CL")
DS=$($A ec2 describe-vpc-attribute --vpc-id "$VPC" --attribute enableDnsSupport --query EnableDnsSupport.Value --output text)
DH=$($A ec2 describe-vpc-attribute --vpc-id "$VPC" --attribute enableDnsHostnames --query EnableDnsHostnames.Value --output text)
[ "$DS" = True ] && [ "$DH" = True ] && v PASS 1.6 "VPC DNS support + hostnames on" || v FAIL 1.6 "VPC DNS support=$DS hostnames=$DH (both needed)"
echo "service CIDR: $(jq -r .kubernetesNetworkConfig.serviceIpv4Cidr <<<"$CL")"
SUBS=$($A ec2 describe-subnets --subnet-ids $(jq -r '.resourcesVpcConfig.subnetIds|join(" ")' <<<"$CL") --query 'Subnets[].[SubnetId,AvailabilityZone,CidrBlock,AvailableIpAddressCount,Tags[?Key==`kubernetes.io/role/elb`]|[0].Value,Tags[?Key==`kubernetes.io/role/internal-elb`]|[0].Value]' --output text)
echo "$SUBS"
# the LB controller picks LB subnets by tag across the whole VPC, not only the cluster's subnets
# rt_hop <subnet>: where its 0.0.0.0/0 goes (explicit route table, else the VPC main table)
rt_hop(){ local j; j=$($A ec2 describe-route-tables --filters "Name=association.subnet-id,Values=$1" --query 'RouteTables[0]')
  [ "$j" = null ] && j=$($A ec2 describe-route-tables --filters "Name=vpc-id,Values=$VPC" "Name=association.main,Values=true" --query 'RouteTables[0]')
  jq -r '[.Routes[]? | select(.DestinationCidrBlock=="0.0.0.0/0" and (.State//"active")=="active") | (.GatewayId // .NatGatewayId // .TransitGatewayId // .NetworkInterfaceId // .VpcEndpointId)] | first // ""' <<<"$j"; }
TAGGED=$($A ec2 describe-subnets --filters Name=vpc-id,Values="$VPC" --query 'Subnets[].[SubnetId,Tags[?Key==`kubernetes.io/role/elb`]|[0].Value,Tags[?Key==`kubernetes.io/role/internal-elb`]|[0].Value]' --output text)
PUBN=$(awk '$2=="1"' <<<"$TAGGED" | wc -l | tr -d ' '); INTN=$(awk '$3=="1"' <<<"$TAGGED" | wc -l | tr -d ' ')
LB_SCHEME=${LB_SCHEME:-internet-facing}   # internal = customer allows no internet-facing LB; users come in over VPN / Direct Connect / peering
if [ "$LB_SCHEME" = internal ]; then v INFO 1.6 "LB_SCHEME=internal: our Envoy NLB will be internal (users reach it over VPN / Direct Connect / peering, DNS in their private zone); public subnets not needed"
elif [ "$PUBN" -gt 0 ]; then v PASS 1.6 "$PUBN subnet(s) in the VPC tagged for public LB"
else  # nothing tagged: are there public subnets (route to an internet gateway) that only lack the tag?
  UNTAG=""; for sn in $(awk '{print $1}' <<<"$TAGGED"); do
    case "$(rt_hop "$sn")" in igw-*) UNTAG="$UNTAG $sn($($A ec2 describe-subnets --subnet-ids "$sn" --query 'Subnets[0].AvailabilityZone' --output text))";; esac; done
  if [ -n "$UNTAG" ]; then v FAIL 1.6 "BLOCKER: no subnet tagged kubernetes.io/role/elb, so our internet-facing Envoy LB can't be created and users can't reach the workspace. These subnets are public (route to an internet gateway):$UNTAG: tag them kubernetes.io/role/elb=1. Ignore only if users will reach the workspace privately (VPN / Direct Connect / peering) through an internal LB."
  else v FAIL 1.6 "BLOCKER: no public subnet in the VPC (no subnet routes to an internet gateway): our internet-facing Envoy LB can't be created, so users can't reach the workspace. Add a public subnet tagged kubernetes.io/role/elb. Ignore only if users will reach the workspace privately (VPN / Direct Connect / peering) through an internal LB."; fi
fi
if [ "$INTN" -gt 0 ]; then v PASS 1.6 "$INTN subnet(s) in the VPC tagged for internal LB"
elif [ "$LB_SCHEME" = internal ]; then v FAIL 1.6 "BLOCKER: LB_SCHEME=internal but no subnet is tagged kubernetes.io/role/internal-elb=1: our internal Envoy NLB can't be created. Tag the private subnets users route to"
else v WARN 1.6 "no subnet tagged kubernetes.io/role/internal-elb: internal NLB can't pick subnets"; fi
# IP capacity of the subnets OUR nodes will use: NODE_SUBNETS, else our EC2NodeClass selector tag
# (karpenter.sh/discovery=<cluster>, e6data's install), else the cluster subnets.
# VPC CNI defaults (WARM_ENI_TARGET=1): a node holds ~2 x (IPv4 per interface) IPs.
NSUB=${NODE_SUBNETS:-$($A ec2 describe-subnets --filters "Name=tag:karpenter.sh/discovery,Values=$C" --query 'Subnets[].SubnetId' --output text | tr '\t' ' ')}
SRC="karpenter.sh/discovery=$C tag"; [ -n "${NODE_SUBNETS:-}" ] && SRC="NODE_SUBNETS"
if [ -z "$NSUB" ]; then NSUB=$(jq -r '.resourcesVpcConfig.subnetIds|join(" ")' <<<"$CL"); SRC="cluster subnets (no subnet tagged karpenter.sh/discovery=$C)"
  # our EC2NodeClass selects subnets only by this tag: none tagged = SubnetsReady=False, Karpenter launches no engine nodes
  v FAIL 1.6 "BLOCKER: no subnet tagged karpenter.sh/discovery=$C: our EC2NodeClass finds no subnet, so Karpenter launches no engine nodes (cluster create / resume hangs). Tag the private subnets our nodes should use, or pass NODE_SUBNETS=<ids> if the install sets subnets another way"
fi
EXEC_T=${PINNED%% *}; IPI=$($A ec2 describe-instance-types --instance-types "$EXEC_T" --query 'InstanceTypes[0].NetworkInfo.Ipv4AddressesPerInterface' --output text 2>/dev/null)
case "$IPI" in ''|*[!0-9]*) IPI=0;; esac; PERNODE=$((IPI*2))
if [ "$PERNODE" = 0 ]; then v WARN 1.6 "could not read $EXEC_T IP limits (type not sold in $R, or no ec2:DescribeInstanceTypes): subnet IP fit not checked"
else v INFO 1.6 "node subnets from $SRC; one $EXEC_T node holds ~$PERNODE IPs with VPC CNI defaults (prefix delegation or a lower WARM_IP_TARGET reduces this)"; fi
for sn in $NSUB; do
  read -r FREE AZ CIDR <<<"$($A ec2 describe-subnets --subnet-ids "$sn" --query 'Subnets[0].[AvailableIpAddressCount,AvailabilityZone,CidrBlock]' --output text)"
  case "$FREE" in ''|*[!0-9]*) FREE=0;; esac; FIT=-1; [ "$PERNODE" -gt 0 ] && FIT=$((FREE / PERNODE))
  if [ "$FIT" -lt 0 ]; then :
  elif [ "$FIT" -eq 0 ]; then v FAIL 1.6 "subnet $sn ($CIDR, $AZ): $FREE free IPs fits 0 $EXEC_T nodes"
  elif [ "$FIT" -lt "${MIN_NODES_PER_SUBNET:-5}" ]; then v WARN 1.6 "subnet $sn ($CIDR, $AZ): $FREE free IPs fits ~$FIT $EXEC_T nodes"
  else v PASS 1.6 "subnet $sn ($CIDR, $AZ): $FREE free IPs fits ~$FIT $EXEC_T nodes"; fi
  [ "${CIDR#*/}" -gt 22 ] && v WARN 1.6 "subnet $sn is /${CIDR#*/}: smaller than the /22 we ask for node subnets"
  # its route table (explicit association, else the VPC main table) must send 0.0.0.0/0 somewhere that leads out
  RTJ=$($A ec2 describe-route-tables --filters "Name=association.subnet-id,Values=$sn" --query 'RouteTables[0]')
  [ "$RTJ" = null ] && RTJ=$($A ec2 describe-route-tables --filters "Name=vpc-id,Values=$VPC" "Name=association.main,Values=true" --query 'RouteTables[0]')
  HOP=$(jq -r '[.Routes[]? | select(.DestinationCidrBlock=="0.0.0.0/0" and (.State//"active")=="active") | (.NatGatewayId // .TransitGatewayId // .NetworkInterfaceId // .VpcEndpointId // .GatewayId)] | first // ""' <<<"$RTJ")
  PUBIP=$($A ec2 describe-subnets --subnet-ids "$sn" --query 'Subnets[0].MapPublicIpOnLaunch' --output text)
  case "$HOP" in
    nat-*|tgw-*|eni-*|vpce-*) v PASS 1.6 "subnet $sn: default route via $HOP" ;;
    igw-*) [ "$PUBIP" = True ] && v INFO 1.6 "subnet $sn is public (default route via $HOP): fine for tests, node subnets are normally private with NAT" || v FAIL 1.6 "subnet $sn routes to an internet gateway but gives no public IPs: nodes there have no way out (needs NAT)" ;;
    "") v WARN 1.6 "subnet $sn has no default route: only VPC endpoints / proxy work (1.7 decides)" ;;
    *) v INFO 1.6 "subnet $sn: default route via $HOP" ;;
  esac
done
# VPC CNI custom networking: pod IPs come from the ENIConfig subnets (often a secondary CIDR), not the node subnets.
# Nodes pick the ENIConfig named by their ENI_CONFIG_LABEL_DEF label (usually the zone). Round 3, AWS-37.
if [ "${KOK:-0}" = 1 ]; then
CNIENV=$($K -n kube-system get ds aws-node -o json 2>/dev/null | jq -r '[.spec.template.spec.containers[]?.env[]? | "\(.name)=\(.value // "")"] | .[]')
if grep -qx 'AWS_VPC_K8S_CNI_CUSTOM_NETWORK_CFG=true' <<<"$CNIENV"; then
  LBL=$(grep '^ENI_CONFIG_LABEL_DEF=' <<<"$CNIENV" | head -1 | cut -d= -f2-); LBL=${LBL:-k8s.amazonaws.com/eniConfig}
  ENIJ=$($K get eniconfigs.crd.k8s.amazonaws.com -o json 2>/dev/null); [ -n "$ENIJ" ] || ENIJ='{"items":[]}'
  v INFO 1.6 "VPC CNI custom networking is on: pod IPs come from ENIConfig subnets (nodes pick one by label $LBL); the node subnets above only hold node IPs"
  for pair in $(jq -r '.items[]? | "\(.metadata.name)=\(.spec.subnet)"' <<<"$ENIJ"); do
    en=${pair%%=*}; psn=${pair#*=}
    read -r FREE AZ CIDR <<<"$($A ec2 describe-subnets --subnet-ids "$psn" --query 'Subnets[0].[AvailableIpAddressCount,AvailabilityZone,CidrBlock]' --output text 2>/dev/null)"
    case "$FREE" in ''|*[!0-9]*) v WARN 1.6 "ENIConfig $en: can't read pod subnet $psn"; continue;; esac
    FIT=-1; [ "$PERNODE" -gt 0 ] && FIT=$((FREE / PERNODE))
    if [ "$FIT" -eq 0 ]; then v FAIL 1.6 "BLOCKER: ENIConfig $en pod subnet $psn ($CIDR, $AZ) has $FREE free IPs: not even one $EXEC_T node's pods fit (~$PERNODE IPs each), so engine pods stay ContainerCreating (no IP). Use a larger pod subnet (/19 or more of the secondary CIDR) or prefix delegation"
    elif [ "$FIT" -gt 0 ] && [ "$FIT" -lt "${MIN_NODES_PER_SUBNET:-5}" ]; then v WARN 1.6 "ENIConfig $en pod subnet $psn ($CIDR, $AZ): $FREE free IPs fits ~$FIT $EXEC_T nodes' pods"
    elif [ "$FIT" -gt 0 ]; then v PASS 1.6 "ENIConfig $en pod subnet $psn ($CIDR, $AZ): $FREE free IPs fits ~$FIT $EXEC_T nodes' pods"; fi
  done
  # every node zone needs an ENIConfig, or nodes there get no secondary ENIs (pods without IPs)
  if [ "$LBL" = topology.kubernetes.io/zone ] || [ "$LBL" = failure-domain.beta.kubernetes.io/zone ]; then
    for z in $($K get nodes -o json | jq -r --arg l "$LBL" '[.items[].metadata.labels[$l] // empty] | unique | .[]'); do
      jq -e --arg z "$z" 'any(.items[]?; .metadata.name==$z)' <<<"$ENIJ" >/dev/null || v FAIL 1.6 "BLOCKER: custom networking is on but there is no ENIConfig named $z: nodes in $z get no pod IPs"
    done
  fi
fi
fi
# public LB subnets: a subnet tagged kubernetes.io/role/elb must really be public (0.0.0.0/0 -> internet gateway),
# and cover the zones our nodes are in (an NLB only sends traffic to targets in the zones it has a subnet in)
if [ "$PUBN" -gt 0 ] && [ "$LB_SCHEME" != internal ]; then
  PUBAZ=""; NOTPUB=""
  for sn in $(awk '$2=="1"{print $1}' <<<"$TAGGED"); do
    az=$($A ec2 describe-subnets --subnet-ids "$sn" --query 'Subnets[0].AvailabilityZone' --output text); hop=$(rt_hop "$sn")
    case "$hop" in igw-*) PUBAZ="$PUBAZ $az";; *) NOTPUB="$NOTPUB $sn($az: default route ${hop:-none})";; esac
  done
  PUBAZ=$(tr ' ' '\n' <<<"$PUBAZ" | grep -v '^$' | sort -u | paste -sd' ' -)
  if [ -z "$PUBAZ" ]; then v FAIL 1.6 "BLOCKER: subnets tagged kubernetes.io/role/elb are not public (no route to an internet gateway):$NOTPUB. Our internet-facing Envoy LB would be created there but unreachable from the internet: fix the tag / routes. Ignore only if users will reach the workspace privately (VPN / Direct Connect / peering) through an internal LB."
  else
    v PASS 1.6 "public LB subnets route to an internet gateway (zones $PUBAZ)"
    [ -n "$NOTPUB" ] && v WARN 1.6 "tagged kubernetes.io/role/elb but not public:$NOTPUB. The LB controller may pick it for that zone and the LB is unreachable there: remove the tag"
    NODEAZ=$(for sn in $NSUB; do $A ec2 describe-subnets --subnet-ids "$sn" --query 'Subnets[0].AvailabilityZone' --output text; done | sort -u | paste -sd' ' -)
    MISS=$(for z in $NODEAZ; do grep -qw "$z" <<<"$PUBAZ" || echo "$z"; done | paste -sd' ' -)
    if [ -z "$NODEAZ" ]; then v INFO 1.6 "node zones unknown: can't compare with public LB zones"
    elif [ "$MISS" = "$NODEAZ" ]; then v FAIL 1.6 "BLOCKER: no public LB subnet in any node zone (nodes: $NODEAZ; public LB subnets: $PUBAZ): the LB can't reach Envoy, so users can't reach the workspace. Add a public subnet tagged kubernetes.io/role/elb in a node zone"
    elif [ -n "$MISS" ]; then v WARN 1.6 "no public LB subnet in node zone(s) $MISS (public LB subnets: $PUBAZ): Envoy pods on nodes there get no LB traffic. Add a tagged public subnet in $MISS"
    else v PASS 1.6 "public LB subnets cover every node zone ($NODEAZ)"; fi
  fi
fi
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
# subnet NACLs (stateless, so replies need their own rule): LB subnets must let users in on 443 / 5432 and the replies out;
# node subnets must let the LB reach Envoy (8443 / 5432 from the VPC) and the replies to our egress (HTTPS) back in.
VPCCIDR=$($A ec2 describe-vpcs --vpc-ids "$VPC" --query 'Vpcs[0].CidrBlock' --output text)
NACLS=$($A ec2 describe-network-acls --filters Name=vpc-id,Values="$VPC" --query NetworkAcls 2>/dev/null)
if [ -z "$NACLS" ] || [ "$NACLS" = null ]; then v WARN 1.6 "could not read network ACLs (ec2:DescribeNetworkAcls): NACL checks skipped"
else
  nacl_of(){ jq -c --arg s "$1" '([.[]|select(any(.Associations[]?; .SubnetId==$s))][0]) // ([.[]|select(.IsDefault)][0])' <<<"$NACLS"; }
  # check <subnet> <egress> <port> <cidr> <what breaks>
  nchk(){ local nj r n; nj=$(nacl_of "$1"); r=$(nacl_dec "$nj" "$2" "$3" "$4"); set -- "$@" $r
    if [ "$6" = deny ]; then n=$(nacl_narrow "$nj" "$2" "$3" "$7")
      if [ -n "$n" ]; then v WARN 1.6 "subnet $1 NACL $(jq -r .NetworkAclId <<<"$nj") $( [ "$2" = true ] && echo out || echo in)bound port $3 only for $n (rule $7 denies the rest of $4): $5 for anyone else"
      else v FAIL 1.6 "BLOCKER: subnet $1 NACL $(jq -r .NetworkAclId <<<"$nj") denies $( [ "$2" = true ] && echo out || echo in)bound port $3 $( [ "$2" = true ] && echo to || echo from) $4 (rule $7): $5"; fi
      NBAD=1; fi; }
  NBAD=0; LBSUBS=$(awk -v s="$LB_SCHEME" 's=="internal"{if($3=="1")print $1;next} $2=="1"{print $1}' <<<"$TAGGED")
  USRC=0.0.0.0/0; [ "$LB_SCHEME" = internal ] && USRC=$VPCCIDR
  for sn in $LBSUBS; do
    nchk "$sn" false 443 "$USRC" "users can't reach our Envoy LB (HTTPS / JDBC / ODBC), though the LB and targets look healthy"
    nchk "$sn" false 5432 "$USRC" "PostgreSQL-wire clients can't reach our Envoy LB"
    nchk "$sn" true 33000 "$USRC" "replies to users (ephemeral ports 1024-65535) are dropped: connections hang"
  done
  for sn in $NSUB; do
    nchk "$sn" false 8443 "$VPCCIDR" "the LB can't reach Envoy pods (target port 8443): targets unhealthy"
    nchk "$sn" true 443 0.0.0.0/0 "our pods can't reach the control plane, registries, S3 (HTTPS out)"
    nchk "$sn" false 33000 0.0.0.0/0 "replies to our outbound HTTPS (ephemeral ports 1024-65535) are dropped: every download / API call times out"
  done
  [ "$NBAD" = 0 ] && v PASS 1.6 "subnet NACLs allow users in (443 / 5432) on the LB subnets, LB to Envoy and HTTPS egress + replies on node subnets"
fi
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
[ "${KOK:-0}" = 1 ] && sgp_check 1.6 "$K" "$VPCCIDR" e6operator ${DRYRUN_NS:-}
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
dnsfw_check 1.6 "$VPC" $(e6_hosts)
[ "${KOK:-0}" = 1 ] && coredns_check 1.6 "$K" $(e6_hosts)   # E6_ENV=prod|beta|dev picks the control-plane hosts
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
tsg_check 1.6 "$C" $($A ec2 describe-instances --filters "Name=tag:eks:cluster-name,Values=$C" Name=instance-state-name,Values=running --query 'Reservations[].Instances[].InstanceId' --output text 2>/dev/null; $A ec2 describe-instances --filters "Name=tag-key,Values=kubernetes.io/cluster/$C" Name=instance-state-name,Values=running --query 'Reservations[].Instances[].InstanceId' --output text 2>/dev/null)
HOP1=$($A ec2 describe-instances --filters "Name=tag:eks:cluster-name,Values=$C" Name=instance-state-name,Values=running --query 'Reservations[].Instances[?MetadataOptions.HttpPutResponseHopLimit==`1`].InstanceId' --output text 2>/dev/null | wc -w | tr -d ' ')
if [ "${HOP1:-0}" -gt 0 ]; then
  LBA=$($K -n kube-system get deploy aws-load-balancer-controller -o json 2>/dev/null | jq -r '.spec.template.spec.containers[0].args//[]|join(" ")')
  if [ -n "$LBA" ] && ! grep -q -- '--aws-vpc-id' <<<"$LBA"; then v WARN 1.6 "$HOP1 node(s) have IMDS hop limit 1 and the LB controller has no --aws-vpc-id / --aws-region: it can't read them from IMDS inside a pod and fails to start. Set both flags"
  else v INFO 1.6 "$HOP1 node(s) have IMDS hop limit 1: fine for us (our pods use Pod Identity + AWS_REGION; our own nodes use hop limit 2)"; fi
fi
NAT=$($A ec2 describe-route-tables --filters Name=vpc-id,Values="$VPC" --query 'RouteTables[].Routes[?DestinationCidrBlock==`0.0.0.0/0`].[NatGatewayId,GatewayId,TransitGatewayId]' --output text | tr '\t' '\n' | grep -vE '^None$' | sort -u | paste -sd' ' -)
EPS=$($A ec2 describe-vpc-endpoints --filters Name=vpc-id,Values="$VPC" --query 'VpcEndpoints[].ServiceName' --output text | tr '\t' ' ')
echo "default routes: ${NAT:-none}   VPC endpoints: ${EPS:-none}"
# S3 endpoint policy: its route (S3 prefix list) beats the NAT default route, so ALL same-region S3 traffic from the
# subnets goes through it. A policy limited to the customer's buckets denies our metadata bucket (and, for images mirrored
# to their ECR in this region, ECR's layer bucket prod-<region>-starport-layer-bucket).
for ep in $($A ec2 describe-vpc-endpoints --filters Name=vpc-id,Values="$VPC" Name=service-name,Values="com.amazonaws.$R.s3" --query 'VpcEndpoints[].VpcEndpointId' --output text); do
  POL=$($A ec2 describe-vpc-endpoints --vpc-endpoint-ids "$ep" --query 'VpcEndpoints[0].PolicyDocument' --output text)
  # statements as "effect|principal|actions|resources|hascondition"
  ST=$(jq -r '.Statement | (if type=="array" then . else [.] end)[] | [.Effect, ((.Principal | if type=="object" then (.AWS // "") else . end) | if type=="array" then join(",") else tostring end), ((.Action // .NotAction) | if type=="array" then join(",") else tostring end), ((.Resource // "") | if type=="array" then join(",") else tostring end), (if .Condition then "cond" else "" end)] | join("|")' <<<"$POL" 2>/dev/null)
  OPEN=$(awk -F'|' '$1=="Allow" && $2=="*" && ($3=="*" || $3 ~ /(^|,)s3:\*(,|$)/) && ($4=="*" || $4 ~ /(^|,)arn:aws:s3:::\*(,|$)/) && $5==""' <<<"$ST" | head -1)
  DENY=$(awk -F'|' '$1=="Deny"{print $4}' <<<"$ST" | paste -sd';' -)
  ALLOWED=$(awk -F'|' '$1=="Allow"{print $4}' <<<"$ST" | paste -sd',' - | cut -c1-200)
  OPENC=$(awk -F'|' '$1=="Allow" && $2=="*" && ($3=="*" || $3 ~ /(^|,)s3:\*(,|$)/) && ($4=="*" || $4 ~ /(^|,)arn:aws:s3:::\*(,|$)/) && $5=="cond"' <<<"$ST" | head -1)
  if [ -n "$OPEN" ]; then v PASS 1.6 "S3 endpoint $ep allows all buckets${DENY:+ (but denies: $DENY)}"
  elif [ -n "$OPENC" ] && [ -z "${METADATA_BUCKET:-}" ]; then v WARN 1.6 "S3 endpoint $ep allows all buckets only under a condition (e.g. aws:ResourceOrgID / PrincipalOrgID data perimeter): our metadata bucket (in this account) usually meets it, but the ECR layer bucket prod-$R-starport-layer-bucket does not; check the condition, or rerun with METADATA_BUCKET=<name>"
  else
    HIT=""; if [ -n "${METADATA_BUCKET:-}" ]; then
      set -f   # resources like "*" or "arn:aws:s3:::b/*" are patterns: don't let the shell expand them as file names
      while IFS='|' read -r eff pr act res cond; do
        [ "$eff" = Allow ] || continue
        # the statement must also allow the actions we use (all of s3, or at least object get / put)
        case ",$act," in *",*,"*|*",s3:*,"*|*",s3:Get*,"*) ;; *) [[ ",$act," == *",s3:GetObject,"* && ",$act," == *",s3:PutObject,"* ]] || continue;; esac
        for r in ${res//,/ }; do
          for want in "arn:aws:s3:::$METADATA_BUCKET" "arn:aws:s3:::$METADATA_BUCKET/x"; do [[ "$want" == $r ]] && HIT=1; done; done
      done <<<"$ST"; set +f; fi
    if [ -n "$HIT" ]; then v PASS 1.6 "S3 endpoint $ep is restricted but allows our metadata bucket $METADATA_BUCKET (allowed: $ALLOWED)"
    else v FAIL 1.6 "BLOCKER: S3 endpoint $ep policy only allows certain buckets ($ALLOWED): all S3 traffic from these subnets goes through it, so our metadata bucket${METADATA_BUCKET:+ $METADATA_BUCKET} gets AccessDenied (engine, console, usage stack); images mirrored to ECR in $R also need arn:aws:s3:::prod-$R-starport-layer-bucket/*. Add them to the policy${METADATA_BUCKET:-, or rerun with METADATA_BUCKET=<name> if it is already allowed}"; fi
  fi
done
[ -n "$NAT" ] && v PASS 1.6 "default route out: $NAT" || v WARN 1.6 "no default route (no NAT/IGW/TGW): only VPC endpoints ($EPS); 1.7 decides"

# routes alone don't prove egress: node security groups (stateful) can still block outbound 443
NODE_SG=$($A ec2 describe-instances --filters "Name=tag:eks:cluster-name,Values=$C" Name=instance-state-name,Values=running --query 'Reservations[].Instances[].NetworkInterfaces[].Groups[].GroupId' --output text | tr '\t' '\n' | sort -u | paste -sd' ' -)
# self-managed nodes don't carry eks:cluster-name: fall back to the kubernetes.io/cluster/<name> tag
[ -z "$NODE_SG" ] && NODE_SG=$($A ec2 describe-instances --filters "Name=tag-key,Values=kubernetes.io/cluster/$C" Name=instance-state-name,Values=running --query 'Reservations[].Instances[].NetworkInterfaces[].Groups[].GroupId' --output text | tr '\t' '\n' | sort -u | paste -sd' ' -)
[ -z "$NODE_SG" ] && v WARN 1.6 "no running nodes found by tag eks:cluster-name / kubernetes.io/cluster/$C: node security group checks (egress 443, webhook 9443) skipped"
if [ -n "$NODE_SG" ]; then
  RULES="Name=group-id,Values=$(echo $NODE_SG | tr ' ' ',')"
  OPEN=$($A ec2 describe-security-group-rules --filters "$RULES" --query 'SecurityGroupRules[?IsEgress && CidrIpv4==`0.0.0.0/0` && (IpProtocol==`"-1"` || (FromPort<=`443` && ToPort>=`443`))].GroupId' --output text)
  PLS=$($A ec2 describe-security-group-rules --filters "$RULES" --query 'SecurityGroupRules[?IsEgress && PrefixListId!=null].PrefixListId' --output text | tr '\t' ' ')
  if [ -n "$OPEN" ]; then v PASS 1.6 "node security groups allow outbound 443 to the internet ($NODE_SG)"
  else v WARN 1.6 "node security groups ($NODE_SG) don't allow outbound 443 to the internet${PLS:+ (only AWS prefix lists: $PLS)}: only VPC endpoints / proxy / allow-listed IPs work; 1.7 decides"; fi
  # the EKS control plane calls our operator's admission webhook on the pod's port 9443 (failurePolicy Fail):
  # the node security groups must let it in, from the control plane's security groups or the cluster subnets.
  # Our operator runs on the always-on nodes (not Karpenter's), so check each of those nodes' SG set.
  CPSG="$(jq -r '.resourcesVpcConfig.clusterSecurityGroupId // empty' <<<"$CL") $(jq -r '.resourcesVpcConfig.securityGroupIds[]?' <<<"$CL")"
  CSUBCIDR=$($A ec2 describe-subnets --subnet-ids $(jq -r '.resourcesVpcConfig.subnetIds|join(" ")' <<<"$CL") --query 'Subnets[].CidrBlock' --output text)
  ip2n(){ local IFS=.; set -- $1; echo $(( ($1<<24)+($2<<16)+($3<<8)+$4 )); }
  covers(){ local net=${1%/*} len=${1#*/} sub=${2%/*} slen=${2#*/} m; [ "$len" -le "$slen" ] || return 1
    m=$(( len==0 ? 0 : (0xFFFFFFFF << (32-len)) & 0xFFFFFFFF )); [ $(( $(ip2n "$net") & m )) -eq $(( $(ip2n "$sub") & m )) ]; }
  SETS=$($A ec2 describe-instances --filters "Name=tag:eks:cluster-name,Values=$C" Name=instance-state-name,Values=running \
    --query 'Reservations[].Instances[?!(Tags[?Key==`karpenter.sh/nodepool`])][].NetworkInterfaces[?Attachment.DeviceIndex==`0`][].[join(`,`,Groups[].GroupId)]' --output text | sort | uniq -c | awk '{print $2"|"$1}')
  WH_OK=""; WH_BAD=""
  for e in $SETS; do set_=${e%|*}; n=${e#*|}; ok=""
    RJ=$($A ec2 describe-security-group-rules --filters "Name=group-id,Values=$set_" --query 'SecurityGroupRules[?!IsEgress && (IpProtocol==`"-1"` || (IpProtocol==`tcp` && FromPort<=`9443` && ToPort>=`9443`))].[ReferencedGroupInfo.GroupId,CidrIpv4,SecurityGroupRuleId]' --output text)
    while read -r ref cidr rid; do [ -z "$rid" ] && continue
      if [ "$ref" != None ] && grep -qw "$ref" <<<"$CPSG"; then ok="$rid (from $ref)"; break; fi
      if [ "$cidr" != None ]; then for sc in $CSUBCIDR; do covers "$cidr" "$sc" && { ok="$rid ($cidr)"; break 2; }; done; fi
    done <<<"$RJ"
    [ -n "$ok" ] && WH_OK="$WH_OK $set_[$n node(s): $ok]" || WH_BAD="$WH_BAD $set_[$n node(s)]"
  done
  if [ -z "$SETS" ]; then v INFO 1.6 "no always-on nodes found: can't check the operator webhook port 9443"
  elif [ -z "$WH_OK" ]; then v FAIL 1.6 "BLOCKER: node security groups don't let the EKS control plane reach port 9443 (our operator's admission webhook):$WH_BAD. Every create/update of e6data objects fails after the 10 s webhook timeout, so resume / suspend / catalog changes break. Allow TCP 9443 inbound from the cluster security group ($(echo $CPSG | tr ' ' ','))"
  elif [ -n "$WH_BAD" ]; then v WARN 1.6 "some always-on nodes don't allow port 9443 from the EKS control plane:$WH_BAD; our operator's webhook fails if it lands there. Allow TCP 9443 from the cluster security group on those too"
  else v PASS 1.6 "node security groups let the EKS control plane reach our operator webhook (9443):$WH_OK"; fi
  # our images live in ECR us-east-1: an ECR VPC endpoint in another region doesn't reach it
  if [ "$R" != us-east-1 ] && grep -q "ecr.dkr" <<<"$EPS" && [ -z "$OPEN" ]; then
    v WARN 1.6 "ECR VPC endpoint is for $R, our images are in ECR us-east-1: needs internet/allow-list to us-east-1 ECR, or our images replicated to their registry"
  fi
fi

hr "1.7 Egress"
v INFO 1.7 "run egress-test.sh (one short-lived pod) for DNS + HTTPS from inside the cluster"

hr "1.8 Cloud account"
if [ "$KOK" = 1 ]; then
for x in customresourcedefinitions clusterroles clusterrolebindings namespaces validatingwebhookconfigurations mutatingwebhookconfigurations; do
  a=$($K auth can-i create "$x" 2>/dev/null); [ "$a" = yes ] || v FAIL 1.8 "deployer can't create $x"; done
v INFO 1.8 "kubectl can-i checked for CRDs, ClusterRoles, bindings, namespaces, webhooks"
# can't create cluster-scoped objects: name the EKS access entry scope (vendors often get namespace-scoped AmazonEKSAdminPolicy)
if [ "$($K auth can-i create customresourcedefinitions 2>/dev/null)" != yes ]; then
  CALLER=$(aws sts get-caller-identity --query Arn --output text 2>/dev/null); RN=$(sed -nE 's#.*:assumed-role/([^/]+)/.*#\1#p' <<<"$CALLER")
  PA=$( [ -n "$RN" ] && aws iam get-role --role-name "$RN" --query Role.Arn --output text 2>/dev/null || echo "$CALLER")
  AP=$($A eks list-associated-access-policies --cluster-name "$C" --principal-arn "$PA" 2>/dev/null | jq -r '[.associatedAccessPolicies[]?|"\(.policyArn|split("/")|last) (\(.accessScope.type)\(if .accessScope.type=="namespace" then ": "+(.accessScope.namespaces|join(",")) else "" end))"]|join(", ")')
  if [ -n "$AP" ]; then v FAIL 1.8 "BLOCKER: EKS access entry for $PA has $AP. Our install creates cluster-scoped objects (CRDs, ClusterRoles, webhooks, namespaces, Karpenter NodePools): it needs AmazonEKSClusterAdminPolicy with access scope type=cluster (at least for the install)"
  else v INFO 1.8 "no EKS access policies found for $PA (aws-auth ConfigMap / RBAC mapping, or no eks:ListAssociatedAccessPolicies): the can-i results above decide"; fi
fi
fi  # KOK
ARN=$(aws sts get-caller-identity --query Arn --output text)
ROLE_ARN=$(echo "$ARN" | sed -E 's#:sts::([0-9]+):assumed-role/([^/]+)/.*#:iam::\1:role/\2#')
# SSO / Control Tower roles live under a path (aws-reserved/sso.amazonaws.com/...) that the session ARN drops: look up the real ARN
case "$ARN" in *:assumed-role/*) RN=$(echo "$ARN" | sed -E 's#.*:assumed-role/([^/]+)/.*#\1#'); FULL=$(aws iam get-role --role-name "$RN" --query Role.Arn --output text 2>/dev/null) && [ -n "$FULL" ] && ROLE_ARN=$FULL;; esac
DEN=$(aws iam simulate-principal-policy --policy-source-arn "$ROLE_ARN" \
  --action-names iam:CreateRole iam:CreatePolicy iam:AttachRolePolicy iam:PassRole iam:CreateOpenIDConnectProvider eks:CreatePodIdentityAssociation eks:CreateAccessEntry eks:CreateAddon ec2:RunInstances ec2:CreateLaunchTemplate \
                 elasticloadbalancing:CreateLoadBalancer s3:CreateBucket kms:CreateKey sqs:CreateQueue events:PutRule \
  --query 'EvaluationResults[?EvalDecision!=`allowed`].[EvalActionName,EvalDecision]' --output text 2>&1)
echo "deployer: $ARN"
[ "$KOK" = 1 ] || v INFO 1.8 "kubectl permission checks skipped (no cluster access)"
if grep -qiE 'error occurred|AccessDenied|NoSuchEntity' <<<"$DEN"; then v WARN 1.8 "could not check deployer IAM (simulate-principal-policy failed: $(echo "$DEN" | grep -m1 -oE '\(([A-Za-z]+)\)' | tr -d '()')): needs iam:SimulatePrincipalPolicy and iam:GetRole on $ROLE_ARN"
else [ -z "$DEN" ] && v PASS 1.8 "deployer IAM allows what we create (IAM simulation; SCPs not visible from a member account)" || v FAIL 1.8 "deployer IAM denies: $(echo "$DEN" | tr '\t\n' ': ' )"; fi

# node role must pull our images from ECR 298655976287 (production node role: AmazonEC2ContainerRegistryReadOnly + cross-account pull)
NR=$(for ng in $NGS; do $A eks describe-nodegroup --cluster-name "$C" --nodegroup-name "$ng" --query nodegroup.nodeRole --output text; done | sort -u | head -1)
if [ -n "$NR" ]; then
  ND=$(aws iam simulate-principal-policy --policy-source-arn "$NR" --action-names ecr:BatchGetImage ecr:GetDownloadUrlForLayer \
        --resource-arns "arn:aws:ecr:us-east-1:298655976287:repository/e6-operator" --query 'EvaluationResults[?EvalDecision!=`allowed`].EvalActionName' --output text 2>&1)
  ND2=$(aws iam simulate-principal-policy --policy-source-arn "$NR" --action-names ecr:GetAuthorizationToken --query 'EvaluationResults[?EvalDecision!=`allowed`].EvalActionName' --output text 2>&1)
  [ -z "$ND$ND2" ] && v PASS 1.8 "node role ${NR##*/} can pull from our ECR (298655976287); e6data must also allow this account in the repository policy" || v FAIL 1.8 "node role ${NR##*/} can't pull from our ECR 298655976287: denied $ND $ND2 (add AmazonEC2ContainerRegistryReadOnly or a pull policy)"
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
