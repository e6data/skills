#!/usr/bin/env bash
# Can the identity you're signed in as install e6data on Azure? Works before any cluster exists.
# Read-only: asks Azure for your own effective permissions (roles, groups and custom roles included). Nothing is created.
# Usage: permissions-azure.sh [resource-group] [cluster]     (az logged in; SUB=<id> for another subscription)
#   resource-group  the one you have, or will create
#   cluster         the AKS cluster you have, or the name you will give the new one
# The lists follow the docs: "Permissions reference" (Installer) and the commands in the install steps.
set -u
G=${1:-}; C=${2:-}
DOCS=https://docs.e6data.com/platform/deploy/azure-cloudprem/permissions-reference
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

hr "1.8 Install permissions (Azure)"
ACC=$(az account show ${SUB:+--subscription "$SUB"} -o json 2>"$T/err") || {
  v FAIL 1.8 "not signed in to Azure, or no access to the subscription: $(grep . "$T/err" | tail -1 | cut -c1-200)"; finish; }
SUB=$(jq -r .id <<<"$ACC"); S="/subscriptions/$SUB"
echo "signed in as: $(jq -r .user.name <<<"$ACC")  subscription: $(jq -r .name <<<"$ACC") ($SUB)"

# ---------- what exists already ----------
STATE=new; RGID=""; NRG=""
if [ -n "$G" ] && az group show --subscription "$SUB" -n "$G" --query id -o tsv >/dev/null 2>&1; then
  RGID="$S/resourceGroups/$G"
  if [ -n "$C" ] && NRG=$(az aks show --subscription "$SUB" -g "$G" -n "$C" --query nodeResourceGroup -o tsv 2>/dev/null) && [ -n "$NRG" ]; then STATE=existing; fi
fi
if [ "$STATE" = new ]; then echo "checking: a new cluster in $( [ -n "$RGID" ] && echo "the existing resource group $G" || echo "a new resource group")"
else echo "checking: a workspace on the existing cluster $C"; fi

