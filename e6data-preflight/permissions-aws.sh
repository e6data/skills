#!/usr/bin/env bash
# Can the identity you're signed in as install e6data on AWS? Works before any cluster exists.
# Read-only: IAM policy simulation (identity policies, permissions boundary and SCPs). Nothing is created.
# Usage: permissions-aws.sh <region> [cluster] [workspace]
#   cluster    the EKS cluster you have, or the name you will give the new one
#   workspace  the workspace name you will use
# The lists follow the docs: "Permissions reference" (Installer) and the commands in the install steps.
# Names matter: a policy can allow only certain names (role/my-prefix-*), so each action is tested on the names
# the install steps use, never on "*" (that would report a correctly scoped policy as denied).
set -u
R=${1:?region}; C=${2:-}; W=${3:-}
export AWS_RETRY_MODE=standard AWS_MAX_ATTEMPTS=6 AWS_PAGER=""
DOCS=https://docs.e6data.com/platform/deploy/aws-cloudprem/permissions-reference
SUM=()
hr(){ printf '\n===== %s =====\n' "$1"; }
v(){ printf '[%s] %s: %s\n' "$1" "$2" "$3"; SUM+=("$1|$2|$3"); }
finish(){
  [ -n "${RESULTS_FILE:-}" ] && printf '%s\n' "${SUM[@]}" >"$RESULTS_FILE"
  if [ -z "${E6_PART1:-}" ]; then
    printf '\nPASS=%s WARN=%s FAIL=%s INFO=%s\n' \
      "$(printf '%s\n' "${SUM[@]}" | grep -c '^PASS')" "$(printf '%s\n' "${SUM[@]}" | grep -c '^WARN')" \
      "$(printf '%s\n' "${SUM[@]}" | grep -c '^FAIL')" "$(printf '%s\n' "${SUM[@]}" | grep -c '^INFO')"
  fi
  printf '%s\n' "${SUM[@]}" | grep -q '^FAIL' && exit 1
  exit 0
}
T=$(mktemp -d "${TMPDIR:-/tmp}/e6-perm.XXXXXX"); trap 'rm -rf "$T"' EXIT

hr "1.8 Install permissions (AWS)"
ARN=$(aws sts get-caller-identity --query Arn --output text 2>"$T/err") || {
  v FAIL 1.8 "not signed in to AWS: $(grep . "$T/err" | tail -1 | cut -c1-200)"; finish; }
PART=$(cut -d: -f2 <<<"$ARN"); ACCT=$(cut -d: -f5 <<<"$ARN")
echo "signed in as: $ARN  region: $R"

# ---------- new or existing cluster ----------
STATE=new
if [ -n "$C" ]; then
  if aws eks describe-cluster --region "$R" --name "$C" --query cluster.name --output text >/dev/null 2>"$T/err"; then STATE=existing
  elif ! grep -q ResourceNotFoundException "$T/err"; then
    v WARN 1.8 "could not look up cluster $C ($(grep -oE '\([A-Za-z]+\)' "$T/err" | head -1 | tr -d '()')): checked the permissions for a new cluster"
  fi
fi
SAMPLE=""
[ -n "$C" ] || { C=e6data-cluster; SAMPLE="--cluster"; }
[ -n "$W" ] || { W=e6data; SAMPLE="${SAMPLE:+$SAMPLE and }--workspace"; }
if [ "$STATE" = new ]; then echo "checking: a new cluster ($C) and a workspace ($W)"
else echo "checking: a workspace ($W) on the existing cluster $C"; fi

