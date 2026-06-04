#!/usr/bin/env bash
# setup-vault-eso.sh — install External Secrets Operator, deploy Vault in dev mode,
# populate consumer keys, and wire ESO to sync them to the infra namespace.
#
# Run from repo root AFTER hack/setup.sh has completed.
# Usage: ./hack/setup-vault-eso.sh
set -euo pipefail

log()  { echo ""; echo "── $* ──"; }
ok()   { echo "   ✓ $*"; }

# ── 1. External Secrets Operator ──────────────────────────────────────────────
log "Step 1: Install External Secrets Operator via Helm"
if ! helm repo list 2>/dev/null | grep -q "external-secrets"; then
  helm repo add external-secrets https://charts.external-secrets.io
fi
helm repo update external-secrets

helm upgrade --install external-secrets \
  external-secrets/external-secrets \
  --namespace external-secrets-operator \
  --create-namespace \
  --set installCRDs=true \
  --wait
ok "ESO installed"

# ── 2. Vault (dev mode) ───────────────────────────────────────────────────────
log "Step 2: Deploy HashiCorp Vault in dev mode"
kubectl apply -f vault/vault/namespace.yaml
kubectl apply -f vault/vault/deployment.yaml
kubectl apply -f vault/vault/service.yaml
kubectl rollout status deployment/vault -n vault --timeout=60s
ok "Vault running"

# ── 3. Seed Vault with consumer keys ─────────────────────────────────────────
log "Step 3: Run vault-init job (populates secret/gateway/consumers)"
kubectl delete job vault-init -n vault --ignore-not-found
kubectl apply -f vault/vault/init-job.yaml
kubectl wait job/vault-init -n vault --for=condition=Complete --timeout=60s
ok "Vault seeded: mobile-app + teller-app keys written"

# ── 4. ESO SecretStore + ExternalSecret ──────────────────────────────────────
log "Step 4: Apply ESO SecretStore and ExternalSecret"
kubectl apply -f vault/eso/secretstore.yaml
kubectl apply -f vault/eso/externalsecret.yaml
ok "ESO resources applied"

# ── 5. Wait for ESO to sync ───────────────────────────────────────────────────
log "Step 5: Wait for ESO to sync gateway-consumer-keys Secret"
for i in $(seq 1 24); do
  if kubectl get secret gateway-consumer-keys -n infra &>/dev/null; then
    ok "Secret infra/gateway-consumer-keys synced"
    break
  fi
  echo "   waiting... ($i/24)"
  sleep 5
done
kubectl get secret gateway-consumer-keys -n infra \
  -o jsonpath='{.data}' | python3 -c "
import sys, json, base64
d = json.load(sys.stdin)
for k, v in d.items():
    print(f'   {k}: {base64.b64decode(v).decode()}')"

# ── 6. Key Validator service ──────────────────────────────────────────────────
log "Step 6: Deploy key-validator service"
kubectl apply -f api-governance/key-validator/configmap.yaml
kubectl apply -f api-governance/key-validator/deployment.yaml
kubectl apply -f api-governance/key-validator/service.yaml
kubectl rollout status deployment/key-validator -n infra --timeout=90s
ok "key-validator running"

# ── 7. Consumer client pods ───────────────────────────────────────────────────
log "Step 7: Deploy consumer client pods (mobile-app + teller-app)"
kubectl apply -f consumers/mobile-app/namespace.yaml
kubectl apply -f consumers/mobile-app/credentials.yaml
kubectl apply -f consumers/mobile-app/client.yaml
kubectl apply -f consumers/teller-app/namespace.yaml
kubectl apply -f consumers/teller-app/credentials.yaml
kubectl apply -f consumers/teller-app/client.yaml
ok "Consumer pods scheduled"

cat <<'EOF'

══════════════════════════════════════════════════════════════
  Vault + ESO + key-validator ready!
══════════════════════════════════════════════════════════════

  Now activate one of the two validation options:

  ── Option A (Lua + key-validator) ───────────────────────────
  kubectl delete envoyfilter apikey-validation -n infra --ignore-not-found
  kubectl apply -f api-governance/option-a-lua/sidecar.yaml
  kubectl apply -f api-governance/option-a-lua/envoyfilter.yaml

  ── Option B (WASM) ──────────────────────────────────────────
  cd api-governance/option-b-wasm && ./build.sh && cd -
  kubectl delete envoyfilter apikey-validation -n infra --ignore-not-found
  kubectl apply -f api-governance/option-b-wasm/wasm-server.yaml
  kubectl apply -f api-governance/option-b-wasm/wasmplugin.yaml
  # Sync keys from Secret → WasmPlugin:
  ./api-governance/option-b-wasm/sync-keys.sh

  ── Test commands ─────────────────────────────────────────────
  # Port-forward (separate terminal):
  kubectl port-forward -n infra svc/poc-gateway-istio 8080:80

  # Mobile app call (valid):
  curl -i -H "x-api-key: mbl-prod-a1b2c3" http://localhost:8080/api/payments/get

  # Teller app call (valid):
  curl -i -H "x-api-key: tll-prod-x9y8z7" http://localhost:8080/api/payments/get

  # From inside consumer pods:
  MOBILE_POD=$(kubectl get pod -n mobile-app -l app=mobile-client -o jsonpath='{.items[0].metadata.name}')
  kubectl exec -n mobile-app $MOBILE_POD -- \
    curl -s -H "x-api-key: mbl-prod-a1b2c3" http://poc-gateway-istio.infra.svc.cluster.local/api/payments/get

  # Verify x-consumer-id header is added by the filter:
  # Look for "X-Consumer-Id": "mobile-app" in the httpbin response headers

══════════════════════════════════════════════════════════════
EOF
