# CloudPrem backend preflight v2

Start here for EKS and AKS. No hand-written JSON files, extra Python packages, --probe or --live flags are required for cluster discovery. Use Python 3.10+, Bash, a recent kubectl with jsonpath-as-json, and AWS CLI v2 or Azure CLI with kubelogin. Run from the extracted preflight directory. Use trusted CLI tools and a trusted current context. Check your cloud login, subscription and current context before running.

```bash
# AWS
bash backend.sh before aws "$CLUSTER" "$REGION"
bash backend.sh after aws "$CLUSTER" "$REGION" "$NAMESPACE"

# Azure
bash backend.sh before azure "$RESOURCE_GROUP" "$CLUSTER"
bash backend.sh after azure "$RESOURCE_GROUP" "$CLUSTER" "$NAMESPACE"
```

These commands take the same target arguments as the platform checks (part1 / part2). Run them alongside the infrastructure checks. They are independent and will not install, modify or invoke the infrastructure scripts. The Python equivalent starts with `python3 backend.py`. Only use these cloud commands on a target you are authorized to inspect. The older two-file workflow remains optional.

### What a result covers

- **Before** verifies that the current Kubernetes endpoint matches the selected EKS or AKS cluster and that the API responds. AWS also compares the cluster CA certificate. AKS uses the trusted local CA after matching the Azure hostname. Before deployment, a workspace, its identity provider and version requirements cannot be inferred from an empty cluster. Supply the optional endpoints below to test them.
- **After** also needs the namespace. It requires one CloudPrem NamespaceConfig matching the cloud target. It inspects QueryRouter and xDS settings, Envoy signing key fetch counters, console leader synchronization, component image tags and the operator chart. Allow time for two metric observations about 32 seconds apart. A running version is inventory, not proof of release approval. Use independent records for intended tenant, versions, roles and catalog settings.
- **TLS** checks public cert-manager readiness, expiry and DNS coverage for envoy-tls if available. It never reads the TLS Secret. For an external load balancer or to verify the certificate actually served, supply the independently approved workspace host with --allow-host in the after command. Missing evidence is incomplete. Historical Envoy counters do not prove current signing key reachability.
- **Scope** is limited to the checks selected. A discovery PASS does not certify all onboarding requirements. The scripts never initiate login, issue tokens, execute queries, modify a cluster or create an egress pod.

Cloud access needs permission to describe the selected EKS cluster or show the AKS resource. Kubernetes access needs GET /version for before. After requires the reads listed under the live permissions table below, plus pod proxy access to Envoy port 9901 and optional list access to certificates.cert-manager.io. Use least privilege. The snapshot of the current kubeconfig, including credentials, is passed in memory to kubectl. Only use trusted kubeconfigs and authentication helpers.

### Optional direct HTTPS checks

Direct requests from your machine require explicit destinations. Never send credentials to a URL learned from a workload. Supply known HTTPS URLs from the installation owner. No redirects are followed. A runner check does not establish pod egress.

```bash
# Run without a cluster or add these flags to a cloud command.
python3 backend.py before --control-plane-url "$CONTROL_PLANE_URL" --jwks-url "$JWKS_URL" --workspace-url "$WORKSPACE_URL"

# Probe only matching discovered hosts. Use HOST:PORT without a scheme.
bash backend.sh after aws "$CLUSTER" "$REGION" "$NAMESPACE" \
  --allow-host "$WORKSPACE_HOST:443" --allow-host "$PUBLIC_KEY_HOST:443"
```

An explicitly selected destination requires a result. A missing or unmatched destination gives INCOMPLETE. Supply direct URLs separately only when known. The direct user JWKS endpoint must use HTTPS port 443. If the cluster overrides the signing key route internally, validate that route from the appropriate network.

### Live SSO checks

Cloud login alone does not grant access to tenant SSO settings. Supply the approved control-plane HTTPS origin with no path, and the tenant ID, not the tenant slug. These commands can also be added as flags to a cloud check. They only perform read-only GET requests.