# ---------- who to simulate ----------
case "$ARN" in
  *:root) v WARN 1.8 "signed in as the account's root user: its permissions can't be checked, and AWS advises against using it. Sign in as the IAM user or role that will run the install"; finish ;;
  *:assumed-role/*)
    RN=$(sed -E 's#.*:assumed-role/([^/]+)/.*#\1#' <<<"$ARN")
    # the session ARN drops the role's path (SSO roles have one), so look the role up
    WHO=$(aws iam get-role --role-name "$RN" --query Role.Arn --output text 2>/dev/null) && [ -n "$WHO" ] || WHO="arn:$PART:iam::$ACCT:role/$RN" ;;
  *:user/*) WHO=$ARN ;;
  *) v WARN 1.8 "can't check this kind of identity ($ARN). Sign in as an IAM user or role, or compare its policy with $DOCS"; finish ;;
esac

# ---------- what the install needs ----------
# tier|area|action|resource|service the role is passed to
#   W: every install (the workspace)   K: cluster parts a prepared cluster already has   N: only for a new cluster
iam="arn:$PART:iam::$ACCT"; eks="arn:$PART:eks:$R:$ACCT"; ec2="arn:$PART:ec2:$R:$ACCT"
need(){ local tier=$1 area=$2 res=$3 svc=$4 a; shift 4; for a in "$@"; do printf '%s|%s|%s|%s|%s\n' "$tier" "$area" "$a" "$res" "$svc"; done; }
{
  for x in engine console app; do
    need W "workspace roles" "$iam:role/$W-$x-role" "" iam:CreateRole iam:GetRole iam:PutRolePolicy iam:TagRole
    need W "workspace roles" "$iam:role/$W-$x-role" pods.eks.amazonaws.com iam:PassRole
  done
  need W "metadata bucket" "arn:$PART:s3:::e6-$W-metadata" "" s3:CreateBucket s3:ListBucket s3:PutBucketTagging \
    s3:PutBucketPublicAccessBlock s3:PutBucketVersioning s3:PutEncryptionConfiguration s3:PutBucketPolicy s3:GetBucketPolicy
  need W "Pod Identity associations" "$eks:cluster/$C" "" eks:ListPodIdentityAssociations eks:CreatePodIdentityAssociation
  need W "Pod Identity associations" "$eks:podidentityassociation/$C/a-example" "" eks:DescribePodIdentityAssociation eks:TagResource

  for x in node karpenter alb-controller ebs-csi-driver; do need K "cluster roles" "$iam:role/$C-$x-role" "" iam:CreateRole iam:GetRole iam:TagRole; done
  for x in karpenter alb-controller; do need K "cluster roles" "$iam:role/$C-$x-role" "" iam:PutRolePolicy; done
  for x in node ebs-csi-driver; do need K "cluster roles" "$iam:role/$C-$x-role" "" iam:AttachRolePolicy; done
  for x in karpenter alb-controller ebs-csi-driver; do need K "cluster roles" "$iam:role/$C-$x-role" pods.eks.amazonaws.com iam:PassRole; done
  need K "cluster roles" "$iam:role/$C-node-role" ec2.amazonaws.com iam:PassRole
  need K "cluster roles" "$iam:instance-profile/$C-karpenter" "" iam:CreateInstanceProfile iam:AddRoleToInstanceProfile
  need K "cluster OIDC provider" "$iam:oidc-provider/oidc.eks.$R.amazonaws.com/id/EXAMPLE" "" iam:CreateOpenIDConnectProvider iam:TagOpenIDConnectProvider
  need K "Karpenter queue and event rules" "arn:$PART:sqs:$R:$ACCT:$C-karpenter" "" sqs:CreateQueue sqs:GetQueueAttributes sqs:SetQueueAttributes sqs:TagQueue
  need K "Karpenter queue and event rules" "arn:$PART:events:$R:$ACCT:rule/$C-karpenter-health" "" events:PutRule events:PutTargets
  need K "cluster add-ons and access" "$eks:cluster/$C" "" eks:CreateAddon eks:CreateAccessEntry
  need K "cluster add-ons and access" "$ec2:subnet/subnet-example" "" ec2:CreateTags
  need K "cluster add-ons and access" "$ec2:security-group/sg-example" "" ec2:CreateTags

  if [ "$STATE" = new ]; then
    need N "network (VPC, subnets, NAT gateway)" "$ec2:vpc/*" "" ec2:CreateVpc ec2:ModifyVpcAttribute
    need N "network (VPC, subnets, NAT gateway)" "$ec2:subnet/*" "" ec2:CreateSubnet
    need N "network (VPC, subnets, NAT gateway)" "$ec2:internet-gateway/*" "" ec2:CreateInternetGateway ec2:AttachInternetGateway
    need N "network (VPC, subnets, NAT gateway)" "$ec2:elastic-ip/*" "" ec2:AllocateAddress
    need N "network (VPC, subnets, NAT gateway)" "$ec2:natgateway/*" "" ec2:CreateNatGateway
    need N "network (VPC, subnets, NAT gateway)" "$ec2:route-table/*" "" ec2:CreateRouteTable ec2:CreateRoute ec2:AssociateRouteTable
    need N "network (VPC, subnets, NAT gateway)" "$ec2:vpc-endpoint/*" "" ec2:CreateVpcEndpoint
    need N "network (VPC, subnets, NAT gateway)" "*" "" ec2:DescribeAvailabilityZones ec2:DescribeNatGateways ec2:DescribeSubnets
    need N "EKS cluster and system nodes" "*" "" eks:CreateCluster   # AWS has no resource scope for this action
    need N "EKS cluster and system nodes" "$eks:cluster/$C" "" eks:DescribeCluster eks:CreateNodegroup
    need N "EKS cluster and system nodes" "$eks:nodegroup/$C/example/example" "" eks:DescribeNodegroup
    need N "cluster roles" "$iam:role/$C-cluster-role" "" iam:CreateRole iam:GetRole iam:TagRole iam:AttachRolePolicy
    need N "cluster roles" "$iam:role/$C-cluster-role" eks.amazonaws.com iam:PassRole
    need N "cluster roles" "$iam:role/$C-node-role" eks.amazonaws.com iam:PassRole
    need N "cluster roles" "$iam:instance-profile/$C-node-profile" "" iam:CreateInstanceProfile iam:AddRoleToInstanceProfile
  fi
} >"$T/need"

# ---------- simulate ----------
# One call per AWS service and passed-to service ("*" goes in its own call: AWS refuses it next to real ARNs):
# every action on every resource of the group, then keep the pairs we need.
simulate(){ # <file of need lines> <out json> [extra context entry]
  local svc=$1 out=$2 key=$3 extra=${4:-} reg=$R p ctx
  case "$key" in iam*) reg=us-east-1 ;; esac   # IAM is a global service: its calls carry us-east-1
  ctx=("ContextKeyName=aws:RequestedRegion,ContextKeyValues=$reg,ContextKeyType=string")
  p=$(cut -d'|' -f5 "$svc" | head -1); [ -n "$p" ] && ctx+=("ContextKeyName=iam:PassedToService,ContextKeyValues=$p,ContextKeyType=string")
  [ -n "$extra" ] && ctx+=("$extra")
  # shellcheck disable=SC2046  # actions and ARNs have no spaces; "*" must not be expanded, hence set -f
  ( set -f; aws iam simulate-principal-policy --policy-source-arn "$WHO" --output json \
      --action-names $(cut -d'|' -f3 "$svc" | sort -u) --resource-arns $(cut -d'|' -f4 "$svc" | sort -u) \
      --context-entries "${ctx[@]}" ) >"$out" 2>"$out.err"
}
decide(){ # <file of need lines> <json> -> tier|area|action|resource|reason for each denied pair
  jq -r --rawfile need "$1" '
    [.EvaluationResults[] as $e | ($e.ResourceSpecificResults // []) as $rs
      | if ($rs|length) > 0 then $rs[] | {a:$e.EvalActionName, r:.EvalResourceName, d:.EvalResourceDecision, b:(.PermissionsBoundaryDecisionDetail // $e.PermissionsBoundaryDecisionDetail), o:$e.OrganizationsDecisionDetail}
        else {a:$e.EvalActionName, r:$e.EvalResourceName, d:$e.EvalDecision, b:$e.PermissionsBoundaryDecisionDetail, o:$e.OrganizationsDecisionDetail} end] as $res
    | $need | split("\n")[] | select(length>0) | split("|") as $n
    | ([$res[] | select(.a==$n[2] and .r==$n[3])][0]) as $x
    | select($x == null or $x.d != "allowed")
    | [$n[0], $n[1], $n[2], $n[3],
       (if $x == null then "not answered"
        elif $x.o.AllowedByOrganizations == false then "blocked by your organization (SCP)"
        elif $x.b.AllowedByPermissionsBoundary == false then "blocked by the permissions boundary"
        elif $x.d == "explicitDeny" then "explicitly denied by a policy"
        else "missing" end)] | join("|")' "$2"
}
awk -F'|' -v t="$T" '{split($3,s,":"); k=s[1] "-" $5 ($4=="*"?"any":""); gsub(/[^a-z0-9-]/,"_",k); print > (t "/g." k)}' "$T/need"
for g in "$T"/g.*; do simulate "$g" "$T/out.${g##*/g.}" "${g##*/g.}" & done; wait
for g in "$T"/g.*; do
  o="$T/out.${g##*/g.}"
  if ! jq -e .EvaluationResults "$o" >/dev/null 2>&1; then
    why=$(grep . "$o.err" | tail -1 | sed 's/^An error occurred //' | cut -c1-200)
    case "$why" in
      *AccessDenied*|*NoSuchEntity*) v WARN 1.8 "permissions not checked: checking them needs iam:SimulatePrincipalPolicy and iam:GetRole on $WHO, which you don't have. Ask your AWS admin to run this check for that identity, or to compare its policy with $DOCS" ;;
      *) v WARN 1.8 "permissions not checked: the policy simulation failed: ${why:-no answer}. Run it again, or compare your policy with $DOCS" ;;
    esac
    finish
  fi
  decide "$g" "$o" >"$T/deny.${g##*/g.}"
  # A policy can require MFA. The simulation doesn't know how you signed in, so ask again as if you had used it.
  if [ -s "$T/deny.${g##*/g.}" ] && simulate "$g" "$o.mfa" "${g##*/g.}" "ContextKeyName=aws:MultiFactorAuthPresent,ContextKeyValues=true,ContextKeyType=boolean"; then
    decide "$g" "$o.mfa" >"$T/still"
    grep -vxFf "$T/still" "$T/deny.${g##*/g.}" >>"$T/mfa"; mv "$T/still" "$T/deny.${g##*/g.}"
  fi