# ---------- your effective permissions at a scope ----------
perms(){ # <scope> <out>
  az rest --method get --url "https://management.azure.com$1/providers/Microsoft.Authorization/permissions?api-version=2022-04-01" \
    -o json >"$2" 2>"$2.err" && jq -e '.value' "$2" >/dev/null 2>&1
}
# <perms file> <action>... -> the actions that are not allowed, then "?action" for those allowed only under a condition.
# Azure rule: allowed when one role allows it and that same role doesn't exclude it (notActions).
missing(){
  local f=$1; shift
  jq -r '
    def m($a): any(.[]?; . as $p | $a | test("^" + ($p | gsub("(?<c>[.+?^${}()|\\[\\]\\\\])"; "\\\(.c)") | gsub("\\*"; ".*")) + "$"; "i"));
    .value as $r | $ARGS.positional[] as $a
    | [$r[] | select((.actions | m($a)) and ((.notActions | m($a)) | not))] as $ok
    | if ($ok|length) == 0 then $a elif all($ok[]; (.condition // "") != "") then "?" + $a else empty end' "$f" --args "$@"
}
perms "$S" "$T/sub" & [ -n "$RGID" ] && { perms "$RGID" "$T/rg" & }
[ -n "$NRG" ] && { perms "$S/resourceGroups/$NRG" "$T/nrg" & }
az provider list --subscription "$SUB" --query '[].{n:namespace,s:registrationState}' -o json >"$T/rp" 2>/dev/null &
wait
AT=$T/sub; [ -n "$RGID" ] && AT=$T/rg      # where the cluster's resources go
WHERE="the subscription"; [ -n "$RGID" ] && WHERE="resource group $G"
if ! jq -e .value "$AT" >/dev/null 2>&1; then
  v WARN 1.8 "permissions not checked: Azure didn't return your permissions on $WHERE ($(grep -oE '\([A-Za-z]+\)|Forbidden' "$AT.err" | head -1 | tr -d '()')). Ask your Azure admin to compare your roles with $DOCS"
  finish
fi

BAD=""
area(){ # <verdict when missing> <label> <note> <perms file> <scope text> <action>...
  local verdict=$1 label=$2 note=$3 f=$4 where=$5 out cond; shift 5
  out=$(missing "$f" "$@"); cond=$(grep '^?' <<<"$out" | tr -d '?' | paste -sd, - | sed 's/,/, /g'); out=$(grep -v '^?' <<<"$out" | grep . | paste -sd, - | sed 's/,/, /g')
  if [ -n "$out" ]; then BAD=1; v "$verdict" 1.8 "$label: missing on $where: $out${note:+. $note}"
  elif [ -n "$cond" ]; then v WARN 1.8 "$label: allowed on $where only under a condition on your role assignment ($cond). Check that the condition allows the roles the install assigns: $DOCS"
  else v PASS 1.8 "$label: allowed"; fi
}
N=Microsoft.Network; K=Microsoft.ContainerService; I=Microsoft.ManagedIdentity; ST=Microsoft.Storage
RA=Microsoft.Authorization/roleAssignments/write

# ---------- every install ----------
area FAIL "workspace identity" "" "$AT" "$WHERE" $I/userAssignedIdentities/write $I/userAssignedIdentities/federatedIdentityCredentials/write
area FAIL "metadata storage account" "" "$AT" "$WHERE" $ST/storageAccounts/write $ST/storageAccounts/blobServices/containers/write
area FAIL "role assignments" "Contributor alone can't assign roles: you need Owner, or Contributor plus User Access Administrator" "$AT" "$WHERE" $RA

# ---------- the cluster ----------
VERD=FAIL; NOTE=""
[ "$STATE" = existing ] && { VERD=WARN; NOTE="Needed only if the cluster needs a change (OIDC issuer, workload identity, node pools)"; }
[ -z "$RGID" ] && area FAIL "resource group" "Or ask your admin to create it and give you Owner on it, then add --resource-group <name>" "$T/sub" "the subscription" Microsoft.Resources/subscriptions/resourceGroups/write
[ "$STATE" = new ] && area FAIL "network (VNet, subnet, NAT gateway)" "" "$AT" "$WHERE" $N/virtualNetworks/write $N/virtualNetworks/subnets/write \
  $N/virtualNetworks/subnets/join/action $N/publicIPAddresses/write $N/publicIPAddresses/join/action $N/natGateways/write $N/natGateways/join/action
area $VERD "AKS cluster and node pools" "$NOTE" "$AT" "$WHERE" $K/managedClusters/write $K/managedClusters/agentPools/write $K/managedClusters/listClusterUserCredential/action

# Karpenter's identity gets roles on the node resource group, which AKS creates next to yours: rights on your
# resource group don't reach it. The data-lake step assigns a role on your data storage account.
if [ "$STATE" = existing ]; then
  if jq -e .value "$T/nrg" >/dev/null 2>&1; then
    area WARN "role assignments for Karpenter" "Needed only if Karpenter isn't set up yet" "$T/nrg" "the node resource group $NRG" $RA
  else v WARN 1.8 "role assignments for Karpenter: could not read your permissions on the node resource group $NRG. Needed only if Karpenter isn't set up yet"; fi
elif [ -n "$RGID" ] && [ -z "$(missing "$AT" $RA | grep -v '^?')" ]; then
  if ! jq -e .value "$T/sub" >/dev/null 2>&1 || [ -n "$(missing "$T/sub" $RA | grep -v '^?')" ]; then
    BAD=1; v WARN 1.8 "role assignments outside $G: you can assign roles in $G but not on the whole subscription. The Karpenter step assigns roles on the cluster's node resource group (AKS creates it), and the data step on your data storage account: you need role-assignment rights there too"
  fi
fi

# ---------- resource providers (part 1 has its own check) ----------
if [ -n "${E6_PART1:-}" ]; then :
elif jq -e 'length>0' "$T/rp" >/dev/null 2>&1; then
  OFF=$(for p in $K $N $ST $I Microsoft.Compute; do jq -r --arg p "$p" 'if any(.[]; .n==$p and .s=="Registered") then empty else $p end' "$T/rp"; done)
  if [ -z "$OFF" ]; then v PASS 1.8 "resource providers: registered"
  else
    # shellcheck disable=SC2046,SC2086  # namespaces have no spaces
    NO=$( { jq -e .value "$T/sub" >/dev/null 2>&1 && missing "$T/sub" $(for p in $OFF; do echo "$p/register/action"; done) | grep -v '^?'; } || true)
    BAD=1; v FAIL 1.8 "resource providers not registered: $(paste -sd, - <<<"$OFF" | sed 's/,/, /g'). Run az provider register --namespace <name> for each$( [ -n "$NO" ] && echo " (your identity can't: ask your Azure admin)")"
  fi
else v WARN 1.8 "resource providers: could not read their state in this subscription"; fi

[ -n "$BAD" ] && echo "How to fix: ask your Azure admin for Owner, or Contributor plus User Access Administrator. Full list with scopes: $DOCS"
v INFO 1.8 "not checked: DNS changes (DNS Zone Contributor on your zone), Azure Policy, resource locks and deny assignments"
finish