```bash
# Public SAML service provider metadata. Checks XML and the tenant callback path.
python3 backend.py before --sso-url "$CONTROL_PLANE_ORIGIN" --tenant-id "$TENANT_ID"

# Tenant-authorized SAML or OIDC configuration check
python3 backend.py before --sso-url "$CONTROL_PLANE_ORIGIN" --tenant-id "$TENANT_ID" \
  --sso-token-file "$TOKEN_FILE" --require-sso
```

Public SAML metadata alone cannot establish enablement, so that command returns INCOMPLETE. For the authorized check, use a current-user-owned regular file with permissions 0600 or 0400 containing only the bearer token. Keep it outside this folder. Never pass the token on the command line or share it. The account needs matching tenant access and Manage Organization permission. Verify the origin independently before supplying a token. The requests require direct HTTPS access and use the system CA trust store.

The admin check reads enabled state, SAML certificate summaries and callback settings, or OIDC client presence, configured HTTPS endpoints and callback path. Disabled SSO is informational unless --require-sso is supplied. Missing access or absent configuration can leave the result incomplete. Actual identity provider login and user assignment require separate QA.

### Validation status

Tested locally with offline input tests, real local kubectl configuration parsing and temporary local HTTPS endpoints. **Live EKS and AKS qualification is pending.** No customer SSO login has been tested.


## Read the result

Rows use `VERDICT|row|message`. Row 1.9 is before and 2.9 is after. Read the final SUMMARY and process exit together. Count only preceding observations. Repeated check IDs cover different observations.

| Exit | Status | Action |
|---|---|---|
| 0 | PASS | Required evidence for this stage matched. Read any ADVISORY rows. |
| 1 | FAIL | Correct the confirmed mismatch or invalid input and rerun. Takes precedence over missing evidence. |
| 2 | INCOMPLETE | Restore missing evidence or permissions and rerun before sign-off. |

A WARN with MISSING blocks sign-off. A WARN with ADVISORY does not. INFO covers deferred or disabled work. An absent, truncated or inconsistent report cannot establish success. Keep results private.

## Package contents

- backend.py runs both stages and reports the result.
- settings.py compares the two records.
- probes.py checks certificates and approved HTTPS destinations.
- runtime.py verifies the target and reads workspace health.
- backend.sh and launcher.py optionally run infrastructure checks.
- tests/ contains local regression tests.

## Optional two-file comparison mode

Run these commands from `computeplane/preflight` on a trusted Linux or macOS host with Python 3.10+ and OpenSSL 3. No Python packages are required for the commands. Use a private directory outside the repository for inputs and reports. Run in a trusted environment with the intended CA trust store. Use absolute input paths.

```bash
python3 backend.py before --config "$INTENT" --rendered "$RENDERED"
python3 backend.py after --config "$INTENT" --rendered "$RENDERED"
```

Both commands start offline. Before compares approved intent with independently rendered settings. After repeats the comparisons and needs current workspace observations to pass. An offline after run normally returns 2. Neither command deploys or authorizes a change.

### Prepare two independent JSON projections

The two files are an explicit handoff between the onboarding owner and installer. They are not raw Helm values, entire manifests, kubeconfigs or Secret objects. Never include tokens, passwords, private keys, customer queries, signed URLs or environment dumps.


## Prepare approved and rendered settings

For both AWS and Azure, the onboarding owner prepares INTENT from the approved installation record, identity provider settings and approved release. The installer prepares RENDERED separately from the actual resolved manifests and enabled integrations. Both use the same JSON shape below. The checker compares exported records. It cannot authenticate their origin. Verify the source, target, revision and expiry before running it. Never create the second file by editing the first.