done
cat "$T"/deny.* >"$T/deny"

# ---------- verdicts, one line per area ----------
names(){ # deny lines on stdin -> "iam:CreateRole, iam:PassRole (missing) on role/x, role/y"
  awk -F'|' '{a=$3; r=$4; sub(/^arn:[^:]*:[^:]*:[^:]*:[^:]*:/,"",r)
      if(!((a,$5) in s)){s[a,$5]=1; if(!($5 in w)){w[$5]=1; o[++k]=$5} l[$5]=l[$5] (l[$5]?", ":"") a}
      if(r!="*" && !(r in q)){q[r]=1; n++; if(n<=3) rs=rs (rs?", ":"") r}}
    END{for(i=1;i<=k;i++) m=m (m?"; ":"") o[i] ": " l[o[i]]; printf "%s%s%s", m, (rs?" (on " rs:""), (rs?(n>3?" and " n-3 " more)":")"):"")}'
}
cut -d'|' -f2 "$T/need" | awk '!s[$0]++' >"$T/areas"
LATER=""
while IFS= read -r area; do
  grep -F "|$area|" "$T/deny" >"$T/d" || true
  if [ ! -s "$T/d" ]; then v PASS 1.8 "$area: allowed"
  elif [ "$STATE" = existing ] && ! grep -q '^W|' "$T/d"; then LATER="${LATER:+$LATER, }$area"
  else v FAIL 1.8 "$area: $(names <"$T/d")"; fi
