#!/usr/bin/env bash
# 1.7 Egress: one short-lived pod in the customer's cluster; DNS + HTTPS to what e6data needs. Deleted after.
# Usage: egress-test.sh <region|azure-location> [namespace]   (CLOUD=aws default, or CLOUD=azure)
#   env IMAGE      image with curl + nslookup (default curlimages/curl 8.11.1, pinned by digest; use their registry/mirror if Docker Hub is blocked)
#       POD_LABELS labels required by their policies (e.g. team=data)
#       E6_ENV     prod (default) | beta | dev: which e6data control plane / monitoring endpoints to test
#       E6_ENDPOINTS  override the whole host list
#       EXTRA_HOSTS   hosts added to the list (e.g. a monitoring endpoint)
#       TOLERATIONS   JSON array of tolerations, NODE_SELECTOR JSON object: where the test pod runs (all nodes tainted?)
#       EXPECT_ISSUER_RE  regex of normal public CA issuers (TLS interception shows another issuer)
set -u
R=${1:?region}; NS=${2:-default}
IMAGE=${IMAGE:-docker.io/curlimages/curl:8.11.1@sha256:c1fe1679c34d9784c1b0d1e5f62ac0a79fca01fb6377cdd33e90473c6f9f9a69}; POD_LABELS=${POD_LABELS:-}; CA_BUNDLE=${CA_BUNDLE:-}; PROXY=${PROXY:-}   # CA_BUNDLE=<their CA pem> to check our pods work once we trust it; PROXY=http://proxy:port to test through their proxy
POD=e6-preflight-egress-$RANDOM
if ! KE=$(kubectl --request-timeout=10s get --raw /version 2>&1 >/dev/null); then   # exit code only: plugin warnings on stderr are fine
  echo "[FAIL] 1.7: can't start the test pod: Kubernetes API not usable from here ($(echo "$KE" | head -1 | cut -c1-120)). Run from inside the VPC / with cluster access"; exit 1
fi
# what e6data reaches (e6data's install): control plane, releases CDN, monitoring, our ECR, AWS APIs, chart/image registries, ACME
# what e6data reaches,
E6_ENV=${E6_ENV:-prod}; CLOUD=${CLOUD:-aws}
case "$CLOUD:$E6_ENV" in
  aws:prod)   E6="app.e6.run olly.e6.run" ;;
  azure:prod) E6="app.e6.run olly.e6azure.com" ;;
  *) echo "CLOUD must be aws|azure, E6_ENV prod"; exit 2 ;;
esac
# releases CDN, image registries we pull from, cloud APIs, chart/image registries for base installs, ACME
if [ "$CLOUD" = azure ]; then   # R = Azure location
  T=${E6_ENDPOINTS:-"$E6 assets.e6.run e6labs.azurecr.io management.azure.com login.microsoftonline.com mcr.microsoft.com $R.dp.kubernetesconfiguration.azure.com quay.io acme-v02.api.letsencrypt.org"}
else
  T=${E6_ENDPOINTS:-"$E6 assets.e6.run 298655976287.dkr.ecr.us-east-1.amazonaws.com api.ecr.us-east-1.amazonaws.com sts.$R.amazonaws.com s3.$R.amazonaws.com ec2.$R.amazonaws.com eks.$R.amazonaws.com public.ecr.aws quay.io acme-v02.api.letsencrypt.org"}