1. Record distinct non-sensitive source references, the same deployment revision and an independently assigned validUntil timestamp with UTC offset in each file. Refresh exports after any change. The checker rejects a reused file, refuses stale evidence and accepts at most 1 MiB per file.
2. Extract the selected NamespaceConfig and QueryRouter from the final render. For example, this local command prints a **partial** workspace projection from a single JSON NamespaceConfig. Use the intended namespace only. Review public output before combining it with the other fields.
3. Add public release values and one entry per feature. Use false only if verified disabled. Missing applicability is incomplete. Keep arrays in the same canonical order. Never source shell input or pass a customer file to a template evaluator here.

```bash
jq '{namespace: .metadata.namespace, tenant: .spec.tenant, workspace: .spec.workspace,
     workspaceType: .spec.workspaceType, cluster: .spec.clusterName,
     region: .spec.region, cloud: (.spec.cloud | ascii_downcase),
     tenantID: .spec.tenantID, workspaceID: .spec.workspaceID}
    | with_entries(select(.value != null and .value != ""))' "$NAMESPACE_CONFIG_JSON"
jq '{hostname: .spec.auth.domain, jwt: .spec.auth.jwt}' "$QUERY_ROUTER_JSON"
```

The following is a **field template**. Replace all angle-bracket entries with verified values. The false values illustrate disabled features. Omit unassigned optional values, including generated IDs. Use strings for identifiers and versions.

```json
{
  "source": "<independent record reference>",
  "revision": "<deployment revision>",
  "validUntil": "<ISO 8601 timestamp with timezone>",
  "workspaceType": "cloud_prem",
  "tenant": "<tenant slug>",
  "workspace": "<workspace slug>",
  "displayName": "<display name>",
  "cloud": "<aws or azure>",
  "region": "<region>",
  "cluster": "<cluster name>",
  "namespace": "<workspace namespace>",
  "controlPlaneUrl": "<https workspace polling base URL>",
  "hostname": "<workspace DNS name>",
  "jwt": {"issuer":"<https issuer>", "audience":"<audience>", "jwksUri":"<https key URL>"},
  "release": {
    "operator":"<manager image tag>", "chart":"<chart version>",
    "crds":{"namespaceconfigs.e6data.io":"<served version>"},
    "images":{"console":"<image tag>"}
  },
  "features": {
    "sso":false, "machine":false, "catalog":false, "telemetry":false,
    "queryHistory":false, "ai":false, "audit":false, "encryption":false, "external":false
  }
}
```

## Field rules

| Check | Public values and source | What breaks |
|---|---|---|
| B01 | Compare the slugs separately from displayName. In v2 workspace files WORKSPACE is the display name and the filename supplies the slug. A serverless render is a mismatch. Optional tenantID, workspaceID and secretRefs (list of names) need independent confirmation when supplied. An optional createRequest has name, type, cloud and region. | Registration or tenant binding |
| B02 | Resolve controlPlaneUrl using the workspace polling endpoint, then agent base URL, then API base URL. Preserve the exact configured path. | Control-plane synchronization |
| B03 | Project jwt from QueryRouter. Direct user JWKS uses HTTPS port 443. Include fetchUri when the xDS environment overrides retrieval. Legacy auth0Domain and auth0Audience can supply the issuer, public key URL and audience when issuer is absent. | User token validation |
| B04 | For sso supply protocol, callback and the fields below. Compare domains, claims and adminRef if configured. | Login or initial access |
| B05 | Use the intended DNS hostname. Optionally supply certificate as a single public PEM leaf in the rendered file and also in intent if pinning it. OpenSSL verifies trust, dates and DNS name. For load balancer termination defer an unissued certificate. | TLS connection |
| B06 | Compare operator and chart versions, CRD names mapped to served versions, container names mapped to tags and optional flags mapped to booleans. Include the full approved set. The checker does not determine compatibility without an approved manifest. | Upgrade and reconciliation |
| B07 | Project catalog settings from the selected integration. Unsupported profiles remain incomplete. | Catalog access |
| B08 | Compare machine client settings separately from user tokens. Do not supply a signing key. | Automation access |
| B09 | Compare public settings for each enabled dependency. Use references, never credential contents. | Enabled feature availability |