done <"$T/areas"
[ -n "$LATER" ] && v WARN 1.8 "can't create: $LATER. Needed only if your cluster doesn't have them yet: $(grep -v '^W|' "$T/deny" | cut -d'|' -f3 | sort -u | paste -sd, - | sed 's/,/, /g')"
[ -s "$T/mfa" ] 2>/dev/null && v WARN 1.8 "allowed only when you sign in with MFA: $(cut -d'|' -f3 "$T/mfa" | sort -u | head -5 | paste -sd, - | sed 's/,/, /g')$( [ "$(cut -d'|' -f3 "$T/mfa" | sort -u | wc -l)" -gt 5 ] && echo " and others"). If you did, ignore this line"

# The first EKS cluster in an account makes AWS create its service-linked role, on the caller's permission.
if [ "$STATE" = new ]; then
  SLR="$iam:role/aws-service-role/eks.amazonaws.com/AWSServiceRoleForAmazonEKS"
  aws iam get-role --role-name AWSServiceRoleForAmazonEKS --query Role.Arn --output text >/dev/null 2>"$T/err"; rc=$?
  if [ $rc != 0 ]; then
    d=$(aws iam simulate-principal-policy --policy-source-arn "$WHO" --action-names iam:CreateServiceLinkedRole --resource-arns "$SLR" \
          --context-entries ContextKeyName=iam:AWSServiceName,ContextKeyValues=eks.amazonaws.com,ContextKeyType=string \
          --query 'EvaluationResults[0].EvalDecision' --output text 2>/dev/null)
    if [ "$d" = allowed ]; then v PASS 1.8 "EKS service-linked role: allowed"
    elif grep -q NoSuchEntity "$T/err"; then v FAIL 1.8 "EKS service-linked role: missing: iam:CreateServiceLinkedRole. This account has no EKS cluster yet, and AWS creates this role with the first one"
    else v WARN 1.8 "EKS service-linked role: missing: iam:CreateServiceLinkedRole. Needed only if this is the account's first EKS cluster"; fi
  fi
fi

if grep -q . "$T/deny"; then
  echo "How to fix: ask your AWS admin to add the actions above. Full list with scopes: $DOCS"
  grep -q '|workspace roles|' "$T/deny" && echo "If your identity team creates the roles for you, only iam:PassRole and iam:GetRole on them are needed."
  [ -n "$SAMPLE" ] && echo "Tested with example names (roles $W-engine-role and $C-node-role, bucket e6-$W-metadata). If your policy allows only certain names, add $SAMPLE with the names you will use."
fi
v INFO 1.8 "not checked: DNS changes (route53:ChangeResourceRecordSets on your zone, if the zone is in Route 53), resource control policies, and session policies"
finish
