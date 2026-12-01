#!/usr/bin/env bash
# ============================================================
# kyverno-health.sh — Enterprise Kyverno Health Report
#
# Usage:  ./kyverno-health.sh [namespace] [--html]
#         CERT_WARN_DAYS=14 ./kyverno-health.sh prod-kyverno --html
#
# Aurora/TimescaleDB secret (default: "timescaledb" in namespace):
#   Keys: TIMESCALE_DB_HOST, TIMESCALE_DB_NAME,
#         TIMESCALE_DB_USERNAME, TIMESCALE_DB_PASSWORD
#   Override: AURORA_SECRET_NAME=my-secret ./kyverno-health.sh
#
# Output: JSON to stdout (default); HTML report file with --html.
#         Progress always goes to stderr.
# Exit:   0 = all pass  |  1 = any warn  |  2 = any fail
# ============================================================

set -uo pipefail

NAMESPACE="kyverno"
HTML_MODE=false
CERT_WARN_DAYS="${CERT_WARN_DAYS:-30}"
AURORA_SECRET_NAME="${AURORA_SECRET_NAME:-timescaledb}"
# Namespace where the Aurora secret lives and where temp psql pods are spawned.
# policies-service runs in a different namespace (e.g. "prod") that has network
# access to Aurora — set this to match your deployment.
POLICIES_NAMESPACE="${POLICIES_NAMESPACE:-${NAMESPACE}}"
# Schema used by policies-service (nirmata.timescale.schema.name).
# Pattern: policies-<env>  e.g. policies-prod, policies-staging
AURORA_SCHEMA="${AURORA_SCHEMA:-public}"
TIMESTAMP=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

for _arg in "$@"; do
  case "$_arg" in
    --html|-H) HTML_MODE=true ;;
    *)         NAMESPACE="$_arg" ;;
  esac
done

# ── helpers ────────────────────────────────────────────────
log() { printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }

k()   { kubectl --namespace "$NAMESPACE" "$@" 2>/dev/null; }

merge_status() {
  local cur="$1" new="$2"
  case "$cur" in
    fail) echo "fail" ;;
    warn) [[ "$new" == "fail" ]] && echo "fail" || echo "warn" ;;
    pass) echo "$new" ;;
  esac
}

# ── shared: cross-platform timeout ────────────────────────
# macOS ships perl but not GNU timeout; Linux has timeout.
_timeout() {
  local secs="$1"; shift
  if   command -v timeout  &>/dev/null; then timeout  "$secs" "$@"
  elif command -v gtimeout &>/dev/null; then gtimeout "$secs" "$@"
  else perl -e "alarm $secs; exec @ARGV or die" -- "$@"
  fi
}

# ── shared: temp postgres pod ──────────────────────────────
# Spins up a postgres:16-alpine pod in POLICIES_NAMESPACE, runs SQL,
# streams stdout, then self-deletes (--rm). Times out after 90s.
# Usage: _psql_pod <label> <host> <user> <pass> <db> <sql>
_psql_pod() {
  local label="$1" host="$2" user="$3" pass="$4" db="$5" sql="$6"
  local pod="kyverno-hlth-${label}-$$"
  # Combine SET + user SQL into one -c so psql emits no intermediate command tags.
  # grep -v filters kubectl's "pod X deleted" line that some versions print to stdout.
  # PGOPTIONS sets search_path at connect time — no SQL SET command, no output noise.
  _timeout 90 kubectl run "$pod" \
    --rm --restart=Never --image=postgres:16-alpine \
    --namespace="$POLICIES_NAMESPACE" \
    --env="PGPASSWORD=$pass" \
    --env="PGOPTIONS=-c search_path=\"$AURORA_SCHEMA\",public" \
    -i \
    -- psql -h "$host" -U "$user" -d "$db" \
       -t -A -F'|' -c "$sql" \
    2>/dev/null | grep -v "^pod "
}

# ── 1. DEPLOYMENTS ────────────────────────────────────────
check_pods() {
  log "Checking deployments..."
  local overall="pass" items="[]"

  for dep in \
    "kyverno-admission-controller" \
    "kyverno-background-controller" \
    "kyverno-cleanup-controller" \
    "kyverno-reports-controller"
  do
    local raw
    raw=$(kubectl get deployment "$dep" -n "$NAMESPACE" -o json 2>/dev/null || true)

    if [[ -z "$raw" ]]; then
      items=$(jq -n --argjson a "$items" --arg n "$dep" \
        '$a + [{name:$n, status:"fail", reason:"deployment not found"}]')
      overall="fail"; continue
    fi

    local desired ready
    desired=$(echo "$raw" | jq '.spec.replicas // 1')
    ready=$(echo "$raw"   | jq '.status.readyReplicas // 0')

    local selector
    selector=$(echo "$raw" | jq -r \
      '.spec.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(",")')
    local pods
    pods=$(kubectl get pods -n "$NAMESPACE" -l "$selector" -o json 2>/dev/null \
           || echo '{"items":[]}')

    local crashloop oom restarts
    crashloop=$(echo "$pods" | jq \
      '[.items[].status.containerStatuses[]?
        | select(.state.waiting.reason=="CrashLoopBackOff")] | length')
    oom=$(echo "$pods" | jq \
      '[.items[].status.containerStatuses[]?
        | select(.lastState.terminated.reason=="OOMKilled")] | length')
    restarts=$(echo "$pods" | jq \
      '[.items[].status.containerStatuses[]?.restartCount]
       | if length==0 then 0 else max end')

    local dep_status="pass" reason=""
    if   [[ "$crashloop" -gt 0 ]]; then
      dep_status="fail"; reason="CrashLoopBackOff on $crashloop container(s)"; overall="fail"
    elif [[ "$oom" -gt 0 ]]; then
      dep_status="warn"; reason="OOMKilled in recent history"
      overall=$(merge_status "$overall" "warn")
    elif [[ "$ready" -lt "$desired" ]]; then
      dep_status="fail"; reason="${ready}/${desired} replicas ready"; overall="fail"
    elif [[ "$restarts" -gt 10 ]]; then
      dep_status="warn"; reason="high restart count: $restarts"
      overall=$(merge_status "$overall" "warn")
    fi

    items=$(jq -n \
      --argjson a  "$items"    --arg     n   "$dep" \
      --arg     st "$dep_status" --argjson d "$desired" \
      --argjson r  "$ready"    --argjson cr "$crashloop" \
      --argjson om "$oom"      --argjson rs "$restarts" \
      --arg     re "$reason" \
      '$a + [{
        name:$n, status:$st,
        desired:$d, ready:$r,
        crashloop_containers:$cr,
        oomkilled_recent:$om,
        max_restarts:$rs,
        reason:(if $re=="" then null else $re end)
      }]')
  done

  jq -n --arg s "$overall" --argjson items "$items" \
    '{check:"pods", status:$s, deployments:$items}'
}

