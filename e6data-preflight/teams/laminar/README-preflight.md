# Laminar CloudPrem Preflight Checks

Automated pre-deployment checks to validate a customer's cloud environment is ready for Laminar. The scripts test storage permissions, catalog connectivity, Kafka source access, identity/cross-account roles, and Kubernetes RBAC — all the things that cause silent failures after deploy.

Two scripts are provided — pick the one matching your cloud:

| Cloud | Script | Storage | Identity |
|-------|--------|---------|----------|
| AWS (EKS) | `preflight-aws.sh` | S3 | IRSA / Pod Identity |
| Azure (AKS) | `preflight-azure.sh` | ADLS Gen2 | Workload Identity |

## Prerequisites

**Common:** `bash`, `kubectl`, `jq`, `curl`, `openssl`, `python3`

| | AWS | Azure |
|---|---|---|
| CLI | `aws` CLI | `az` CLI |
| Remote mode image | `amazon/aws-cli` | `mcr.microsoft.com/azure-cli` |
| Optional | `kcat` / `kafkacat` (Kafka metadata fetch) | `kcat` / `kafkacat` |

Make sure `kubectl` is configured with access to the target cluster (`kubectl get ns <namespace>` should work).

## Usage

### AWS (EKS)

```bash
# 1. Copy the template and fill in your values
cp teams/laminar/preflight-aws.env.template teams/laminar/preflight-aws.env
# edit preflight-aws.env

# 2. Run — the script auto-loads preflight-aws.env from its own directory
./preflight-aws.sh <namespace> <region> [context]
```

### Azure (AKS)

```bash
# 1. Copy the template and fill in your values
cp teams/laminar/preflight-azure.env.template teams/laminar/preflight-azure.env
# edit preflight-azure.env

# 2. Run — the script auto-loads preflight-azure.env from its own directory
./preflight-azure.sh <namespace> [context]
```

No `source` needed — each script loads its env file internally. Variables stay scoped to the script process and don't leak into your shell.

The `.env` file has sections for each component with comments explaining what each variable does. Only uncomment and set the variables relevant to your deployment.

Alternatively, pass env vars inline (useful for one-off runs):

```bash
# AWS
CATALOG_TYPE=rest CATALOG_URL=http://laminar-lakekeeper:8181/catalog \
./preflight-aws.sh my-namespace us-east-1

# Azure
CATALOG_TYPE=rest CATALOG_URL=http://laminar-lakekeeper:8181/catalog \
./preflight-azure.sh my-namespace
```

## Run Modes

### Local mode (default)

Runs all checks from your machine using your local cloud credentials and kubectl context. Make sure the target K8s cluster is accessible from your local CLI (`kubectl get ns <namespace>` should work). The script automatically sets up `kubectl port-forward` for K8s-internal URLs (e.g., catalog services).

**Note on storage checks in local mode:** Sections 1 and 2 (storage) test with whoever is logged into your local cloud CLI (`aws`/`az`). On Azure, storage RBAC is typically only assigned to the Workload Identity — not to individual users — so storage checks will fail locally even though the engine has the right permissions. Use remote mode to validate storage access with the actual engine identity. Local mode is still useful for catalog (section 3), Kafka (section 4), and K8s RBAC (section 6) checks.

### Remote mode (recommended for storage validation)

Sections 1–5 run inside an ephemeral pod in the target namespace using the controller's service account. This tests with the actual cloud identity credentials the engine will use (IRSA/Pod Identity on AWS, Workload Identity on Azure). Section 6 (K8s RBAC) always runs locally (needs kubectl impersonation).

Set `RUN_MODE=remote` in the env file or inline.

The remote pod automatically inherits tolerations from existing pods in the namespace, so it schedules correctly even on tainted node pools.

## Finding the right values

### Storage (checkpoint and data)

All storage variables are auto-detected from the `laminar-config` ConfigMap. Set only to override.

```bash
kubectl get configmap laminar-config -n <namespace> -o yaml | grep -E 'checkpoint-url|object-store-url'
```

