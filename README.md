# kyverno-health-check-script

A single-file bash script that runs a comprehensive health check against an Enterprise Kyverno installation and produces either a **JSON report** (for CI/automation) or a **self-contained HTML report** (for human review).

---

## Requirements

| Tool | Purpose |
|------|---------|
| `kubectl` | Cluster access (current context is used) |
| `jq` ≥ 1.6 | JSON processing |
| `openssl` | TLS certificate expiry parsing |
| `kubectl top` (metrics-server) | etcd memory check (optional — skipped gracefully if unavailable) |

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

### 2. etcd (Enterprise)
Checks the `kyverno-etcd` StatefulSet (Enterprise Kyverno only).

- Ready replicas vs desired → **fail** if mismatched
- Per-pod memory via `kubectl top`:
  - > 1500 Mi → **fail**
  - > 1000 Mi → **warn**

> OSS Kyverno does not ship a dedicated etcd; this check reports **fail** if the StatefulSet is absent.

---

### 3. Webhook Configurations
Checks all `ValidatingWebhookConfiguration` and `MutatingWebhookConfiguration` resources matching `kyverno`.

- Missing configurations → **fail**
- `timeoutSeconds > 25` → **warn** (API server hard limit is 30s)
- Reports count of `failurePolicy: Fail` hooks (informational — these block all admission if Kyverno is down)

---

### 4. TLS Certificates
Inspects every `kubernetes.io/tls` Secret in the namespace.

- Already expired → **fail**
- Expiring within `CERT_WARN_DAYS` (default 30) → **warn**
- No TLS secrets found → **warn** (certs may be managed externally by cert-manager)

---

### 5. Custom Resource Definitions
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

### 6. Policies
Checks all `ClusterPolicy` and `Policy` resources across all namespaces.

- Any policy with a `False` condition → **fail**, with the error message captured
- Zero policies installed → **warn**
- Reports: total, ready, errors, audit vs enforce split, active `PolicyException` count

---

### 7. Policy Reports
Aggregates `ClusterPolicyReport` and `PolicyReport` summaries.

- Any `error` entries (Kyverno evaluation failures) → **fail**
- Any `fail` entries (policy violations) → **warn**
- Reports not updated in > 2 hours (background scanner may be stuck) → **warn**
- Lists top 10 most-violated policies by violation count

---

### 8. High Availability
- Admission controller < 3 replicas → **warn**
- Other controllers < 2 replicas → **warn**
- No `PodDisruptionBudget` in namespace → **warn**

---

### 9. Warning Events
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
  "generated_at": "2026-11-30T07:39:12Z",
  "namespace": "kyverno",
  "overall_status": "warn",
  "checks": [
    {
      "check": "pods",
      "status": "warn",
      "deployments": [
        {
          "name": "kyverno-admission-controller",
          "status": "warn",
          "desired": 1,
          "ready": 1,
          "max_restarts": 13,
          "reason": "high restart count: 13"
        }
      ]
    },
    ...
  ]
}
```

### HTML (`--html`)

A self-contained, single-file HTML report with:

- **Dark header** with overall status badge (HEALTHY / DEGRADED / CRITICAL) and timestamp
- **9 summary cards** — color-coded green/amber/red per check, responsive grid layout
- **Detail table per check** — sortable, row-highlighted by status, with inline reasons
- **Footer** with generation metadata

The file is written to the current directory as `kyverno-health-YYYYMMDD-HHMMSS.html`. No external dependencies — the file is fully self-contained and can be emailed or shared directly.

![HTML Report Example](docs/report-screenshot.png)

---

## CI Integration

```yaml
# .github/workflows/kyverno-health.yml
- name: Kyverno Health Check
  run: |
    chmod +x kyverno-health.sh
    ./kyverno-health.sh kyverno | tee kyverno-report.json
  # exit 1 = warn (don't fail CI), exit 2 = fail (fail CI)

- name: Upload HTML report
  if: always()
  run: ./kyverno-health.sh kyverno --html
- uses: actions/upload-artifact@v4
  if: always()
  with:
    name: kyverno-health-report
    path: kyverno-health-*.html
```

---

## Status Escalation Rules

The `overall_status` is the worst status across all checks:

```
pass  →  no issues
warn  →  at least one warning, no failures
fail  →  at least one failure (reported as CRITICAL)
```

Within a check, severity escalates but never de-escalates: a check that finds a warning and then a failure reports `fail`.

---

## Notes for Enterprise Kyverno

- The **etcd check** (`check: etcd`) is specific to Enterprise Kyverno, which ships a dedicated `kyverno-etcd` StatefulSet in the same namespace. OSS Kyverno will always show this check as `fail` — this is expected.
- Enterprise deployments typically run the admission controller at 3+ replicas with dedicated node pools. The HA check thresholds reflect these recommendations.
- If using **cert-manager** to manage Kyverno's TLS certificates, the TLS check may show `warn: no TLS secrets found`. This is expected and can be ignored.