# ── 2. AURORA / TIMESCALEDB ────────────────────────────────
# Reads creds from the K8s secret, spins up a temp postgres:16-alpine
# pod in POLICIES_NAMESPACE (which has network access to Aurora) to run
# pg_isready and pg_stat_activity — no exec into application pods needed.
check_aurora() {
  log "Checking Aurora / TimescaleDB..."
  local overall="pass" checks="[]"

  # ── 2a. Secret exists and has all required keys ──
  local secret_raw
  secret_raw=$(kubectl get secret "$AURORA_SECRET_NAME" -n "$POLICIES_NAMESPACE" -o json 2>/dev/null || true)

  local secret_status="pass" secret_reason=""
  if [[ -z "$secret_raw" ]]; then
    secret_status="fail"
    secret_reason="secret '$AURORA_SECRET_NAME' not found in namespace $POLICIES_NAMESPACE"
    overall="fail"
  else
    local missing_keys=""
    for key in TIMESCALE_DB_HOST TIMESCALE_DB_NAME TIMESCALE_DB_USERNAME TIMESCALE_DB_PASSWORD; do
      local val
      val=$(echo "$secret_raw" | jq -r --arg k "$key" '.data[$k] // empty')
      [[ -z "$val" ]] && missing_keys="${missing_keys}${key} "
    done
    if [[ -n "$missing_keys" ]]; then
      secret_status="warn"
      secret_reason="missing keys: ${missing_keys% }"
      overall=$(merge_status "$overall" "warn")
    fi
  fi

  checks=$(jq -n --argjson a "$checks" \
    --arg st "$secret_status" --arg sn "$AURORA_SECRET_NAME" --arg re "$secret_reason" \
    '$a + [{check:"secret", secret_name:$sn, status:$st,
             reason:(if $re=="" then null else $re end)}]')

  # ── 2b. Extract connection details ──
  local db_host db_name db_user db_pass
  db_host=$(echo "$secret_raw" | jq -r '.data.TIMESCALE_DB_HOST // ""' | base64 -d 2>/dev/null || true)
  db_name=$(echo "$secret_raw" | jq -r '.data.TIMESCALE_DB_NAME // ""' | base64 -d 2>/dev/null || true)
  db_user=$(echo "$secret_raw" | jq -r '.data.TIMESCALE_DB_USERNAME // ""' | base64 -d 2>/dev/null || true)
  db_pass=$(echo "$secret_raw" | jq -r '.data.TIMESCALE_DB_PASSWORD // ""' | base64 -d 2>/dev/null || true)

  # ── 2c. Reachability — SELECT 1 via temp postgres pod ──
  local reach_status="pass" reach_reason="" pg_host_port=""
  if [[ -n "$db_host" ]]; then
    local probe_out
    probe_out=$(_psql_pod "probe" "$db_host" "$db_user" "$db_pass" "$db_name" "SELECT 1;" 2>/dev/null || true)
    if [[ "$probe_out" != "1" ]]; then
      reach_status="fail"
      reach_reason="SELECT 1 failed — Aurora unreachable from $POLICIES_NAMESPACE (got: '${probe_out:-empty}')"
      overall="fail"
    else
      pg_host_port="$db_host:5432"
    fi
  else
    reach_status="warn"
    reach_reason="db host unknown (secret missing or unreadable)"
    overall=$(merge_status "$overall" "warn")
  fi

  checks=$(jq -n --argjson a "$checks" \
    --arg st "$reach_status" --arg ep "$pg_host_port" --arg re "$reach_reason" \
    '$a + [{check:"reachability", endpoint:$ep, status:$st,
             reason:(if $re=="" then null else $re end)}]')

  # ── 2d. Connection pool — query pg_stat_activity via temp pod ──
  # Shows real server-side connection counts; no reliance on app metrics.
  local pool_status="pass" pool_reason="" active_conns="null" idle_conns="null" total_conns="null"
  if [[ -n "$db_host" && "$reach_status" == "pass" ]]; then
    local pool_sql="SELECT
      count(*) FILTER (WHERE state='active') AS active,
      count(*) FILTER (WHERE state='idle')   AS idle,
      count(*)                               AS total
    FROM pg_stat_activity WHERE datname=current_database();"

    local pool_out
    pool_out=$(_psql_pod "pool" "$db_host" "$db_user" "$db_pass" "$db_name" "$pool_sql" || true)
    if [[ -n "$pool_out" ]]; then
      IFS='|' read -r active_conns idle_conns total_conns <<< "$pool_out"
      active_conns="${active_conns// /}"
      idle_conns="${idle_conns// /}"
      total_conns="${total_conns// /}"
      # Warn if total > 80 (Aurora default max_connections is typically 100–1000)
      if [[ "$total_conns" =~ ^[0-9]+$ && "$total_conns" -gt 80 ]]; then
        pool_status="warn"
        pool_reason="$total_conns total connections — check Aurora max_connections parameter"
        overall=$(merge_status "$overall" "warn")
      fi
    else
      pool_status="warn"
      pool_reason="could not query pg_stat_activity — temp pod may lack permission"
      overall=$(merge_status "$overall" "warn")
    fi
  else
    pool_status="warn"
    pool_reason="skipped — Aurora unreachable or host unknown"
  fi

  checks=$(jq -n --argjson a "$checks" \
    --arg     st "$pool_status" \
    --argjson ac "${active_conns:-null}" \
    --argjson ic "${idle_conns:-null}" \
    --argjson tc "${total_conns:-null}" \
    --arg     re "$pool_reason" \
    '$a + [{check:"connection_pool",
             active_connections:$ac, idle_connections:$ic, total_connections:$tc,
             status:$st, reason:(if $re=="" then null else $re end)}]')

  jq -n \
    --arg  s  "$overall" \
    --arg  sn "$AURORA_SECRET_NAME" \
    --arg  h  "${db_host:-unknown}" \
    --arg  db "${db_name:-unknown}" \
    --arg  pn "$POLICIES_NAMESPACE" \
    --argjson c "$checks" \
    '{check:"aurora_postgres", status:$s,
      host:$h, database:$db, secret:$sn, policies_namespace:$pn, sub_checks:$c}'
}

