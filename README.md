# kyverno-health-check-script

A single-file bash script that runs a comprehensive health check against an Enterprise Kyverno installation and produces either a **JSON report** (for CI/automation) or a **self-contained HTML report** (for human review).

---

## Requirements

| Tool | Purpose |
|------|---------|
| `kubectl` | Cluster access (current context is used) |
| `jq` ≥ 1.6 | JSON processing |
| `openssl` | TLS certificate expiry parsing |
| `perl` | Cross-platform timeout fallback (macOS) — always present |

> `timeout` / `gtimeout` are used if available (Linux); on macOS the script falls back to `perl -e 'alarm N'` automatically.

---

## Usage

```bash
# Default: JSON output to stdout, namespace=kyverno
./kyverno-health.sh

# Custom namespace
./kyverno-health.sh enterprise-kyverno

# HTML report (writes kyverno-health-YYYYMMDD-HHMMSS.html)
./kyverno-health.sh --html
./kyverno-health.sh enterprise-kyverno --html

# Aurora / TimescaleDB options
POLICIES_NAMESPACE=prod \
AURORA_SCHEMA=policies-prod \
AURORA_SECRET_NAME=timescaledb \
  ./kyverno-health.sh kyverno --html

# Adjust TLS warning threshold (default: 30 days)
CERT_WARN_DAYS=14 ./kyverno-health.sh --html
```

**Exit codes**

| Code | Meaning |
|------|---------|
| `0` | All checks passed |
| `1` | One or more warnings |
| `2` | One or more failures (CRITICAL) |

Progress messages are written to `stderr`; the report (JSON or HTML filename) goes to `stdout` — safe to pipe or capture.

---

## Environment Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `POLICIES_NAMESPACE` | same as namespace arg | Namespace where the `timescaledb` secret lives and where temp psql pods are spawned. Set this to wherever `policies-service` runs (e.g. `prod`) — it must have network access to Aurora. |
| `AURORA_SCHEMA` | `public` | PostgreSQL schema for report queries. Nirmata pattern: `policies-<env>` (e.g. `policies-prod`, `policies-staging`). |
| `AURORA_SECRET_NAME` | `timescaledb` | Name of the K8s secret containing Aurora credentials. |
| `CERT_WARN_DAYS` | `30` | Days before TLS cert expiry to start warning. |

---

## Checks

### 1. Pods / Deployments
Verifies that all four Kyverno controller deployments are healthy.

| Deployment | HA minimum |
|------------|-----------|
| `kyverno-admission-controller` | ≥ 3 replicas |
| `kyverno-background-controller` | ≥ 2 replicas |
| `kyverno-cleanup-controller` | ≥ 2 replicas |
| `kyverno-reports-controller` | ≥ 2 replicas |

Flags:
- `CrashLoopBackOff` → **fail**
- `OOMKilled` in recent history → **warn**
- Ready replicas < desired → **fail**
- Restart count > 10 → **warn**

---

### 2. Aurora PostgreSQL (TimescaleDB)

Nirmata's `policies-service` stores policy report results in **Amazon Aurora PostgreSQL** (TimescaleDB-compatible). Credentials are sourced from the `timescaledb` Kubernetes Secret.

**Secret keys required:**

| Key | Description |
|-----|-------------|
| `TIMESCALE_DB_HOST` | Aurora cluster endpoint |
| `TIMESCALE_DB_NAME` | Database name |
| `TIMESCALE_DB_USERNAME` | DB user |
| `TIMESCALE_DB_PASSWORD` | DB password |

**Secret delivery:** Typically via External Secrets Operator syncing from AWS Parameter Store at `/production/timescaledb/{host,name,username,password}`.

**Three sub-checks:**

| Sub-check | Method | Flags |
|-----------|--------|-------|
| **secret** | `kubectl get secret` — verifies all 4 keys present | missing keys → **warn**; secret not found → **fail** |
| **reachability** | `SELECT 1` via temp `postgres:16-alpine` pod | fail → **fail** |
| **connection_pool** | `pg_stat_activity` query (active / idle / total) | total > 80 → **warn** |

