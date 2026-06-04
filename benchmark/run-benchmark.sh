#!/usr/bin/env bash
# run-benchmark.sh — runs all four benchmark scenarios sequentially and
# prints a comparison table.
#
# Prerequisites:
#   • kind cluster istio-gw-poc running (./hack/setup.sh done)
#   • vault+ESO setup done (./hack/setup-vault-eso.sh done)
#   • Port-forward NOT required — k6 runs inside the cluster
#
# For WASM option: build the WASM image first:
#   cd api-governance/option-b-wasm && ./build.sh && cd -
#
# Usage (from repo root):
#   ./benchmark/run-benchmark.sh
set -euo pipefail

NAMESPACE="infra"
RESULTS_DIR="$(cd "$(dirname "$0")" && pwd)/results"
SCRIPT_FILE="$(cd "$(dirname "$0")" && pwd)/k6-script.js"
SLEEP_BETWEEN=10   # seconds between scenarios for Envoy to settle

log()     { echo ""; echo "── $* ──"; }
ok()      { echo "   ✓ $*"; }
info()    { echo "   • $*"; }
header()  { echo ""; echo "$*"; }

mkdir -p "$RESULTS_DIR"

# ── helpers ──────────────────────────────────────────────────────────────────

update_k6_configmap() {
  kubectl create configmap k6-script -n "$NAMESPACE" \
    --from-file=script.js="$SCRIPT_FILE" \
    --dry-run=client -o yaml | kubectl apply -f -
}

delete_all_filters() {
  kubectl delete envoyfilter --all -n "$NAMESPACE" --ignore-not-found 2>/dev/null || true
  kubectl delete wasmplugin  --all -n "$NAMESPACE" --ignore-not-found 2>/dev/null || true
  sleep 3  # allow Envoy to reload without filter
}