# ── 2e. PER-CLUSTER REPORT BREAKDOWN ───────────────────────
# Spins up a temp postgres:16-alpine pod in POLICIES_NAMESPACE and
# queries policyreportresult to show per-cluster report result counts.
check_cluster_report_counts() {
  log "Checking per-cluster report counts in Aurora..."
  local overall="pass"

  local secret_raw
  secret_raw=$(kubectl get secret "$AURORA_SECRET_NAME" -n "$POLICIES_NAMESPACE" -o json 2>/dev/null || true)
  if [[ -z "$secret_raw" ]]; then
    jq -n '{check:"cluster_report_counts", status:"fail",
            reason:"aurora secret not found — skipping cluster report query"}'
    return
  fi

  local db_host db_name db_user db_pass
  db_host=$(echo "$secret_raw" | jq -r '.data.TIMESCALE_DB_HOST // ""' | base64 -d 2>/dev/null || true)
  db_name=$(echo "$secret_raw" | jq -r '.data.TIMESCALE_DB_NAME // ""' | base64 -d 2>/dev/null || true)
  db_user=$(echo "$secret_raw" | jq -r '.data.TIMESCALE_DB_USERNAME // ""' | base64 -d 2>/dev/null || true)
  db_pass=$(echo "$secret_raw" | jq -r '.data.TIMESCALE_DB_PASSWORD // ""' | base64 -d 2>/dev/null || true)

  if [[ -z "$db_host" || -z "$db_name" ]]; then
    jq -n '{check:"cluster_report_counts", status:"warn",
            reason:"aurora credentials incomplete — skipping cluster report query"}'
    return
  fi

  # policyreportresult.cluster_id groups by cluster; created_on is epoch-millis
  local sql="SELECT
    COALESCE(cluster_id, 'unknown') AS cluster_id,
    COUNT(*)                        AS total_results,
    COUNT(*) FILTER (
      WHERE created_on >= EXTRACT(EPOCH FROM NOW() - INTERVAL '24 hours') * 1000
    )                               AS results_last_24h,
    MAX(created_on)                 AS last_result_epoch_ms
  FROM policyreportresult
  WHERE cluster_id IS NOT NULL
  GROUP BY cluster_id
  ORDER BY total_results DESC
  LIMIT 50;"

  local query_out
  query_out=$(_psql_pod "clusterrpt" "$db_host" "$db_user" "$db_pass" "$db_name" "$sql" || true)

  if [[ -z "$query_out" ]]; then
    jq -n '{check:"cluster_report_counts", status:"warn",
            reason:"query returned no results — temp pod may lack Aurora network access or no data yet"}'
    return
  fi

  # Parse pipe-delimited output into JSON
  local clusters="[]" now_epoch
  now_epoch=$(date +%s)

  while IFS='|' read -r cluster_id total last24h last_ms; do
    [[ -z "$cluster_id" ]] && continue
    local last_seen="null"
    if [[ "$last_ms" =~ ^[0-9]+$ ]]; then
      local last_epoch=$(( last_ms / 1000 ))
      local hours_ago=$(( (now_epoch - last_epoch) / 3600 ))
      last_seen="${hours_ago}h ago"
    fi

    local c_status="pass"
    # Warn if a cluster has written zero results in last 24h but has total > 0
    if [[ "$last24h" -eq 0 && "$total" -gt 0 ]]; then
      c_status="warn"
      overall=$(merge_status "$overall" "warn")
    fi

    clusters=$(jq -n \
      --argjson a  "$clusters" \
      --arg     ci "$cluster_id" \
      --argjson t  "${total:-0}" \
      --argjson l  "${last24h:-0}" \
      --arg     ls "$last_seen" \
      --arg     st "$c_status" \
      '$a + [{cluster_id:$ci, total_results:$t,
               results_last_24h:$l, last_result:$ls, status:$st}]')
  done <<< "$query_out"

  local total_clusters total_results
  total_clusters=$(jq 'length' <<< "$clusters")
  total_results=$(jq '[.[].total_results] | add // 0' <<< "$clusters")

  jq -n \
    --arg  s  "$overall" \
    --argjson tc "$total_clusters" \
    --argjson tr "$total_results" \
    --argjson cl "$clusters" \
    '{check:"cluster_report_counts", status:$s,
      summary:{total_clusters:$tc, total_results:$tr},
      clusters:$cl}'
}

# ── 3. WEBHOOKS ───────────────────────────────────────────
check_webhooks() {
  log "Checking webhooks..."
  local overall="pass" items="[]"

  local all_whc
  all_whc=$(kubectl get \
    validatingwebhookconfigurations,mutatingwebhookconfigurations \
    -o json 2>/dev/null \
    | jq '[.items[] | select(.metadata.name | test("kyverno"))]')

  local vwh_count mwh_count
  vwh_count=$(echo "$all_whc" | jq \
    '[.[] | select(.kind=="ValidatingWebhookConfiguration")] | length')
  mwh_count=$(echo "$all_whc" | jq \
    '[.[] | select(.kind=="MutatingWebhookConfiguration")] | length')

  if [[ "$vwh_count" -eq 0 ]]; then
    items=$(jq -n --argjson a "$items" \
      '$a + [{type:"ValidatingWebhookConfiguration", status:"fail",
               reason:"no kyverno ValidatingWebhookConfiguration found"}]')
    overall="fail"
  fi
  if [[ "$mwh_count" -eq 0 ]]; then
    items=$(jq -n --argjson a "$items" \
      '$a + [{type:"MutatingWebhookConfiguration", status:"fail",
               reason:"no kyverno MutatingWebhookConfiguration found"}]')
    overall="fail"
  fi

  local count
  count=$(echo "$all_whc" | jq 'length')

  for i in $(seq 0 $((count - 1))); do
    local whc_name whc_type hooks fp_fail timeout_warn n_hooks
    whc_name=$(echo "$all_whc" | jq -r ".[$i].metadata.name")
    whc_type=$(echo "$all_whc" | jq -r ".[$i].kind")
    hooks=$(echo "$all_whc"    | jq ".[$i].webhooks // []")

    fp_fail=$(echo "$hooks"      | jq '[.[] | select(.failurePolicy=="Fail")] | length')
    timeout_warn=$(echo "$hooks" | jq '[.[] | select((.timeoutSeconds // 10) > 25)] | length')
    n_hooks=$(echo "$hooks" | jq 'length')

    local whc_status="pass" reason=""
    if [[ "$timeout_warn" -gt 0 ]]; then
      whc_status="warn"
      reason="$timeout_warn webhook(s) with timeoutSeconds > 25"
      overall=$(merge_status "$overall" "warn")
    fi

    items=$(jq -n \
      --argjson a "$items"   --arg     nm  "$whc_name" \
      --arg     tp "$whc_type" --arg   st  "$whc_status" \
      --argjson nh "$n_hooks" --argjson fp "$fp_fail" \
      --argjson tw "$timeout_warn" --arg re "$reason" \
      '$a + [{
        name:$nm, type:$tp, status:$st,
        webhook_count:$nh,
        failure_policy_fail_count:$fp,
        timeout_warnings:$tw,
        reason:(if $re=="" then null else $re end)
      }]')
  done

  jq -n --arg s "$overall" --argjson items "$items" \
    '{check:"webhooks", status:$s, configurations:$items}'
}