**AWS example:**
```
checkpoint-url: s3://my-bucket/cluster-id/laminar/checkpoints/
object-store-url: s3://my-bucket/cluster-id/laminar/control-plane/
```

**Azure example:**
```
checkpoint-url: abfss://container@account.dfs.core.windows.net/laminar/checkpoints/
object-store-url: abfss://container@account.dfs.core.windows.net/laminar/control-plane/
```

### Catalog URL

For REST catalogs (Lakekeeper, Polaris, Horizon), use the K8s service URL:

```bash
kubectl get svc -n <namespace> | grep -i lake
# → laminar-lakekeeper   ClusterIP   ...   8181/TCP
```

The URL is `http://laminar-lakekeeper:8181/catalog`. The script auto-detects K8s-internal hostnames and sets up port-forwarding — no manual port-forward needed.

For Lakekeeper, `CATALOG_WAREHOUSE` is required (the warehouse name configured in Lakekeeper).

### Controller service account

Since this script runs before deployment, no Laminar pods are running. The script auto-detects the controller SA by searching for a service account matching the `*-laminar` naming convention in the target namespace.

The naming convention is `<cluster-short-id>-laminar`.

If the SA hasn't been created yet, pass it explicitly:

```bash
CONTROLLER_SA=<workspace>-laminar \
./preflight-aws.sh ...
```

To find the SA name when the namespace already exists:

```bash
kubectl get serviceaccounts -n <namespace> | grep laminar
```

## Sections

Both scripts share the same section structure. Sections 3 (catalog), 4 (Kafka), and 6 (K8s RBAC) are identical across clouds. Sections 1, 2, and 5 use cloud-native commands.

| # | Section | AWS | Azure |
|---|---------|-----|-------|
| 1 | Checkpoint Storage | S3 CRUD + multipart + conditional put | ADLS blob CRUD + block blob + conditional put |
| 2 | Iceberg Data Storage | S3 CRUD + multipart for Parquet writes | ADLS blob CRUD + block blob for Parquet writes |
| 3 | Catalog Connectivity | REST + Glue | REST only |
| 4 | Kafka Source | Mandatory fields, TLS/TCP, metadata fetch, topic check | Same |
| 5 | Identity / Cross-Account | STS AssumeRole, assumed role S3/Glue access | Workload Identity check (SA annotation + `az login --identity`) |
| 6 | K8s RBAC | `kubectl auth can-i --as=` | Same |

Section 2 always runs full storage write/read tests. When `CREDENTIAL_VENDING=true`, failures become WARN instead of FAIL.

## Environment Variables

### Storage

**AWS** — auto-detected from `laminar-config` ConfigMap. Set only to override.

| Variable | Auto-detected from | Description |
|----------|-------------------|-------------|
| `CHECKPOINT_BUCKET` | `checkpoint-url` | S3 bucket for SlateDB + operator checkpoints |
| `CHECKPOINT_PREFIX` | `checkpoint-url` | Key prefix in checkpoint bucket |
| `DATA_BUCKET` | `object-store-url` | S3 bucket for Iceberg data files |
| `DATA_PREFIX` | `object-store-url` | Key prefix in data bucket |

**Azure** — auto-detected from `laminar-config` ConfigMap. Set only to override.

| Variable | Auto-detected from | Description |
|----------|-------------------|-------------|
| `STORAGE_ACCOUNT` | `checkpoint-url` | Azure Storage account name |
| `CHECKPOINT_CONTAINER` | `checkpoint-url` | ADLS container for checkpoints |
| `CHECKPOINT_PREFIX` | `checkpoint-url` | Blob prefix in checkpoint container |
| `DATA_CONTAINER` | `object-store-url` | ADLS container for Iceberg data |
| `DATA_PREFIX` | `object-store-url` | Blob prefix in data container |

**Common:**

| Variable | Description |
|----------|-------------|
| `CREDENTIAL_VENDING` | Set `true` when catalog uses remote-signing or credential vending. Storage write failures become WARN instead of FAIL |

