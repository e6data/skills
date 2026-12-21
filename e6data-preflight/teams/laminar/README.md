# Laminar Health Check Script

Automated post-deployment health check for the Laminar controller.

## Prerequisites

- `kubectl` configured with access to the target cluster
- `jq` installed
- `curl` installed
- `python3` installed (used for dynamic port allocation)

## Usage

```bash
./health-check.sh <namespace> [context]
```

**Examples:**

```bash
# EKS (default kubectl context)
./health-check.sh my-workspace-ns

# AKS (explicit context — required when multiple clusters are configured)
./health-check.sh my-workspace-ns my-aks-context
```

The optional `context` argument maps to `kubectl --context` and is needed when your kubeconfig has multiple clusters. Find available contexts with `kubectl config get-contexts`.

## Output format

Every check emits a structured line:

```
VERDICT|check_name|message
```

Where `VERDICT` is one of `PASS`, `FAIL`, `WARN`, or `INFO`. This format can be piped into automated reports:

```bash
# Extract only failures
./health-check.sh my-namespace 2>/dev/null | grep '^  FAIL'

# Machine-parse (strip ANSI colors)
./health-check.sh my-namespace | sed 's/\x1b\[[0-9;]*m//g' | grep '|'
```

When stdout is not a terminal (e.g., piped or redirected), colors are automatically disabled.

## What it does

The script runs in three phases:

1. **Environment check** (pre-pod) — validates the controller service exists before looking at the pod.
2. **Pod status** — verifies the controller pod is Running.
3. **Endpoint checks** — sets up a `kubectl port-forward` using dynamically allocated local ports (avoids conflicts with existing processes), runs all health checks, and cleans up on exit.

The port-forward cleanup only kills the script's own process (tracked by PID), not any other port-forwards on the machine.

**Exit codes:** 0 if all checks pass, 1 if any check fails.

## Checks and how to interpret results

### Environment (pre-pod check)

Verifies the controller service exists before attempting pod or endpoint checks.

**service**

| Result | Meaning |
|---|---|
| PASS | Controller service exists in namespace |
| FAIL | Service not found — Helm release may not have been installed or the namespace is wrong |

### Pod Status

Verifies the controller pod (label `app.kubernetes.io/component=controller`) is in `Running` phase. If the pod is not running, the script exits early — no point checking endpoints on a dead pod.

| Result | Meaning |
|---|---|
| PASS | Pod is Running |
| FAIL (Pending) | Pod is waiting for resources or scheduling — check node capacity, pending PVCs, or image pull status |
| FAIL (CrashLoopBackOff) | Pod is crashing repeatedly — check logs with `kubectl logs <pod> -n <namespace>` |
| FAIL (NotFound) | No controller pod exists — check if the deployment exists and the namespace is correct |

### /api/v1/ping (port 8000)

Basic API reachability check. Returns the JSON string `"Pong"`.

| Result | Meaning |
|---|---|
| PASS | API server is reachable and responding |
| FAIL | API server is not responding — the HTTP listener on port 8000 may not have started. Check pod logs for startup errors |

### /api/v1/runtime-capabilities (port 8000)

Returns which engine modules are active: `{"streaming": true, "unified": true}`.

| Result | Meaning |
|---|---|
| PASS streaming: true | Streaming engine is enabled — pipelines can run |
| PASS unified: true | Unified/ETL engine is enabled — workbench and SQL queries work |
| FAIL streaming: false | Streaming engine is disabled — no pipelines can be created or run. Check the deployment's feature flags |
| WARN unified: false | Unified engine is disabled — this is expected for streaming-only deployments. If the customer expects workbench/SQL, this is a configuration issue |

### /api/v1/controller/monitoring (port 8000)

Deep health check returning the full controller state. The script checks four fields:

**database.healthy**

| Result | Meaning |
|---|---|
| PASS (true) | SlateDB state store is connected and healthy |
| FAIL (false) | Controller cannot persist state — no pipelines can be created, started, or recovered. Check the `database.error` field in the full response for details. Common causes: S3 bucket permissions, corrupt state store |

To see the full response including the error field:
```bash
curl -s http://localhost:8000/api/v1/controller/monitoring | jq .database
```