# ── 4. TLS CERTIFICATES ───────────────────────────────────
check_tls_certs() {
  log "Checking TLS certificates..."
  local overall="pass" items="[]"

  local secrets
  secrets=$(kubectl get secrets -n "$NAMESPACE" -o json 2>/dev/null \
    | jq -r '.items[] | select(.type=="kubernetes.io/tls") | .metadata.name')

  while IFS= read -r secret; do
    [[ -z "$secret" ]] && continue

    local cert_b64 cert_pem expiry_date
    cert_b64=$(kubectl get secret "$secret" -n "$NAMESPACE" \
      -o jsonpath='{.data.tls\.crt}' 2>/dev/null || true)
    [[ -z "$cert_b64" ]] && continue

    cert_pem=$(echo "$cert_b64" | base64 -d 2>/dev/null || true)
    [[ -z "$cert_pem" ]] && continue

    expiry_date=$(echo "$cert_pem" | openssl x509 -noout -enddate 2>/dev/null \
      | cut -d= -f2 || true)
    [[ -z "$expiry_date" ]] && continue

    local expiry_epoch now_epoch days
    expiry_epoch=$(date -d "$expiry_date" +%s 2>/dev/null \
      || date -j -f "%b %d %H:%M:%S %Y %Z" "$expiry_date" +%s 2>/dev/null \
      || echo 0)
    now_epoch=$(date +%s)
    days=$(( (expiry_epoch - now_epoch) / 86400 ))

    local cert_status="pass" reason=""
    if   [[ "$days" -lt 0 ]]; then
      cert_status="fail"; reason="EXPIRED ${days#-} days ago"; overall="fail"
    elif [[ "$days" -lt "$CERT_WARN_DAYS" ]]; then
      cert_status="warn"; reason="expires in $days days"
      overall=$(merge_status "$overall" "warn")
    fi

    items=$(jq -n \
      --argjson a "$items" --arg sec "$secret" \
      --arg st "$cert_status" --arg exp "$expiry_date" \
      --argjson d "$days" --arg re "$reason" \
      '$a + [{secret:$sec, status:$st, expires:$exp,
               days_remaining:$d,
               reason:(if $re=="" then null else $re end)}]')
  done <<< "$secrets"

  if [[ "$(echo "$items" | jq 'length')" -eq 0 ]]; then
    jq -n '{check:"tls_certs", status:"warn",
            reason:"no TLS secrets found — certs may be managed externally", certs:[]}'
    return
  fi

  jq -n --arg s "$overall" --argjson items "$items" \
    '{check:"tls_certs", status:$s, certs:$items}'
}

# ── 5. CRDs ────────────────────────────────────────────────
check_crds() {
  log "Checking CRDs..."
  local overall="pass" items="[]"

  local expected_crds=(
    "clusterpolicies.kyverno.io"
    "policies.kyverno.io"
    "policyexceptions.kyverno.io"
    "clusteradmissionreports.kyverno.io"
    "admissionreports.kyverno.io"
    "clusterbackgroundscanreports.kyverno.io"
    "backgroundscanreports.kyverno.io"
    "clusterpolicyreports.wgpolicyk8s.io"
    "policyreports.wgpolicyk8s.io"
    "updaterequests.kyverno.io"
    "cleanuppolicies.kyverno.io"
    "clustercleanuppolicies.kyverno.io"
  )

  for crd in "${expected_crds[@]}"; do
    local raw crd_status established reason
    raw=$(kubectl get crd "$crd" -o json 2>/dev/null || true)

    if [[ -z "$raw" ]]; then
      crd_status="fail"; reason="not found"; overall="fail"
    else
      established=$(echo "$raw" | jq -r \
        '.status.conditions[]? | select(.type=="Established") | .status')
      if [[ "$established" == "True" ]]; then
        crd_status="pass"; reason=""
      else
        crd_status="fail"; reason="not Established"; overall="fail"
      fi
    fi

    items=$(jq -n \
      --argjson a "$items" --arg crd "$crd" \
      --arg st "$crd_status" --arg re "$reason" \
      '$a + [{crd:$crd, status:$st,
               reason:(if $re=="" then null else $re end)}]')
  done

  jq -n --arg s "$overall" --argjson items "$items" \
    '{check:"crds", status:$s, custom_resource_definitions:$items}'
}

# ── 6. POLICIES ────────────────────────────────────────────
check_policies() {
  log "Checking policies..."
  local overall="pass"

  local all_policies
  all_policies=$(kubectl get clusterpolicy,policy -A -o json 2>/dev/null \
    || echo '{"items":[]}')

  local total ready error audit enforce
  total=$(echo "$all_policies"   | jq '.items | length')
  ready=$(echo "$all_policies"   | jq \
    '[.items[] | .status.conditions[]?
       | select(.type=="Ready" and .status=="True")] | length')
  error=$(echo "$all_policies"   | jq \
    '[.items[] | .status.conditions[]?
       | select(.status=="False")] | length')
  audit=$(echo "$all_policies"   | jq \
    '[.items[] | select(.spec.validationFailureAction=="audit")] | length')
  enforce=$(echo "$all_policies" | jq \
    '[.items[] | select(.spec.validationFailureAction=="enforce")] | length')

  local error_policies="[]"
  if [[ "$error" -gt 0 ]]; then
    overall="fail"
    error_policies=$(echo "$all_policies" | jq \
      '[.items[] |
         select(any(.status.conditions[]?; .status=="False"))
         | {name:.metadata.name,
            namespace:(.metadata.namespace // "cluster-scoped"),
            message:(.status.conditions[]? | select(.status=="False") | .message)}]')
  fi

  [[ "$total" -eq 0 ]] && overall=$(merge_status "$overall" "warn")

  local exceptions
  exceptions=$(kubectl get policyexception -A -o json 2>/dev/null \
    | jq '.items | length' || echo 0)

  jq -n \
    --arg  s  "$overall" \
    --argjson t  "$total"   --argjson r "$ready" \
    --argjson e  "$error"   --argjson au "$audit" \
    --argjson en "$enforce" --argjson ex "$exceptions" \
    --argjson ep "$error_policies" \
    '{check:"policies", status:$s,
      summary:{total:$t, ready:$r, error:$e, audit:$au, enforce:$en, exceptions:$ex},
      error_policies:$ep}'
}

# ── 7. POLICY REPORTS ──────────────────────────────────────
check_policy_reports() {
  log "Checking policy reports..."
  local overall="pass"

  local all
  all=$(kubectl get clusterpolicyreport,policyreport -A -o json 2>/dev/null \
        || echo '{"items":[]}')

  local reports pass fail warn error skip
  reports=$(echo "$all" | jq '.items | length')
  pass=$(echo  "$all"   | jq '[.items[].summary.pass  // 0] | add // 0')
  fail=$(echo  "$all"   | jq '[.items[].summary.fail  // 0] | add // 0')
  warn=$(echo  "$all"   | jq '[.items[].summary.warn  // 0] | add // 0')
  error=$(echo "$all"   | jq '[.items[].summary.error // 0] | add // 0')
  skip=$(echo  "$all"   | jq '[.items[].summary.skip  // 0] | add // 0')

  local now_epoch stale
  now_epoch=$(date +%s)
  stale=$(echo "$all" | jq \
    --argjson now "$now_epoch" \
    '[.items[] |
       .metadata.creationTimestamp
       | if . then (strptime("%Y-%m-%dT%H:%M:%SZ") | mktime) else 0 end
       | select(($now - .) > 7200)] | length' 2>/dev/null || echo 0)

  [[ "$error" -gt 0 ]] && overall="fail"
  [[ "$fail"  -gt 0 ]] && overall=$(merge_status "$overall" "warn")
  [[ "$stale" -gt 0 ]] && overall=$(merge_status "$overall" "warn")

  local top_failures
  top_failures=$(echo "$all" | jq \
    '[.items[].results[]? | select(.result=="fail")]
     | group_by(.policy)
     | map({policy:.[0].policy, violations:length})
     | sort_by(-.violations) | .[0:10]' 2>/dev/null || echo "[]")

  jq -n \
    --arg  s  "$overall" \
    --argjson rc "$reports" \
    --argjson p  "$pass"  --argjson f  "$fail" \
    --argjson w  "$warn"  --argjson e  "$error" \
    --argjson sk "$skip"  --argjson st "$stale" \
    --argjson tf "$top_failures" \
    '{check:"policy_reports", status:$s,
      summary:{reports:$rc, pass:$p, fail:$f, warn:$w, error:$e, skip:$sk, stale:$st},
      top_failing_policies:$tf}'
}