### REST Catalog

| Variable | Description |
|----------|-------------|
| `CATALOG_TYPE` | `rest` or `glue` (AWS only). Omit to skip catalog checks |
| `CATALOG_URL` | REST catalog endpoint. Supports K8s-internal URLs (auto port-forward) |
| `CATALOG_WAREHOUSE` | Warehouse name (required for Lakekeeper) |
| `CATALOG_CLIENT_ID` | OAuth client ID |
| `CATALOG_CLIENT_SECRET` | OAuth client secret |
| `CATALOG_CREDENTIAL` | Alternative: `client_id:client_secret` combined format |

### Glue Catalog (AWS only)

| Variable | Description |
|----------|-------------|
| `GLUE_DATABASE` | Glue database name |
| `GLUE_TABLE` | Specific table to probe (optional) |
| `GLUE_CATALOG_ID` | Target account ID for cross-account Glue |
| `GLUE_SCHEMA_REGISTRY` | Glue Schema Registry name (optional) |

### Kafka Source

| Variable | Default | Description |
|----------|---------|-------------|
| `SOURCE_TYPE` | — | Set to `kafka` to enable Kafka checks |
| `KAFKA_BROKERS` | — | Bootstrap servers (required when `SOURCE_TYPE=kafka`) |
| `KAFKA_TOPIC` | — | Topic name (required when `SOURCE_TYPE=kafka`) |
| `KAFKA_SECURITY_PROTOCOL` | `PLAINTEXT` | `PLAINTEXT`, `SSL`, `SASL_SSL`, `SASL_PLAINTEXT` |
| `KAFKA_SASL_MECHANISM` | — | `PLAIN`, `SCRAM-SHA-256`, `SCRAM-SHA-512` (required for SASL) |
| `KAFKA_SASL_USERNAME` | — | SASL username (required for SASL) |
| `KAFKA_SASL_PASSWORD` | — | SASL password (required for SASL) |
| `DLQ_TOPIC` | — | DLQ topic name (optional) |

### Cross-Account (AWS only)

| Variable | Description |
|----------|-------------|
| `ASSUME_ROLE_ARN` | Target role ARN for cross-account access |
| `ASSUME_ROLE_EXTERNAL_ID` | External ID if required by trust policy |

### Script Options

| Variable | Default | Description |
|----------|---------|-------------|
| `RUN_MODE` | `local` | `local` or `remote` |
| `CONTROLLER_SA` | auto-detected | Controller service account name. Auto-detected via `*-laminar` naming convention |
| `RESULTS_FILE` | — | Write verdicts to this file (for CI integration) |

## Output Format

Every check emits a structured line:

```
VERDICT|section|message
```

Where `VERDICT` is `PASS`, `FAIL`, `WARN`, or `INFO`. Colors are auto-disabled when stdout is not a terminal.

```bash
# Extract only failures
./preflight-aws.sh my-ns us-east-1 2>/dev/null | grep '^  FAIL'

# Machine-parse (strip ANSI colors)
./preflight-aws.sh my-ns us-east-1 | sed 's/\x1b\[[0-9;]*m//g' | grep '|'

# Write to file for CI
RESULTS_FILE=results.txt ./preflight-aws.sh my-ns us-east-1
```

**Exit codes:** 0 if no FAILs, 1 if any check fails.

## Credential Vending vs Direct Storage Access

Laminar supports two models for Iceberg data storage access:

**Direct access** (`CREDENTIAL_VENDING` unset or `false`): The engine's own cloud identity needs full storage permissions on the data bucket/container. Section 2 tests all write/read/delete operations.

**Credential vending / remote-signing** (`CREDENTIAL_VENDING=true`): The catalog (e.g., Lakekeeper with `remote-signing-enabled: true`) handles all storage operations on behalf of the engine. The engine's cloud identity may not need direct storage permissions. Section 2 still runs the full write/read test suite, but failures are reported as WARN instead of FAIL — this surfaces permission gaps without blocking the overall result. The catalog's own storage access is validated by the CRUD checks in section 3 — if create table succeeds, the catalog can write to storage.