fi
T="$T ${EXTRA_HOSTS:-}"
# wait first: VPC CNI network policy 'standard' mode allows a new pod's traffic until its policy is applied
SETTLE=${SETTLE:-25}
S='sleep '"$SETTLE"'; for h in '"$T"'; do
  d=$(nslookup $h >/dev/null 2>&1 && echo dns-ok || echo DNS-FAIL)
  o=$(curl -sv -o /dev/null -m 8 -w "CODE=%{http_code}" https://$h/ 2>&1); rc=$?
  c=$(echo "$o" | sed -n "s/.*CODE=\([0-9]*\).*/\1/p"); [ -z "$c" ] || [ "$c" = 000 ] && c=HTTPS-FAIL
  # 60/35/51 = certificate not trusted: look again without verifying, to see who signed it (TLS interception)
  if [ "$rc" = 60 ] || [ "$rc" = 35 ] || [ "$rc" = 51 ]; then o=$(curl -skv -o /dev/null -m 8 https://$h/ 2>&1); c=TLS-UNTRUSTED; fi
  il=$(echo "$o" | grep -m1 "issuer:"); i=$(echo "$il" | sed -n "s/.* O=\([^;,]*\).*/\1/p"); [ -z "$i" ] && i=$(echo "$il" | sed -n "s/.*CN=\([^;,]*\).*/\1/p"); i=$(echo "$i" | tr " " "_")
  echo "$h $d $c ${i:--}"
done'
OVR='{"spec":{"terminationGracePeriodSeconds":0}}'
if [ -n "$CA_BUNDLE" ]; then
  kubectl -n "$NS" create configmap "$POD-ca" --from-file=ca.pem="$CA_BUNDLE" >/dev/null
  OVR='{"spec":{"terminationGracePeriodSeconds":0,"volumes":[{"name":"ca","configMap":{"name":"'"$POD"'-ca"}}],"containers":[{"name":"'"$POD"'","image":"'"$IMAGE"'","volumeMounts":[{"name":"ca","mountPath":"/ca"}],"env":[{"name":"CURL_CA_BUNDLE","value":"/ca/ca.pem"}]}]}}'
fi
[ -n "${TOLERATIONS:-}" ] && OVR=$(jq -c --argjson t "$TOLERATIONS" '.spec.tolerations=$t' <<<"$OVR")
[ -n "${NODE_SELECTOR:-}" ] && OVR=$(jq -c --argjson n "$NODE_SELECTOR" '.spec.nodeSelector=$n' <<<"$OVR")
OUT=$(kubectl -n "$NS" run "$POD" --image="$IMAGE" --restart=Never ${POD_LABELS:+--labels="$POD_LABELS"} ${PROXY:+--env=HTTPS_PROXY=$PROXY --env=HTTP_PROXY=$PROXY --env=NO_PROXY=.svc,.cluster.local,169.254.169.254} \
  --override-type=strategic --overrides="$OVR" --command -- sh -c "$S" 2>&1)
if [ $? -ne 0 ]; then
  echo "[FAIL] 1.7: test pod was not admitted, egress not tested: $(echo "$OUT" | grep -oE 'Policy [a-zA-Z0-9-]+ failed: [^;]*|denied the request: .*' | head -3 | paste -sd' ' - | cut -c1-300)"
  echo "        rerun with IMAGE=<image from their registry/mirror with curl+nslookup> and/or POD_LABELS=<required labels>, or ask for a policy exception for namespace $NS"
  exit 1
fi
kubectl -n "$NS" wait --for=jsonpath='{.status.phase}'=Succeeded pod/"$POD" --timeout=240s >/dev/null 2>&1
PH=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.phase} {.status.containerStatuses[0].state.waiting.reason}' 2>/dev/null)
if [ "${PH%% *}" != Succeeded ]; then
  SCH=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].status}|{.status.conditions[?(@.type=="PodScheduled")].message}' 2>/dev/null)
  if [ "${SCH%%|*}" = False ]; then echo "[FAIL] 1.7: test pod not scheduled, egress not tested: ${SCH#*|}; rerun with TOLERATIONS / NODE_SELECTOR"
  else echo "[FAIL] 1.7: test pod did not run ($PH): image $IMAGE can't be pulled = no route to that registry; use IMAGE=<their mirror>"; fi
  RC=1
else
  EXPECT_ISSUER_RE=${EXPECT_ISSUER_RE:-Amazon|Microsoft_Corporation|Let.s_Encrypt|DigiCert|Google_Trust|Sectigo|GlobalSign|Internet_Security_Research|Cloudflare|ZeroSSL|GoDaddy|Starfield|Entrust|IdenTrust|Microsoft|Baltimore}
  RES=$(kubectl -n "$NS" logs "$POD" | while read -r h d c i; do
    v=PASS; [ "$d" = DNS-FAIL ] || [ "$c" = HTTPS-FAIL ] && v=FAIL
    [ "$c" = TLS-UNTRUSTED ] && { printf '[FAIL] 1.7: %-48s %-9s TLS intercepted: certificate signed by "%s", not trusted by our pods: we need their CA bundle (or a bypass for this host)\n' "$h" "$d" "$i"; continue; }
    [ $v = PASS ] && [ "$i" != - ] && ! echo "$i" | grep -qE "$EXPECT_ISSUER_RE" && v=WARN
    printf '[%s] 1.7: %-48s %-9s %-10s issuer=%s\n' $v "$h" "$d" "$c" "$i"
  done); echo "$RES"
  grep -q '^\[FAIL\]' <<<"$RES" && RC=1
  # some hosts fail DNS while others resolve: DNS filtering (Route 53 Resolver DNS Firewall, corporate DNS / CoreDNS forwarding), not a dead network
  if grep -q 'DNS-FAIL' <<<"$RES" && grep -q 'dns-ok' <<<"$RES"; then echo "[INFO] 1.7: only some hosts fail DNS: a DNS filter is likely (Route 53 Resolver DNS Firewall, corporate DNS, or CoreDNS forwarding to it). part1 1.6 checks Route 53 DNS Firewall; on AKS check the coredns-custom ConfigMap"; fi
fi
kubectl -n "$NS" delete pod "$POD" --wait=false >/dev/null 2>&1 && echo "(test pod deleted)"
if [ -n "$CA_BUNDLE" ]; then kubectl -n "$NS" delete configmap "$POD-ca" >/dev/null 2>&1; fi
exit ${RC:-0}