# ── 8. HIGH AVAILABILITY ───────────────────────────────────
check_ha() {
  log "Checking high availability..."
  local overall="pass" dep_items="[]"

  for dep in \
    "kyverno-admission-controller" \
    "kyverno-background-controller" \
    "kyverno-cleanup-controller" \
    "kyverno-reports-controller"
  do
    local raw replicas
    raw=$(kubectl get deployment "$dep" -n "$NAMESPACE" -o json 2>/dev/null || true)
    [[ -z "$raw" ]] && continue
    replicas=$(echo "$raw" | jq '.spec.replicas // 1')

    local dep_status="pass" reason=""
    local min=2
    [[ "$dep" == "kyverno-admission-controller" ]] && min=3
    if [[ "$replicas" -lt "$min" ]]; then
      dep_status="warn"
      reason="$replicas replica(s), recommend ≥ $min"
      overall=$(merge_status "$overall" "warn")
    fi

    dep_items=$(jq -n \
      --argjson a "$dep_items" --arg n "$dep" \
      --argjson r "$replicas"  --arg st "$dep_status" \
      --arg re "$reason" \
      '$a + [{name:$n, replicas:$r, status:$st,
               reason:(if $re=="" then null else $re end)}]')
  done

  local pdb_count
  pdb_count=$(kubectl get pdb -n "$NAMESPACE" -o json 2>/dev/null \
    | jq '.items | length' || echo 0)
  local pdb_status="pass" pdb_reason=""
  if [[ "$pdb_count" -eq 0 ]]; then
    pdb_status="warn"
    pdb_reason="no PodDisruptionBudget in namespace"
    overall=$(merge_status "$overall" "warn")
  fi

  jq -n \
    --arg s "$overall" \
    --argjson deps "$dep_items" \
    --argjson pdb "$pdb_count" \
    --arg pst "$pdb_status" --arg pre "$pdb_reason" \
    '{check:"ha", status:$s,
      deployments:$deps,
      pod_disruption_budgets:{
        count:$pdb, status:$pst,
        reason:(if $pre=="" then null else $pre end)
      }}'
}