The reachability and pool checks spin up a **temporary `postgres:16-alpine` pod** in `POLICIES_NAMESPACE` (which inherits that namespace's network policies and can reach Aurora). The pod is created with `--rm --restart=Never` and self-deletes after the query completes.

---

### 3. Per-Cluster Report Counts (Aurora)

Queries the `policyreportresult` table directly to show how many report results each cluster has generated.

```sql
SELECT cluster_id,
       COUNT(*)                                            AS total_results,
       COUNT(*) FILTER (WHERE created_on >= now()-24h)    AS results_last_24h,
       MAX(created_on)                                    AS last_result_epoch_ms
FROM policyreportresult
GROUP BY cluster_id ORDER BY total_results DESC LIMIT 50
```

**Output per cluster:** cluster ID · total results · results in last 24h · last seen

**Warns** on clusters that have results historically but zero in the last 24h — a signal that the Kyverno agent on that cluster may be stuck or disconnected.

---

### 4. Webhook Configurations
Checks all `ValidatingWebhookConfiguration` and `MutatingWebhookConfiguration` resources matching `kyverno`.

- Missing configurations → **fail**
- `timeoutSeconds > 25` → **warn** (API server hard limit is 30s)
- Reports count of `failurePolicy: Fail` hooks (informational — these block all admission if Kyverno is down)

---

### 5. TLS Certificates
Inspects every `kubernetes.io/tls` Secret in the namespace.

- Already expired → **fail**
- Expiring within `CERT_WARN_DAYS` (default 30) → **warn**
- No TLS secrets found → **warn** (certs may be managed externally by cert-manager)

---

### 6. Custom Resource Definitions
Verifies that all 12 expected Kyverno CRDs are installed and in `Established` state.

| CRD |
|-----|
| `clusterpolicies.kyverno.io` |
| `policies.kyverno.io` |
| `policyexceptions.kyverno.io` |
| `clusteradmissionreports.kyverno.io` |
| `admissionreports.kyverno.io` |
| `clusterbackgroundscanreports.kyverno.io` |
| `backgroundscanreports.kyverno.io` |
| `clusterpolicyreports.wgpolicyk8s.io` |
| `policyreports.wgpolicyk8s.io` |
| `updaterequests.kyverno.io` |
| `cleanuppolicies.kyverno.io` |
| `clustercleanuppolicies.kyverno.io` |

---

### 7. Policies
Checks all `ClusterPolicy` and `Policy` resources across all namespaces.

- Any policy with a `False` condition → **fail**, with the error message captured
- Zero policies installed → **warn**
- Reports: total, ready, errors, audit vs enforce split, active `PolicyException` count

---

### 8. Policy Reports
Aggregates `ClusterPolicyReport` and `PolicyReport` summaries.

- Any `error` entries (Kyverno evaluation failures) → **fail**
- Any `fail` entries (policy violations) → **warn**
- Reports not updated in > 2 hours (background scanner may be stuck) → **warn**
- Lists top 10 most-violated policies by violation count

---

### 9. High Availability
- Admission controller < 3 replicas → **warn**
- Other controllers < 2 replicas → **warn**
- No `PodDisruptionBudget` in namespace → **warn**

---

### 10. Warning Events
Scans `Warning` events in the namespace from the last 1 hour.

- > 5 warnings in last 1h → **warn**
- > 20 warnings in last 1h → **fail**
- Lists top 20 events by count

---

## Output Formats

### JSON (default)

```json
{
  "report": "enterprise-kyverno-health",
  "generated_at": "2026-12-01T08:56:40Z",
  "namespace": "kyverno",
  "overall_status": "warn",
  "checks": [
    {
      "check": "aurora_postgres",
      "status": "pass",
      "host": "my-aurora.cluster.us-east-1.rds.amazonaws.com",
      "database": "policies",
      "secret": "timescaledb",
      "policies_namespace": "prod",
      "sub_checks": [
        {"check": "secret",          "status": "pass"},
        {"check": "reachability",    "status": "pass", "endpoint": "my-aurora...:5432"},
        {"check": "connection_pool", "status": "pass",
         "active_connections": 3, "idle_connections": 9, "total_connections": 12}
      ]
    },
    {
      "check": "cluster_report_counts",
      "status": "warn",
      "summary": {"total_clusters": 4, "total_results": 264},
      "clusters": [
        {"cluster_id": "cluster-prod-us-east-1", "total_results": 120,
         "results_last_24h": 120, "last_result": "0h ago", "status": "pass"},
        {"cluster_id": "cluster-dev-us-east-1",  "total_results": 12,
         "results_last_24h": 0,   "last_result": "36h ago", "status": "warn"}
      ]
    }
  ]
}
```

### HTML (`--html`)

A self-contained, single-file HTML report with:

- **Dark header** with overall status badge (HEALTHY / DEGRADED / CRITICAL) and timestamp
- **10 summary cards** — color-coded green/amber/red per check, responsive grid layout
- **Detail table per check** — row-highlighted by status, with inline reasons
- **Per-cluster report breakdown** — sortable table showing total results, last-24h activity, and last-seen per cluster; stale clusters highlighted in amber
- **Footer** with generation metadata

The file is written to the current directory as `kyverno-health-YYYYMMDD-HHMMSS.html`. No external dependencies — the file is fully self-contained and can be emailed or shared directly.

---

## RBAC

The script requires read access to cluster resources plus permission to create short-lived pods in `POLICIES_NAMESPACE` for Aurora connectivity checks.

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: kyverno-health-reader
rules:
  - apiGroups: ["apps"]
    resources: ["deployments", "statefulsets"]
    verbs: ["get", "list"]
  - apiGroups: [""]
    resources: ["pods", "events", "secrets"]
    verbs: ["get", "list"]
  - apiGroups: ["admissionregistration.k8s.io"]
    resources: ["validatingwebhookconfigurations", "mutatingwebhookconfigurations"]
    verbs: ["get", "list"]
  - apiGroups: ["apiextensions.k8s.io"]
    resources: ["customresourcedefinitions"]
    verbs: ["get", "list"]
  - apiGroups: ["kyverno.io"]
    resources: ["clusterpolicies", "policies", "policyexceptions"]
    verbs: ["get", "list"]
  - apiGroups: ["wgpolicyk8s.io"]
    resources: ["clusterpolicyreports", "policyreports"]
    verbs: ["get", "list"]
  - apiGroups: ["policy"]
    resources: ["poddisruptionbudgets"]
    verbs: ["get", "list"]
---
# Namespaced — allows spinning up the temp postgres:16-alpine pod
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: kyverno-health-pod-runner
  namespace: prod          # set to POLICIES_NAMESPACE
rules:
  - apiGroups: [""]
    resources: ["pods"]
    verbs: ["create", "delete", "get", "watch"]
```

---

## Running on another machine

```bash
# 1. Download
curl -fsSL https://raw.githubusercontent.com/nirmata/kyverno-health-check-script/main/kyverno-health.sh \
  -o kyverno-health.sh && chmod +x kyverno-health.sh

# 2. Point kubectl at the target cluster
kubectl config use-context <context-name>

# 3. Run
POLICIES_NAMESPACE=prod \
AURORA_SCHEMA=policies-prod \
  ./kyverno-health.sh kyverno --html
```

---

## CI Integration

```yaml
# .github/workflows/kyverno-health.yml
- name: Kyverno Health Check
  env:
    POLICIES_NAMESPACE: prod
    AURORA_SCHEMA: policies-prod
  run: |
    chmod +x kyverno-health.sh
    ./kyverno-health.sh kyverno | tee kyverno-report.json
  # exit 1 = warn (consider non-blocking), exit 2 = fail (block CI)

- name: Generate HTML report
  if: always()
  run: |
    POLICIES_NAMESPACE=prod AURORA_SCHEMA=policies-prod \
      ./kyverno-health.sh kyverno --html

- uses: actions/upload-artifact@v4
  if: always()
  with:
    name: kyverno-health-report
    path: kyverno-health-*.html
```

---

## Status Escalation

The `overall_status` is the worst status across all checks:

```
pass  →  no issues
warn  →  at least one warning, no failures
fail  →  at least one failure (shown as CRITICAL in HTML)
```

Within a check, severity escalates but never de-escalates: a check that finds a warning and then a failure reports `fail`.