**failedJobs** (INFO — pipeline state, not deploy health)

| Result | Meaning |
|---|---|
| INFO (0) | No pipelines in failed state |
| INFO (>0) | Some pipelines have failed — this reflects customer pipeline state, not deployment health. Worth noting but not a deploy blocker |

**overdueCheckpoints** (INFO — pipeline state, not deploy health)

| Result | Meaning |
|---|---|
| INFO (0) | All running pipelines are checkpointing on schedule |
| INFO (>0) | Some pipelines have overdue checkpoints — workers may be slow, stuck, or disconnected. Pipeline-level issue, not deploy health |

**warnings**

| Result | Meaning |
|---|---|
| PASS (none) | No warnings |
| WARN | Controller has flagged issues — the warning messages are printed inline. These are informational and may indicate non-critical issues |

### /status (port 8004)

Admin server liveness check. Returns plain text `ok`.

| Result | Meaning |
|---|---|
| PASS | Admin server is alive |
| FAIL | Admin server is not responding — port 8004 may not have bound. Check for port conflicts or TLS config issues |


## Sample output (healthy EKS deployment)

```
Laminar Health Check
Namespace: my-workspace-ns
Service:   laminar-controller

── Environment ──
  PASS|service|Service laminar-controller exists

── Pod Status ──
  PASS|pod_status|Pod laminar-controller-84f6c7cfc7-sk6cz is Running

── Setting up port-forward ──
  PASS|port_forward|Port-forward active (localhost:52341→8000, localhost:52342→8004)

── Controller API ──
  PASS|ping|/api/v1/ping → Pong
  PASS|streaming|/api/v1/runtime-capabilities → streaming: true
  PASS|unified|/api/v1/runtime-capabilities → unified: true
  PASS|db_healthy|/api/v1/controller/monitoring → database.healthy: true
  INFO|failed_jobs|/api/v1/controller/monitoring → failedJobs: 0
  INFO|overdue_checkpoints|/api/v1/controller/monitoring → overdueCheckpoints: 0
  PASS|controller_warnings|/api/v1/controller/monitoring → warnings: none

── Controller Admin ──
  PASS|admin_status|/status → ok

── Summary ──
All checks passed.
```

## Sample output (streaming-only AKS deployment)

```
Laminar Health Check
Namespace: my-workspace-ns
Context:   my-aks-context
Service:   laminar-controller

── Environment ──
  PASS|service|Service laminar-controller exists

── Pod Status ──
  PASS|pod_status|Pod laminar-controller-84f6c7cfc7-abc12 is Running

── Setting up port-forward ──
  PASS|port_forward|Port-forward active (localhost:49871→8000, localhost:49872→8004)

── Controller API ──
  PASS|ping|/api/v1/ping → Pong
  PASS|streaming|/api/v1/runtime-capabilities → streaming: true
  WARN|unified|/api/v1/runtime-capabilities → unified: missing (OK if streaming-only deployment)
  PASS|db_healthy|/api/v1/controller/monitoring → database.healthy: true
  INFO|failed_jobs|/api/v1/controller/monitoring → failedJobs: 0
  INFO|overdue_checkpoints|/api/v1/controller/monitoring → overdueCheckpoints: 0
  PASS|controller_warnings|/api/v1/controller/monitoring → warnings: none

── Controller Admin ──
  PASS|admin_status|/status → ok

── Summary ──
All checks passed.
```

The `WARN` on `unified: missing` is expected for streaming-only deployments (like this AKS cluster). It only indicates a problem if the customer expects workbench/SQL capabilities.


## Troubleshooting

**Port-forward fails to start:** Unlike previous versions, the script now uses dynamically allocated local ports, so port conflicts should not occur. If it still fails, check that the controller service is reachable from your machine (VPN, firewall, etc.).

**All endpoints fail but pod is running:** The controller may still be initializing (SlateDB recovery, metric table creation). Wait 30 seconds and retry. Check pod logs for startup progress.

**database.healthy is false:** This is the most critical failure. The controller cannot function without its state store. Check:
- S3 bucket accessibility from the pod (IAM role, bucket policy)
- SlateDB corruption (check logs for `slatedb` errors)
- Storage quota / throttling
