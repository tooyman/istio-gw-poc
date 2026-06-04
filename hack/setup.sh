#!/usr/bin/env bash
# setup.sh — spin up the Istio distributed gateway POC on a local kind cluster.
# Run from the repo root: ./hack/setup.sh
set -euo pipefail

CLUSTER_NAME="istio-gw-poc"
GATEWAY_API_VERSION="v1.2.1"
ISTIO_VERSION="1.30.0"

# ── helpers ────────────────────────────────────────────────────────────────────
log()  { echo ""; echo "── $* ──"; }
ok()   { echo "   ✓ $*"; }
warn() { echo "   ! $*"; }

check_deps() {
  for cmd in kind kubectl istioctl curl; do
    if ! command -v "$cmd" &>/dev/null; then
      echo "ERROR: '$cmd' not found. Please install it first."
      exit 1
    fi
  done
}

# ── main ───────────────────────────────────────────────────────────────────────
check_deps

log "Step 1: Create kind cluster ($CLUSTER_NAME)"
if kind get clusters 2>/dev/null | grep -q "^${CLUSTER_NAME}$"; then
  warn "Cluster '$CLUSTER_NAME' already exists — skipping creation"
else
  kind create cluster --name "$CLUSTER_NAME"
  ok "Cluster created"
fi

log "Step 2: Install Gateway API CRDs (standard channel ${GATEWAY_API_VERSION})"
kubectl apply -f "https://github.com/kubernetes-sigs/gateway-api/releases/download/${GATEWAY_API_VERSION}/standard-install.yaml"
ok "Gateway API CRDs applied"

log "Step 3: Install Istio (minimal profile, version ${ISTIO_VERSION})"
istioctl install --set profile=minimal -y
ok "Istio installed"

log "Step 4: Apply infra-team manifests (namespace + GatewayClass + Gateway)"
# Apply in explicit order — namespace must exist before Gateway
kubectl apply -f infra-team/namespace.yaml
kubectl apply -f infra-team/gatewayclass.yaml
kubectl apply -f infra-team/gateway.yaml
ok "infra-team manifests applied"

log "Step 5: Apply app-team/team-payments manifests (namespace + backend + HTTPRoute + ReferenceGrant)"
# Apply in explicit order — namespace first, ReferenceGrant before HTTPRoute
kubectl apply -f app-team/team-payments/namespace.yaml
kubectl apply -f app-team/team-payments/backend.yaml
kubectl apply -f app-team/team-payments/referencegrant.yaml
kubectl apply -f app-team/team-payments/httproute.yaml
ok "app-team/team-payments manifests applied"

log "Step 6: Wait for backend pod to be ready"
kubectl rollout status deployment/backend -n team-payments --timeout=120s
ok "backend deployment ready"

log "Step 7: Apply api-governance EnvoyFilter (x-api-key validation)"
kubectl apply -f api-governance/envoyfilter/
ok "EnvoyFilter applied"

log "Step 8: Apply api-governance security policies (mTLS + AuthorizationPolicy)"
kubectl apply -f api-governance/security/
ok "Security policies applied"

log "Step 9: Wait for Gateway to be programmed"
kubectl wait gateway/poc-gateway -n infra \
  --for=condition=Programmed \
  --timeout=120s
ok "Gateway is programmed"

# ── done ───────────────────────────────────────────────────────────────────────
cat <<'EOF'

══════════════════════════════════════════════════════════════
  POC is ready!
══════════════════════════════════════════════════════════════

  1. Port-forward the gateway (run in a separate terminal):

       kubectl port-forward -n infra svc/poc-gateway-istio 8080:80

  2. Run verification tests:

     # 401 — missing key
     curl -i http://localhost:8080/api/payments/get

     # 401 — invalid key
     curl -i -H "x-api-key: wrong-key" http://localhost:8080/api/payments/get

     # 200 — valid key
     curl -i -H "x-api-key: demo-key-001" http://localhost:8080/api/payments/get

  3. Check HTTPRoute cross-namespace status:

     kubectl get httproute -n team-payments

  4. Confirm mTLS is STRICT:

     istioctl x describe pod \
       $(kubectl get pod -n team-payments -l app=backend -o name | head -1) \
       -n team-payments

  5. Confirm direct pod bypass is denied:

     kubectl run -n team-payments bypass --image=curlimages/curl --rm -it \
       -- curl http://backend-svc:8080/get

  Tear down: ./hack/teardown.sh

══════════════════════════════════════════════════════════════
EOF