For an enabled feature replace false with a JSON object containing these public fields. These are checker profiles, not platform API payloads.

- sso with protocol oidc requires issuer, clientId, secretRef and callback. For saml use entityId, audience, callback and certificate. Supply nextCertificate when rotating. Only certificate syntax and validity dates are checked for SAML. Optional domains is a list, claims maps public attributes to strings and adminRef is a non-sensitive owner reference.
- catalog with kind glue requires region, storageUri and identityRef. With kind rest use endpoint and identityRef, optionally storageUri. The URI scheme must be s3, abfs, abfss or gs. These comparisons do not exercise data access.
- machine requires issuer, audience, jwksUri, routes and scopes. The last two are lists. A machine issuer can be an opaque workspace identifier.
- telemetry, queryHistory and external each use endpoint and identityRef. ai also requires model. audit uses destination and identityRef. encryption uses keyRef.

## Optional runner connectivity in two-file mode

```bash
python3 backend.py before --config "$INTENT" --rendered "$RENDERED" \
  --probe --allow-host "$CONTROL_HOST:443" --allow-host "$PUBLIC_KEY_HOST:443" \
  --allow-host "$WORKSPACE_HOST:443"
```

Repeat --allow-host for each independently approved exact host and port. Use trusted DNS and egress policy. Only the chosen HTTPS endpoints are contacted using credential-free GETs. No redirects. Allow 5 seconds per request, 30 seconds total and a 1 MiB response limit. The trust store supports SSL_CERT_FILE. Anonymous HTTP CONNECT proxies use HTTPS_PROXY and NO_PROXY. User JWKS checks look for a usable public RSA key for RS256. Private fetch overrides are deferred. HTTP responses including denial only prove transport for B02 and B05. They do not prove login, application readiness or pod egress.

These checks are advisory unless the approved intent includes requiredProbes, a list drawn from B02, B03 and B05. A required probe without approval or transport evidence is incomplete. The launcher never automatically grants probe permission.

## Verify the deployed workspace in two-file mode

Start with the offline comparisons above. To read a cluster, obtain approval for the specific target. Supply a trusted, self-contained single-context kubeconfig with embedded CA data, an explicit current context and the intended namespace. Use absolute paths for any credential helpers. No proxy URL, insecure verification or alternate TLS server name. Kubernetes may invoke authentication plugins specified by that trusted file.

In INTENT include context, server (the exact HTTPS API endpoint), caSha256 (hex SHA-256 of the decoded certificate-authority-data bytes) and namespace from an independently approved record. The local launcher also needs account (AWS account ID or Azure subscription ID), and resourceGroup for Azure. Keep the cloud CLI on that account. Do not derive approved values from the active context.

```bash
python3 backend.py after --config "$INTENT" --rendered "$RENDERED" \
  --live --kubeconfig "$KUBE_CONFIG" --context "$KUBE_CONTEXT" --namespace "$NAMESPACE"
```

Use a recent kubectl supporting jsonpath-as-json. The standalone command pins a kubeconfig snapshot. The explicit live flag authorizes reads on the selected cluster only. Additional HTTPS probes require their own approval. No direct Secret reads, exec, writes or egress pods are required by the backend. The Kubernetes API returns resource objects to kubectl even when output is restricted to public fields. Use a trusted machine.

| Read access | Expected observation and action |
|---|---|
| List namespaceconfigs.e6data.io in the workspace | Exactly one object with matching identity. Resolve absent or duplicate configurations before further reads. A confirmed wrong identity stops the run. |
| List queryrouters.e6data.io in the workspace | One endpoint and matching user token configuration. Check the router auth settings and deployment revision on mismatch. |
| List and get pods in the workspace | Inspect running console and xDS public environment settings and image tags. Values sourced indirectly may be unavailable. Verify effective overrides separately when needed. |
| Get pods/proxy on the console metrics port | The same unique leader must publish fresh workspace sync age with zero failures across two observations about 32 seconds apart. No progress, leadership changes or a longer poll interval can require a retry. Do not expand permissions solely to obtain a pass. |
| List pods in e6operator | Verify the operator manager tag and chart label, and a running collector when telemetry is enabled. |
| Get named customresourcedefinitions.apiextensions.k8s.io | Verify the approved e6data.io API versions are served. |