## Checks and How to Interpret Results

### Section 1: Checkpoint Storage

| Check | What it tests |
|-------|---------------|
| 1.1 | Storage container/bucket exists and is accessible |
| 1.2 | Write — SlateDB WAL, SST, operator state files |
| 1.3 | Read properties — SlateDB ownership check, leader election coordination |
| 1.4 | Read — state recovery on restart |
| 1.5 | List — SST scan, manifest discovery |
| 1.6 | Delete — GC of old WAL/SST/epoch files |
| 1.7 | Large write (multipart/block blob) — large SST and state files |
| 1.8 | Conditional put (If-None-Match) — SlateDB leader election |

### Section 2: Iceberg Data Storage

Same storage operations as section 1. Multipart/block blob writes are critical — Parquet writer uses 8 MB chunks with 8 concurrent parts. A simple write succeeding does **not** guarantee multipart/block blob works (we hit this on Azure ADLS with federated tokens).

When `CREDENTIAL_VENDING=true`, all tests still run but failures are reported as WARN instead of FAIL. This lets you see whether the engine's own identity has direct storage access, without blocking the preflight result — the catalog handles storage access via remote-signing regardless.

### Section 3: Catalog Connectivity

**REST catalog (both clouds):**

| Check | What it tests |
|-------|---------------|
| 3.0 | Auto port-forward for K8s-internal URLs |
| 3.1 | GET /v1/config — endpoint reachable |
| 3.2 | OAuth token exchange (if credentials provided) |
| 3.3 | List namespaces |
| 3.4 | Create test namespace |
| 3.5 | List tables in test namespace |
| 3.6 | Create test table (validates catalog can write metadata to storage) |
| 3.9 | Cleanup — deletes test table and namespace |
| 3.10 | Ephemeral pod probe — validates catalog reachable from inside the namespace |

**Glue catalog (AWS only):**

| Check | What it tests |
|-------|---------------|
| 3.1 | GetDatabases — Glue API reachable |
| 3.2 | GetDatabase — target database exists |
| 3.3 | GetTables — can list tables |
| 3.4 | GetTable — specific table readable (if `GLUE_TABLE` set) |
| 3.5 | GetRegistry — schema registry accessible (if `GLUE_SCHEMA_REGISTRY` set) |

### Section 4: Kafka Source

Only runs when `SOURCE_TYPE=kafka`. Identical across clouds.

| Check | What it tests |
|-------|---------------|
| 4.0 | Mandatory fields present (KAFKA_BROKERS, KAFKA_TOPIC, SASL creds when SASL protocol) |
| 4.1 | TLS handshake (SSL/SASL_SSL) or TCP connectivity (PLAINTEXT) to first broker |
| 4.2 | Metadata fetch via kcat (if installed) |
| 4.3 | Topic exists and is readable |
| 4.4 | Info: broker advertised hostnames may differ from bootstrap addresses |

### Section 5: Identity / Cross-Account

**AWS** — only runs when `ASSUME_ROLE_ARN` is set:

| Check | What it tests |
|-------|---------------|
| 5.1 | STS AssumeRole succeeds |
| 5.2 | Assumed role can access data bucket (if `DATA_BUCKET` set) |
| 5.3 | Assumed role can access Glue database (if `GLUE_DATABASE` set) |

**Azure** — checks Workload Identity setup:

| Check | What it tests |
|-------|---------------|
| 5.1 | Local: SA has `azure.workload.identity/client-id` annotation. Remote: `az login --identity` succeeds |

### Section 6: K8s RBAC

Identical across clouds.

| Check | What it tests |
|-------|---------------|
| 6.0 | Namespace exists |
| 6.1 | Controller service account exists |
| 6.2 | Pod RBAC: get, list, create, delete, deletecollection |
| 6.3 | Service RBAC: get, create, patch, delete (HTTP source ClusterIP via server-side apply) |
| 6.4 | ConfigMap RBAC: get, create, delete (table maintenance job config) |

