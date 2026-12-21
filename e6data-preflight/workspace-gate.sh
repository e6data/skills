# shellcheck shell=bash
# workspace-gate.sh: sourced by part2-aws.sh and part2-azure.sh after they read the NamespaceConfig.
#
# Part 2 checks a running workspace, so before any check:
#   1. Suspended workspace: run every check, but a FAIL or WARN that only happens because nothing is running
#      (pods Pending with no nodes, node pool limit 0, no Envoy, no healthy load balancer backend, no console
#      metrics) becomes a WARN that says so. Checks that don't need running pods (identity, permissions,
#      network rules, releases) still report real problems.
#   2. Active workspace that is still starting (pods being created, metadata services not made yet,
#      QueryRouter not Ready, load balancer not answering): wait until it is ready, up to
#      WAIT_READY_SECS (default 900; 0 = don't wait), checking every WAIT_POLL_SECS (default 20).
#      If it is still not ready then, check anyway and say so: the FAILs are then real findings.
#
# Uses from the caller: kc, v/INFO/WARN, tcp, NS, NSC, WS, SUMF, RESULTS_FILE.

# what is still starting, as one line ("" = ready)
gate_not_ready(){
  local out="" qr pods svc addr rm
  qr=$(kc -n "$NS" get queryrouters -o json 2>/dev/null | jq -r '[.items[]|.status.phase // "none"]|if length==0 then "none" else (map(select(.!="Ready"))|join(",")) end')
  [ -n "$qr" ] && out+=" QueryRouter($qr)"
  [ "$(kc -n "$NS" get metadataservices -o json 2>/dev/null | jq '.items|length')" -gt 0 ] 2>/dev/null || out+=" metadata-services(not created yet)"
  rm=$(kc -n "$NS" get releasemanagers -o json 2>/dev/null || echo '{"items":[]}')
  for c in engine-cluster engine-metadata; do
    jq -e --arg c "$c" '[.items[]|select(.metadata.labels["e6data.io/component"]==$c and .spec.deprecated!=true)]|length>0' <<<"$rm" >/dev/null || out+=" release($c not arrived)"
  done
  # pods still being created: Pending, or a container still creating / initializing (a crash loop is not "starting")
  pods=$(kc -n "$NS" get pods -o json 2>/dev/null | jq -r '[.items[]
      | select(.status.phase=="Pending" or any(.status.containerStatuses[]?, .status.initContainerStatuses[]?;
               (.state.waiting.reason // "") | test("^(ContainerCreating|PodInitializing)$")))
      | .metadata.name] | if length==0 then "" else "\(length) pod(s) starting: \(.[0:3]|join(", "))\(if length>3 then ", ..." else "" end)" end')
  [ -n "$pods" ] && out+=" $pods"
  svc=$(kc -n "$NS" get svc -o json 2>/dev/null | jq -c '[.items[]|select(.spec.type=="LoadBalancer")][0] // empty')
  addr=$(jq -r '.status.loadBalancer.ingress[0].hostname // .status.loadBalancer.ingress[0].ip // empty' <<<"${svc:-"{}"}")
  if [ -z "$svc" ]; then out+=" load-balancer(not created yet)"
  elif [ -z "$addr" ]; then out+=" load-balancer(no address yet)"
  elif ! tcp "$addr" 443 5 2>/dev/null; then out+=" load-balancer($addr:443 not answering)"; fi
  echo "${out# }"
}

workspace_gate(){
  local susp nr start waited max=${WAIT_READY_SECS:-900} poll=${WAIT_POLL_SECS:-20}
  susp=$(jq -r 'if .spec.suspended==true then "True" else ([.status.conditions[]?|select(.type=="WorkspaceSuspended")|.status][0] // "False") end' <<<"$NSC")
  if [ "$susp" = True ]; then
    WARN 2.0 "workspace $WS is suspended: after deployment, resume (enable) it in the e6data console and run this again for a full result. Until then, checks that need its pods running are marked 'because the workspace is suspended'; the other results are real"
    # results that only come from nothing running while suspended
    GATE_SUSP_RE='Pending [0-9]+s: 0/[0-9]+ nodes are available|phase (Deploying|Suspended|Suspending)|is (Degraded|Suspended|Suspending)|not ready|limits\.cpu=0|no Running Envoy|no backend answers|connection timed out from here|no healthy targets|not reachable from here|not answering|console.s health metrics|no console metrics'
    v(){
      if [ "$1" = FAIL ] || [ "$1" = WARN ]; then
        if grep -qE "$GATE_SUSP_RE" <<<"$3"; then set -- WARN "$2" "$3 (because the workspace is suspended: resume it and run again)"; fi
      fi
      printf '%-5s %-4s %s\n' "$1" "$2" "$3"; printf '%s %s %s\n' "$1" "$2" "$3" >>"$SUMF"; }
    return 0
  fi
  start=$SECONDS; nr=$(gate_not_ready)
  while [ -n "$nr" ]; do
    waited=$((SECONDS - start))
    if [ "$max" -le 0 ] || [ "$waited" -ge "$max" ]; then
      WARN 2.0 "workspace still not ready after ${waited}s ($nr): checking anyway. FAILs about these may only mean it is still starting; run again once it is ready (WAIT_READY_SECS sets how long to wait)"
      return 0
    fi
    echo "   waiting for the workspace to be ready (${waited}s of ${max}s): $nr" >&2
    sleep "$poll"; nr=$(gate_not_ready)
  done
  waited=$((SECONDS - start))
  if [ "$waited" -gt 0 ]; then INFO 2.0 "workspace is active and ready (waited ${waited}s for it to finish starting)"
  else INFO 2.0 "workspace is active and ready"; fi
}