In two-file mode an enabled integration without an independent public runtime signal remains INCOMPLETE. This includes SSO, catalog, query history, AI, audit, encryption and external integrations. Static settings are still compared. Machine provider checks cover public settings, and telemetry checks establish a running collector only. The script does not mint credentials, test a user's identity provider, write last-tested status, or verify that a query can run.

## Qualification and separate functional QA

Collect evidence on actual CloudPrem installations. A serverless deployment cannot qualify either cloud. Keep the following rows open until authorized observations are recorded.

| Target | Before | After |
|---|---|---|
| AWS EKS CloudPrem | Pending | Pending |
| Azure AKS CloudPrem | Pending | Pending |

For each target record a sanitized target reference, revision, input provenance and expiry, stage, timing, results and exit. Check a known-good case, a locally altered field per family, serverless type, missing permission, wrong cluster, ambiguous identity and a failing parent. Verify the observed request list and absence of backend writes. Inspect the shared reports for disclosure before distributing them.

Separately in approved QA, exercise login, token expiry, machine scopes, roles and tenant isolation. Verify catalog listing, SELECT 1, a permitted test table, history and telemetry delivery. Keep those results separate from read-only stage sign-off. Never use customer credentials in test CI.

## Optional two-file launcher for separate infrastructure scripts

The original infrastructure entry points retain their own behavior. This opt-in command is online and requires cloud CLI permissions and the corresponding existing Part 1 or Part 2 script in this same directory. The standalone backend works without those scripts. If your revision does not include them, use the standalone commands. A missing script at dispatch returns 2.

```bash
bash backend.sh before --with-infra --cloud "$CLOUD" \
  --config "$INTENT" --rendered "$RENDERED" \
  --kubeconfig "$KUBE_CONFIG" --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
  --results-dir "$NEW_BEFORE_DIR"
bash backend.sh after --with-infra --live --cloud "$CLOUD" \
  --config "$INTENT" --rendered "$RENDERED" \
  --kubeconfig "$KUBE_CONFIG" --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
  --results-dir "$NEW_AFTER_DIR"
```

Use `aws` with the approved account, region and EKS cluster or `azure` with the approved subscription, resource group, region and AKS cluster. Use an isolated, already authenticated CLI profile. Keep cloud credentials, target files and input files stable throughout the run. The launcher checks caller identity and cluster metadata, validates the selected context and copies the trusted kubeconfig temporarily with private permissions. It clears inherited row filters and server bypasses and turns off pod egress tests. External URL probes are standalone only.

Before runs the backend first. After checks binding before any live request. Only a backend PASS and a verified target allow dispatch. The parent infrastructure scripts can read Kubernetes Secrets, run server-side dry runs and record more sensitive diagnostics. Grant only their documented permissions. Use a new results directory each time. The launcher saves backend.results independently of infra.results. A target mismatch returns 1 and a missing binding returns 2 even if backend.results says PASS. If stopped before the backend starts there is no backend report. A parent failure does not erase the backend report. Inspect both results. Return to the original infrastructure commands to stop using this integration.

## Test locally

Live AWS and Azure qualification is pending. The four optional infrastructure scripts are maintained separately and are not included in this ZIP.

```bash
bash -n backend.sh
shellcheck backend.sh
python3 -m unittest discover -s tests -v
python3 -m coverage run --branch -m unittest discover -s tests
python3 -m coverage json
```

Install coverage.py for measurement only. The tests use local files, local kubectl config parsing and a temporary loopback OpenSSL server.