# ── 9. WARNING EVENTS ──────────────────────────────────────
check_events() {
  log "Checking recent warning events..."
  local overall="pass"

  local events
  events=$(kubectl get events -n "$NAMESPACE" \
    --field-selector type=Warning -o json 2>/dev/null \
    || echo '{"items":[]}')

  local total
  total=$(echo "$events" | jq '.items | length')

  local now_epoch
  now_epoch=$(date +%s)
  local recent
  recent=$(echo "$events" | jq \
    --argjson now "$now_epoch" \
    '[.items[] |
       (.lastTimestamp // .eventTime // "1970-01-01T00:00:00Z")
       | (strptime("%Y-%m-%dT%H:%M:%SZ") | mktime)
       | select(($now - .) < 3600)]
     | length' 2>/dev/null || echo 0)

  local top_events
  top_events=$(echo "$events" | jq \
    --argjson now "$now_epoch" \
    '[.items[] |
       select((
         (.lastTimestamp // .eventTime // "1970-01-01T00:00:00Z")
         | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime
         | ($now - .) < 3600))
       | {reason:.reason,
          object:(.involvedObject.kind + "/" + .involvedObject.name),
          message:.message,
          count:(.count // 1),
          last_seen:.lastTimestamp}]
     | sort_by(-.count) | .[0:20]' 2>/dev/null || echo "[]")

  if   [[ "$recent" -gt 20 ]]; then overall="fail"
  elif [[ "$recent" -gt 5  ]]; then overall="warn"
  fi

  jq -n \
    --arg s "$overall" \
    --argjson tw "$total" --argjson rc "$recent" \
    --argjson ev "$top_events" \
    '{check:"events", status:$s,
      total_warnings:$tw, warnings_last_1h:$rc, top_events:$ev}'
}

# ── HTML REPORT ────────────────────────────────────────────
format_html() {
  local report="$1"
  local outfile="kyverno-health-$(date -u +%Y%m%d-%H%M%S).html"

  # ── Top-level values ──
  local overall ns ts
  overall=$(jq -r '.overall_status' <<< "$report")
  ns=$(jq -r '.namespace' <<< "$report")
  ts=$(jq -r '.generated_at' <<< "$report")

  local overall_color overall_bg overall_label
  case "$overall" in
    pass) overall_color="#16a34a"; overall_bg="#dcfce7"; overall_label="HEALTHY"  ;;
    warn) overall_color="#d97706"; overall_bg="#fef9c3"; overall_label="DEGRADED" ;;
    fail) overall_color="#dc2626"; overall_bg="#fee2e2"; overall_label="CRITICAL" ;;
  esac

  # ── Helper: status badge HTML ──
  status_badge() {
    case "$1" in
      pass) echo '<span class="badge pass">✅ pass</span>' ;;
      warn) echo '<span class="badge warn">⚠️ warn</span>' ;;
      fail) echo '<span class="badge fail">❌ fail</span>' ;;
    esac
  }

  # ── Summary cards (one per check) ──
  local cards
  cards=$(jq -r '
    def icon: if . == "pass" then "✅" elif . == "warn" then "⚠️" else "❌" end;
    def cls:  if . == "pass" then "pass" elif . == "warn" then "warn" else "fail" end;

    (.checks[] | select(.check == "pods"))                 as $pods   |
    (.checks[] | select(.check == "aurora_postgres"))       as $aurora |
    (.checks[] | select(.check == "cluster_report_counts")) as $crc    |
    (.checks[] | select(.check == "webhooks"))              as $wh     |
    (.checks[] | select(.check == "tls_certs"))             as $certs  |
    (.checks[] | select(.check == "crds"))                  as $crds   |
    (.checks[] | select(.check == "policies"))              as $pol    |
    (.checks[] | select(.check == "policy_reports"))        as $rep    |
    (.checks[] | select(.check == "ha"))                    as $ha     |
    (.checks[] | select(.check == "events"))                as $ev     |

    ([$pods.deployments[] | select(.status=="pass")] | length) as $pods_ok |
    ($pods.deployments | length)                               as $pods_tot |
    ([$crds.custom_resource_definitions[] | select(.status=="pass")] | length) as $crds_ok |
    ($crds.custom_resource_definitions | length)               as $crds_tot |
    ($wh.configurations // [] | map(.timeout_warnings // 0) | add // 0)         as $tw |
    ($wh.configurations // [] | map(.failure_policy_fail_count // 0) | add // 0) as $fp |
    ($ha.deployments // [] | map(select(.name | test("admission"))) | .[0].replicas // 0) as $adm_r |
    ($aurora.sub_checks // [] | map(select(.check=="reachability")) | .[0].endpoint // "unknown") as $aep |
    ($crc.summary.total_clusters // 0)  as $n_clusters |
    ($crc.summary.total_results // 0)   as $n_results  |

    [
      {n:"pods",                  s:$pods.status,
       v:(($pods_ok|tostring)+"/"+($pods_tot|tostring)+" deployments ready")},
      {n:"aurora_postgres",       s:$aurora.status,
       v:($aurora.host+" / "+$aurora.database +
          (if $aep != "unknown" then " · reachable" else " · "+($aurora.reason // "check sub_checks") end) +
          (($aurora.sub_checks // [] | map(select(.check=="connection_pool" and .active_connections != null))
            | if length > 0 then " · pool: "+(.[0].active_connections|tostring)+" active" else "" end)))},
      {n:"cluster_reports",       s:$crc.status,
       v:(($n_clusters|tostring)+" clusters · "+($n_results|tostring)+" total results" +
          (if ($crc.clusters // [] | map(select(.status=="warn")) | length) > 0
           then " · ⚠️ "+($crc.clusters | map(select(.status=="warn")) | length | tostring)+" clusters with no recent activity"
           else "" end))},
      {n:"webhooks",              s:$wh.status,
       v:(($wh.configurations|length|tostring)+" configs" +
          (if $tw>0 then " · "+($tw|tostring)+" timeout warning(s)" else "" end) +
          (if $fp>0 then " · "+($fp|tostring)+" failurePolicy=Fail" else "" end))},
      {n:"tls_certs",             s:$certs.status,
       v:(if $certs.reason then $certs.reason
          else ($certs.certs|length|tostring)+" cert(s) · min "+([$certs.certs[].days_remaining]|min|tostring)+" days remaining" end)},
      {n:"crds",                  s:$crds.status,
       v:(($crds_ok|tostring)+"/"+($crds_tot|tostring)+" established")},
      {n:"policies",              s:$pol.status,
       v:(($pol.summary.total|tostring)+" total · "+($pol.summary.audit|tostring)+" audit / "+($pol.summary.enforce|tostring)+" enforce"+
          (if $pol.summary.error>0 then " · "+($pol.summary.error|tostring)+" error(s)" else "" end)+
          (if $pol.summary.exceptions>0 then " · "+($pol.summary.exceptions|tostring)+" exception(s)" else "" end))},
      {n:"policy_reports",        s:$rep.status,
       v:("✅ "+($rep.summary.pass|tostring)+" pass  ❌ "+($rep.summary.fail|tostring)+" fail  🔴 "+($rep.summary.error|tostring)+" error"+
          (if $rep.summary.stale>0 then " · "+($rep.summary.stale|tostring)+" stale" else "" end))},
      {n:"ha",                    s:$ha.status,
       v:("admission: "+($adm_r|tostring)+" replica(s) · PDB: "+($ha.pod_disruption_budgets.count|tostring))},
      {n:"events",                s:$ev.status,
       v:(($ev.warnings_last_1h|tostring)+" warnings in last 1h (total: "+($ev.total_warnings|tostring)+")")}
    ] |
    .[] |
    "<div class=\"card \(.s)\"><div class=\"card-icon\">\(.s|icon)</div><div class=\"card-name\">\(.n)</div><div class=\"card-val\">\(.v)</div></div>"
  ' <<< "$report")

  # ── Detail tables ──

  # Pods table
  local pods_rows
  pods_rows=$(jq -r '
    .checks[] | select(.check=="pods") | .deployments[] |
    "<tr class=\"\(.status)\"><td><code>\(.name)</code></td><td>\(.desired)</td><td>\(.ready)</td><td>\(.max_restarts // 0)</td><td>\(.crashloop_containers // 0)</td><td>\(.oomkilled_recent // 0)</td><td>\(.reason // "—")</td></tr>"
  ' <<< "$report")

  # Aurora sub-checks table
  local aurora_rows
  aurora_rows=$(jq -r '
    .checks[] | select(.check=="aurora_postgres") |
    (.host + " / " + .database) as $ep |
    .sub_checks[] |
    "<tr class=\"\(.status)\"><td>\(.check)</td><td>\($ep)</td><td>\(.active_connections // "—")</td><td>\(.reason // "—")</td></tr>"
  ' <<< "$report")

  # Cluster report counts table
  local cluster_rows cluster_summary
  cluster_rows=$(jq -r '
    .checks[] | select(.check=="cluster_report_counts") |
    if .clusters then
      .clusters[] |
      "<tr class=\"\(.status)\"><td><code>\(.cluster_id)</code></td><td>\(.total_results)</td><td>\(.results_last_24h)</td><td>\(.last_result // "—")</td></tr>"
    else
      "<tr><td colspan=\"4\">\(.reason // "No data")</td></tr>"
    end
  ' <<< "$report")
  cluster_summary=$(jq -r '
    .checks[] | select(.check=="cluster_report_counts") |
    "Total clusters: \(.summary.total_clusters // 0)  ·  Total results: \(.summary.total_results // 0)"
  ' <<< "$report")

  # Webhooks table
  local wh_rows
  wh_rows=$(jq -r '
    .checks[] | select(.check=="webhooks") | .configurations[] |
    "<tr class=\"\(.status)\"><td><code>\(.name)</code></td><td>\(.type)</td><td>\(.webhook_count)</td><td>\(.failure_policy_fail_count)</td><td>\(.timeout_warnings)</td><td>\(.reason // "—")</td></tr>"
  ' <<< "$report")

  # TLS certs table
  local cert_rows
  cert_rows=$(jq -r '
    .checks[] | select(.check=="tls_certs") |
    if .certs then
      .certs[] |
      "<tr class=\"\(.status)\"><td><code>\(.secret)</code></td><td>\(.expires)</td><td>\(.days_remaining)</td><td>\(.reason // "—")</td></tr>"
    else
      "<tr class=\"warn\"><td colspan=\"4\">\(.reason)</td></tr>"
    end
  ' <<< "$report")

  # CRDs table (only non-pass)
  local crd_rows
  crd_rows=$(jq -r '
    .checks[] | select(.check=="crds") | .custom_resource_definitions[] |
    "<tr class=\"\(.status)\"><td><code>\(.crd)</code></td><td>\(.status)</td><td>\(.reason // "—")</td></tr>"
  ' <<< "$report")

  # Policy errors table
  local pol_summary pol_err_rows
  pol_summary=$(jq -r '
    .checks[] | select(.check=="policies") | .summary |
    "Total: \(.total)  ·  Ready: \(.ready)  ·  Errors: \(.error)  ·  Audit: \(.audit)  ·  Enforce: \(.enforce)  ·  Exceptions: \(.exceptions)"
  ' <<< "$report")
  pol_err_rows=$(jq -r '
    .checks[] | select(.check=="policies") | .error_policies[] |
    "<tr class=\"fail\"><td><code>\(.name)</code></td><td>\(.namespace)</td><td>\(.message // "unknown")</td></tr>"
  ' <<< "$report")

  # Policy reports table
  local rep_rows
  rep_rows=$(jq -r '
    .checks[] | select(.check=="policy_reports") | .top_failing_policies[] |
    "<tr><td><code>\(.policy)</code></td><td>\(.violations)</td></tr>"
  ' <<< "$report")

  # HA table
  local ha_rows ha_pdb
  ha_rows=$(jq -r '
    .checks[] | select(.check=="ha") | .deployments[] |
    "<tr class=\"\(.status)\"><td><code>\(.name)</code></td><td>\(.replicas)</td><td>\(.reason // "—")</td></tr>"
  ' <<< "$report")
  ha_pdb=$(jq -r '
    .checks[] | select(.check=="ha") | .pod_disruption_budgets |
    "Count: \(.count)  ·  \(.reason // "OK")"
  ' <<< "$report")

  # Events table
  local ev_rows
  ev_rows=$(jq -r '
    .checks[] | select(.check=="events") | .top_events[] |
    "<tr><td>\(.reason)</td><td><code>\(.object)</code></td><td>\(.count)</td><td>\(.last_seen // "—")</td><td>\(.message | @html)</td></tr>"
  ' <<< "$report")

  # ── Write HTML ──
  cat > "$outfile" <<HTML
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>Kyverno Health Report — ${ns}</title>
  <style>
    *, *::before, *::after { box-sizing: border-box; margin: 0; padding: 0; }
    body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
           background: #f1f5f9; color: #1e293b; font-size: 14px; line-height: 1.5; }
    a { color: #3b82f6; }
    code { font-family: "SFMono-Regular", Consolas, "Liberation Mono", Menlo, monospace;
           background: #f1f5f9; border: 1px solid #e2e8f0; border-radius: 3px;
           padding: 1px 5px; font-size: 12px; }

    /* ── Layout ── */
    .container { max-width: 1200px; margin: 0 auto; padding: 24px 16px; }

    /* ── Header ── */
    .header { background: #0f172a; color: #f8fafc; border-radius: 12px;
              padding: 28px 32px; margin-bottom: 24px;
              display: flex; align-items: center; justify-content: space-between; gap: 16px; }
    .header h1 { font-size: 22px; font-weight: 700; letter-spacing: -0.3px; }
    .header .meta { font-size: 13px; color: #94a3b8; margin-top: 4px; }
    .header .meta span { margin-right: 16px; }
    .overall-badge { padding: 10px 20px; border-radius: 8px; font-weight: 700;
                     font-size: 15px; letter-spacing: 0.5px; white-space: nowrap;
                     background: ${overall_bg}; color: ${overall_color}; }

    /* ── Summary grid ── */
    .cards { display: grid; grid-template-columns: repeat(auto-fill, minmax(220px, 1fr));
             gap: 12px; margin-bottom: 32px; }
    .card { background: #fff; border-radius: 10px; padding: 16px 18px;
            border-left: 4px solid #e2e8f0;
            box-shadow: 0 1px 3px rgba(0,0,0,.06); }
    .card.pass { border-left-color: #22c55e; }
    .card.warn { border-left-color: #f59e0b; }
    .card.fail { border-left-color: #ef4444; }
    .card-icon  { font-size: 20px; margin-bottom: 6px; }
    .card-name  { font-weight: 700; font-size: 13px; text-transform: uppercase;
                  letter-spacing: 0.5px; color: #64748b; margin-bottom: 4px; }
    .card-val   { font-size: 13px; color: #334155; }

    /* ── Detail sections ── */
    .section { background: #fff; border-radius: 10px; margin-bottom: 20px;
               box-shadow: 0 1px 3px rgba(0,0,0,.06); overflow: hidden; }
    .section-header { padding: 14px 20px; background: #f8fafc;
                      border-bottom: 1px solid #e2e8f0;
                      display: flex; align-items: center; gap: 10px; }
    .section-header h2 { font-size: 14px; font-weight: 700; color: #1e293b; }
    .section-body { padding: 0; }

    /* ── Tables ── */
    table { width: 100%; border-collapse: collapse; font-size: 13px; }
    th { background: #f8fafc; padding: 10px 16px; text-align: left; font-weight: 600;
         font-size: 11px; text-transform: uppercase; letter-spacing: 0.5px;
         color: #64748b; border-bottom: 1px solid #e2e8f0; }
    td { padding: 10px 16px; border-bottom: 1px solid #f1f5f9; vertical-align: top; }
    tr:last-child td { border-bottom: none; }
    tr:hover td { background: #f8fafc; }
    tr.pass td:first-child { border-left: 3px solid #22c55e; }
    tr.warn td:first-child { border-left: 3px solid #f59e0b; }
    tr.fail td:first-child { border-left: 3px solid #ef4444; }

    /* ── Status badges ── */
    .badge { display: inline-block; padding: 2px 8px; border-radius: 4px;
             font-size: 11px; font-weight: 600; }
    .badge.pass { background: #dcfce7; color: #16a34a; }
    .badge.warn { background: #fef9c3; color: #d97706; }
    .badge.fail { background: #fee2e2; color: #dc2626; }

    /* ── Summary pill (for policy reports) ── */
    .summary-bar { padding: 12px 20px; font-size: 13px; color: #475569;
                   border-bottom: 1px solid #f1f5f9; }

    /* ── Footer ── */
    .footer { text-align: center; color: #94a3b8; font-size: 12px; padding: 16px 0; }
  </style>
</head>
<body>
<div class="container">

  <!-- Header -->
  <div class="header">
    <div>
      <h1>🏥 Enterprise Kyverno Health Report</h1>
      <div class="meta">
        <span>Namespace: <strong>${ns}</strong></span>
        <span>Generated: ${ts}</span>
      </div>
    </div>
    <div class="overall-badge">${overall_label}</div>
  </div>

  <!-- Summary cards -->
  <div class="cards">
${cards}
  </div>

  <!-- 1. Pods -->
  <div class="section">
    <div class="section-header">
      <span>$(status_badge "$(jq -r '.checks[]|select(.check=="pods")|.status' <<< "$report")")</span>
      <h2>Pods / Deployments</h2>
    </div>
    <div class="section-body">
      <table>
        <tr><th>Deployment</th><th>Desired</th><th>Ready</th><th>Max Restarts</th><th>CrashLoop</th><th>OOMKilled</th><th>Reason</th></tr>
${pods_rows}
      </table>
    </div>
  </div>

  <!-- 2. Aurora PostgreSQL -->
  <div class="section">
    <div class="section-header">
      <span>$(status_badge "$(jq -r '.checks[]|select(.check=="aurora_postgres")|.status' <<< "$report")")</span>
      <h2>Aurora PostgreSQL (TimescaleDB)</h2>
    </div>
    <div class="summary-bar">
      $(jq -r '.checks[]|select(.check=="aurora_postgres")
        | "Host: \(.host)  ·  Database: \(.database)  ·  Secret: \(.secret)"' <<< "$report")
    </div>
    <div class="section-body">
      <table>
        <tr><th>Sub-check</th><th>Endpoint</th><th>Active Connections</th><th>Reason</th></tr>
${aurora_rows}
      </table>
    </div>
  </div>

  <!-- 2b. Per-cluster report counts -->
  <div class="section">
    <div class="section-header">
      <span>$(status_badge "$(jq -r '.checks[]|select(.check=="cluster_report_counts")|.status' <<< "$report")")</span>
      <h2>Per-Cluster Report Counts (Aurora)</h2>
    </div>
    <div class="summary-bar">${cluster_summary}</div>
    <div class="section-body">
      <table>
        <tr><th>Cluster ID</th><th>Total Results</th><th>Results (last 24h)</th><th>Last Result</th></tr>
${cluster_rows:-<tr><td colspan="4" style="color:#64748b;text-align:center;padding:16px">No cluster data available</td></tr>}
      </table>
    </div>
  </div>

  <!-- 3. Webhooks -->
  <div class="section">
    <div class="section-header">
      <span>$(status_badge "$(jq -r '.checks[]|select(.check=="webhooks")|.status' <<< "$report")")</span>
      <h2>Webhook Configurations</h2>
    </div>
    <div class="section-body">
      <table>
        <tr><th>Name</th><th>Type</th><th>Webhooks</th><th>failurePolicy=Fail</th><th>Timeout Warnings</th><th>Reason</th></tr>
${wh_rows}
      </table>
    </div>
  </div>

  <!-- 4. TLS Certs -->
  <div class="section">
    <div class="section-header">
      <span>$(status_badge "$(jq -r '.checks[]|select(.check=="tls_certs")|.status' <<< "$report")")</span>
      <h2>TLS Certificates</h2>
    </div>
    <div class="section-body">
      <table>
        <tr><th>Secret</th><th>Expires</th><th>Days Remaining</th><th>Reason</th></tr>
${cert_rows}
      </table>
    </div>
  </div>

  <!-- 5. CRDs -->
  <div class="section">
    <div class="section-header">
      <span>$(status_badge "$(jq -r '.checks[]|select(.check=="crds")|.status' <<< "$report")")</span>
      <h2>Custom Resource Definitions</h2>
    </div>
    <div class="section-body">
      <table>
        <tr><th>CRD</th><th>Status</th><th>Reason</th></tr>
${crd_rows}
      </table>
    </div>
  </div>

  <!-- 6. Policies -->
  <div class="section">
    <div class="section-header">
      <span>$(status_badge "$(jq -r '.checks[]|select(.check=="policies")|.status' <<< "$report")")</span>
      <h2>Policies</h2>
    </div>
    <div class="summary-bar">${pol_summary}</div>
    <div class="section-body">
      <table>
        <tr><th>Policy Name</th><th>Namespace</th><th>Error Message</th></tr>
${pol_err_rows:-<tr><td colspan="3" style="color:#64748b;text-align:center;padding:16px">No policy errors</td></tr>}
      </table>
    </div>
  </div>

  <!-- 7. Policy Reports -->
  <div class="section">
    <div class="section-header">
      <span>$(status_badge "$(jq -r '.checks[]|select(.check=="policy_reports")|.status' <<< "$report")")</span>
      <h2>Policy Reports</h2>
    </div>
    <div class="summary-bar">
      $(jq -r '
        .checks[] | select(.check=="policy_reports") | .summary |
        "Reports: \(.reports)  ·  ✅ \(.pass) pass  ·  ❌ \(.fail) fail  ·  ⚠️ \(.warn) warn  ·  🔴 \(.error) error  ·  ⏭ \(.skip) skip  ·  🕐 \(.stale) stale"
      ' <<< "$report")
    </div>
    <div class="section-body">
      <table>
        <tr><th>Policy</th><th>Violations</th></tr>
${rep_rows:-<tr><td colspan="2" style="color:#64748b;text-align:center;padding:16px">No violations</td></tr>}
      </table>
    </div>
  </div>

  <!-- 8. High Availability -->
  <div class="section">
    <div class="section-header">
      <span>$(status_badge "$(jq -r '.checks[]|select(.check=="ha")|.status' <<< "$report")")</span>
      <h2>High Availability</h2>
    </div>
    <div class="summary-bar">PodDisruptionBudgets — ${ha_pdb}</div>
    <div class="section-body">
      <table>
        <tr><th>Deployment</th><th>Replicas</th><th>Reason</th></tr>
${ha_rows}
      </table>
    </div>
  </div>

  <!-- 9. Events -->
  <div class="section">
    <div class="section-header">
      <span>$(status_badge "$(jq -r '.checks[]|select(.check=="events")|.status' <<< "$report")")</span>
      <h2>Warning Events (last 1h)</h2>
    </div>
    <div class="section-body">
      <table>
        <tr><th>Reason</th><th>Object</th><th>Count</th><th>Last Seen</th><th>Message</th></tr>
${ev_rows:-<tr><td colspan="5" style="color:#64748b;text-align:center;padding:16px">No warning events in the last hour</td></tr>}
      </table>
    </div>
  </div>

  <div class="footer">Generated by kyverno-health.sh · ${ts} · Namespace: ${ns}</div>
</div>
</body>
</html>
HTML

  log "HTML report written → ${outfile}"
  echo "$outfile"
}

# ── MAIN ───────────────────────────────────────────────────
main() {
  log "Enterprise Kyverno health check — namespace: $NAMESPACE"

  local pods_r aurora_r cluster_counts_r webhooks_r certs_r crds_r \
        policies_r reports_r ha_r events_r

  pods_r=$(check_pods)
  aurora_r=$(check_aurora)
  cluster_counts_r=$(check_cluster_report_counts)
  webhooks_r=$(check_webhooks)
  certs_r=$(check_tls_certs)
  crds_r=$(check_crds)
  policies_r=$(check_policies)
  reports_r=$(check_policy_reports)
  ha_r=$(check_ha)
  events_r=$(check_events)

  local overall="pass"
  for r in "$pods_r" "$aurora_r" "$cluster_counts_r" "$webhooks_r" "$certs_r" \
            "$crds_r" "$policies_r" "$reports_r" "$ha_r" "$events_r"; do
    local st; st=$(echo "$r" | jq -r '.status')
    overall=$(merge_status "$overall" "$st")
  done

  local report
  report=$(jq -n \
    --arg  ts   "$TIMESTAMP" \
    --arg  ns   "$NAMESPACE" \
    --arg  os   "$overall" \
    --argjson pods           "$pods_r" \
    --argjson aurora         "$aurora_r" \
    --argjson cluster_counts "$cluster_counts_r" \
    --argjson webhooks       "$webhooks_r" \
    --argjson certs          "$certs_r" \
    --argjson crds           "$crds_r" \
    --argjson policies       "$policies_r" \
    --argjson reports        "$reports_r" \
    --argjson ha             "$ha_r" \
    --argjson events         "$events_r" \
    '{
      report:         "enterprise-kyverno-health",
      generated_at:  $ts,
      namespace:      $ns,
      overall_status: $os,
      checks: [$pods, $aurora, $cluster_counts, $webhooks, $certs, $crds,
               $policies, $reports, $ha, $events]
    }')

  if $HTML_MODE; then
    format_html "$report"
  else
    echo "$report"
  fi

  case "$overall" in
    fail) exit 2 ;;
    warn) exit 1 ;;
    pass) exit 0 ;;
  esac
}

main
