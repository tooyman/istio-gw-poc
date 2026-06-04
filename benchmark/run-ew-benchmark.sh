#!/usr/bin/env bash
# run-ew-benchmark.sh — east-west / internal-auth benchmark.
# Compares sourcesystem derivation sources head-to-head against the SAME unified
# filter: baseline vs API-key vs JWT (vs mTLS-SAN, which needs the :443 listener).
#
# Prerequisites:
#   • ./hack/setup.sh + ./hack/setup-vault-eso.sh done
#   • ./hack/setup-internal-auth.sh done (Keycloak up, RequestAuthentication +
#     sourcesystem filter available)
#   • k6 runs inside the cluster (no port-forward needed)
#
# Usage (from repo root):  ./benchmark/run-ew-benchmark.sh
set -euo pipefail

NAMESPACE="infra"
RESULTS_DIR="$(cd "$(dirname "$0")" && pwd)/results"
SCRIPT_FILE="$(cd "$(dirname "$0")" && pwd)/k6-ew-script.js"
FILTER="api-governance/internal-auth/envoyfilter-sourcesystem.yaml"
REQAUTH="api-governance/internal-auth/request-authentication.yaml"
SLEEP_BETWEEN=10

log()  { echo ""; echo "── $* ──"; }
ok()   { echo "   ✓ $*"; }
info() { echo "   • $*"; }

mkdir -p "$RESULTS_DIR"

update_k6_configmap() {
  kubectl create configmap k6-script -n "$NAMESPACE" \
    --from-file=script.js="$SCRIPT_FILE" \
    --dry-run=client -o yaml | kubectl apply -f -
}

delete_filters() {
  kubectl delete envoyfilter sourcesystem-derivation -n "$NAMESPACE" --ignore-not-found 2>/dev/null || true
  sleep 3
}

run_k6_job() {
  local scenario=$1
  local job_name="k6-ew-${scenario}"
  kubectl delete job "$job_name" -n "$NAMESPACE" --ignore-not-found 2>/dev/null || true
  kubectl apply -f benchmark/k6-job.yaml
  kubectl get job k6-benchmark -n "$NAMESPACE" -o json | python3 -c "
import sys,json
j=json.load(sys.stdin)
j['metadata']['name']='$job_name'
j['spec']['template']['spec']['containers'][0]['env'][0]['value']='$scenario'
j['metadata'].pop('resourceVersion',None); j.pop('status',None)
print(json.dumps(j))" | kubectl apply -f -

  info "Running k6 (scenario $scenario, 30s)..."
  kubectl wait job/"$job_name" -n "$NAMESPACE" --for=condition=Complete --timeout=120s 2>/dev/null || \
  kubectl wait job/"$job_name" -n "$NAMESPACE" --for=condition=Failed   --timeout=120s 2>/dev/null || true

  local pod
  pod=$(kubectl get pod -n "$NAMESPACE" -l job-name="$job_name" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")
  if [ -n "$pod" ]; then
    kubectl logs -n "$NAMESPACE" "$pod" 2>/dev/null | tee "$RESULTS_DIR/ew-${scenario}.log" | \
      grep '^RESULTJSON:' | sed 's/^RESULTJSON://' > "$RESULTS_DIR/ew-${scenario}.json" || true
  fi
}

# ── main ───────────────────────────────────────────────────────────────────────
log "Preparing k6 ConfigMap (east-west script)"
update_k6_configmap
ok "k6 EW script uploaded"

log "E0 — baseline (no sourcesystem filter)"
delete_filters
sleep "$SLEEP_BETWEEN"
run_k6_job baseline
ok "baseline complete"

log "E1 — sourcesystem via API key"
delete_filters
kubectl apply -f "$FILTER"
sleep "$SLEEP_BETWEEN"
run_k6_job key
ok "key complete"

log "E2 — sourcesystem via JWT claim (Keycloak)"
kubectl rollout status deployment/keycloak -n idp --timeout=180s
kubectl apply -f "$REQAUTH"
kubectl apply -f "$FILTER"
sleep "$SLEEP_BETWEEN"
run_k6_job jwt
ok "jwt complete"

echo ""
echo "  NOTE: E3 (mTLS cert-SAN) requires the :443 mutual-TLS listener"
echo "        (gateway-mtls-listener.yaml) + k6 tlsAuth client cert. Run it"
echo "        separately once the Vault PKI certs are wired."

# ── results table ────────────────────────────────────────────────────────────
echo ""
echo "══════════════════════════════════════════════════════════════"
echo "  EAST-WEST BENCHMARK — sourcesystem derivation overhead"
echo "  kind · Istio · 10 VUs · 30s per scenario"
echo "══════════════════════════════════════════════════════════════"

python3 - <<'PYEOF'
import json, os
results_dir = "benchmark/results"
SCEN = {
    "baseline": "E0 baseline (no filter)      ",
    "key":      "E1 API key  (sha256 lookup)  ",
    "jwt":      "E2 JWT      (jwt_authn+claim)",
    "cert":     "E3 mTLS SAN (cert verify)    ",
}
rows = []
for s, name in SCEN.items():
    f = os.path.join(results_dir, f"ew-{s}.json")
    if not os.path.exists(f):
        rows.append((name, "N/A","N/A","N/A","N/A","N/A")); continue
    try:
        d = json.load(open(f))
        rows.append((name, d.get("p50_ms","?"), d.get("p95_ms","?"),
                     d.get("p99_ms","?"), d.get("rps","?"), d.get("error_pct","?")))
    except Exception:
        rows.append((name, "ERR","ERR","ERR","ERR","ERR"))

print(f"\n  {'Scenario':<30} {'p50 ms':>8} {'p95 ms':>8} {'p99 ms':>8} {'req/s':>8} {'err%':>6}")
print(f"  {'-'*30} {'-'*8} {'-'*8} {'-'*8} {'-'*8} {'-'*6}")
for name,p50,p95,p99,rps,err in rows:
    print(f"  {name:<30} {str(p50):>8} {str(p95):>8} {str(p99):>8} {str(rps):>8} {str(err):>6}")
print(f"\n  Results saved to: {results_dir}/ew-*.json\n")
PYEOF