run_k6_job() {
  local scenario=$1
  local job_name="k6-benchmark-s${scenario}"

  # Delete any previous job
  kubectl delete job "$job_name" -n "$NAMESPACE" --ignore-not-found 2>/dev/null || true

  # Create job with this scenario number
  kubectl apply -f benchmark/k6-job.yaml
  kubectl patch job k6-benchmark -n "$NAMESPACE" \
    --type json \
    --patch "[
      {\"op\":\"replace\",\"path\":\"/metadata/name\",\"value\":\"$job_name\"},
      {\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/0/env/0/value\",\"value\":\"$scenario\"}
    ]" 2>/dev/null || \
  kubectl get job k6-benchmark -n "$NAMESPACE" -o json | \
    python3 -c "
import sys,json
j=json.load(sys.stdin)
j['metadata']['name']='$job_name'
j['spec']['template']['spec']['containers'][0]['env'][0]['value']='$scenario'
del j['metadata'].get('resourceVersion','')
del j.get('status',None)
print(json.dumps(j))" | kubectl apply -f - 2>/dev/null || true

  # Wait for completion
  info "Running k6 (scenario $scenario, 30s)..."
  kubectl wait job/"$job_name" -n "$NAMESPACE" \
    --for=condition=Complete \
    --timeout=120s 2>/dev/null || \
  kubectl wait job/"$job_name" -n "$NAMESPACE" \
    --for=condition=Failed \
    --timeout=120s 2>/dev/null || true

  # Capture logs
  local pod
  pod=$(kubectl get pod -n "$NAMESPACE" -l job-name="$job_name" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")
  if [ -n "$pod" ]; then
    kubectl logs -n "$NAMESPACE" "$pod" 2>/dev/null | tee "$RESULTS_DIR/scenario-${scenario}.log"
    # Extract JSON result line
    kubectl logs -n "$NAMESPACE" "$pod" 2>/dev/null | \
      python3 -c "
import sys,json
for line in sys.stdin:
    line=line.strip()
    if line.startswith('{') and 'p95_ms' in line:
        print(line)
        break
" > "$RESULTS_DIR/scenario-${scenario}.json" 2>/dev/null || true
  fi
}

wait_for_envoy_reload() {
  info "Waiting ${SLEEP_BETWEEN}s for Envoy to reload..."
  sleep "$SLEEP_BETWEEN"
}

# ── main ─────────────────────────────────────────────────────────────────────

log "Preparing k6 ConfigMap"
update_k6_configmap
ok "k6 script uploaded"

# ── Scenario 0: Baseline (no filter) ─────────────────────────────────────────
log "Scenario 0 — Baseline (no filter)"
delete_all_filters
wait_for_envoy_reload
run_k6_job 0
ok "Baseline complete"

# ── Scenario 1: Lua + sidecar ─────────────────────────────────────────────────
log "Scenario 1 — Lua + sidecar (key-validator service)"
kubectl apply -f api-governance/option-a-lua/sidecar.yaml
kubectl apply -f api-governance/option-a-lua/envoyfilter.yaml
# Ensure key-validator is running
kubectl rollout status deployment/key-validator -n "$NAMESPACE" --timeout=60s
wait_for_envoy_reload
run_k6_job 1
ok "Scenario 1 complete"

# ── Scenario 2: Lua + SHA256 hash ────────────────────────────────────────────
log "Scenario 2 — Lua + SHA256 hash (inline, no sidecar)"
delete_all_filters
kubectl apply -f api-governance/option-b-lua-hash/key-sync-cronjob.yaml  # RBAC only, CronJob will run
kubectl apply -f api-governance/option-b-lua-hash/envoyfilter.yaml
wait_for_envoy_reload
run_k6_job 2
ok "Scenario 2 complete"

# ── Scenario 3: WASM + SHA256 hash ───────────────────────────────────────────
log "Scenario 3 — WASM + SHA256 hash (Go native crypto)"
delete_all_filters
if kubectl get deployment wasm-server -n "$NAMESPACE" &>/dev/null; then
  kubectl apply -f api-governance/option-b-wasm/wasm-server.yaml
  kubectl apply -f api-governance/option-b-wasm/wasmplugin.yaml
  ./api-governance/option-b-wasm/sync-keys.sh   # pushes sha256 hashes to pluginConfig
  wait_for_envoy_reload
  run_k6_job 3
  ok "Scenario 3 complete"
else
  echo "   ⚠ wasm-server not found — build it first: cd api-governance/option-b-wasm && ./build.sh"
  echo "   Skipping Scenario 3."
fi

# ── Results table ─────────────────────────────────────────────────────────────

header "══════════════════════════════════════════════════════════════"
header "  BENCHMARK RESULTS — Istio Gateway API Key Validation"
header "  kind cluster · Istio 1.30 · 10 VUs · 30s per scenario"
header "══════════════════════════════════════════════════════════════"

python3 - <<'PYEOF'
import json, os, glob

results_dir = "benchmark/results"
SCENARIOS = {
    "0": "Baseline       (no filter)",
    "1": "Opt 1 Lua+sidecar (httpCall)",
    "2": "Opt 2 Lua+SHA256  (inline)  ",
    "3": "Opt 3 WASM+SHA256 (Go native)",
}

rows = []
for s, name in SCENARIOS.items():
    f = os.path.join(results_dir, f"scenario-{s}.json")
    if not os.path.exists(f):
        rows.append((s, name, "N/A", "N/A", "N/A", "N/A", "N/A"))
        continue
    try:
        d = json.load(open(f))
        rows.append((s, name, d.get("p50_ms","?"), d.get("p95_ms","?"),
                     d.get("p99_ms","?"), d.get("rps","?"), d.get("error_pct","?")))
    except:
        rows.append((s, name, "ERR", "ERR", "ERR", "ERR", "ERR"))

print(f"\n  {'Scenario':<40} {'p50 ms':>8} {'p95 ms':>8} {'p99 ms':>8} {'req/s':>8} {'err%':>6}")
print(f"  {'-'*40} {'-'*8} {'-'*8} {'-'*8} {'-'*8} {'-'*6}")
for s, name, p50, p95, p99, rps, err in rows:
    print(f"  {name:<40} {str(p50):>8} {str(p95):>8} {str(p99):>8} {str(rps):>8} {str(err):>6}")

print(f"\n  Results saved to: {results_dir}/")
print()
PYEOF
