#!/usr/bin/env bash
# setup-internal-auth.sh — stand up the east-west / internal-auth layer:
# Keycloak (IdP) + RequestAuthentication + the unified sourcesystem filter.
#
# Run from repo root AFTER hack/setup.sh (and optionally setup-vault-eso.sh for
# the API-key path). Usage: ./hack/setup-internal-auth.sh
set -euo pipefail

log() { echo ""; echo "── $* ──"; }
ok()  { echo "   ✓ $*"; }

# ── 1. Keycloak IdP ─────────────────────────────────────────────────────────
log "Step 1: Deploy Keycloak (internal IdP)"
kubectl apply -f idp/keycloak/namespace.yaml
kubectl apply -f idp/keycloak/realm-config.yaml
kubectl apply -f idp/keycloak/deployment.yaml
kubectl apply -f idp/keycloak/service.yaml
kubectl rollout status deployment/keycloak -n idp --timeout=180s
ok "Keycloak running with realm 'internal' (clients app-c, app-d)"

# ── 2. De-mesh security posture ─────────────────────────────────────────────
log "Step 2: Apply de-meshed security (PERMISSIVE mTLS + NetworkPolicy)"
kubectl apply -f api-governance/internal-auth/peer-auth.yaml
kubectl apply -f api-governance/internal-auth/networkpolicy.yaml || \
  echo "   ! NetworkPolicy needs a NP-capable CNI (kindnet does not enforce it)"
ok "Security posture applied"

# ── 3. JWT verification + sourcesystem filter ───────────────────────────────
log "Step 3: Wire RequestAuthentication (JWT) + sourcesystem filter"
kubectl apply -f api-governance/internal-auth/request-authentication.yaml
# Remove any N-S key filter/plugin so only the unified one is active.
# (WasmPlugin included — a stale apikey-validation-wasm in the AUTHN phase will
#  otherwise reject JWT/cert requests that carry no x-api-key.)
kubectl delete envoyfilter apikey-validation -n infra --ignore-not-found
kubectl delete envoyfilter apikey-validation-lua-hash -n infra --ignore-not-found
kubectl delete wasmplugin apikey-validation-wasm -n infra --ignore-not-found
kubectl apply -f api-governance/internal-auth/envoyfilter-sourcesystem.yaml
ok "sourcesystem filter active (derives mTLS-SAN | JWT | API-key)"

cat <<'EOF'

══════════════════════════════════════════════════════════════
  Internal-auth (east-west) layer ready!
══════════════════════════════════════════════════════════════

  Port-forward the gateway (separate terminal):
    kubectl port-forward -n infra svc/poc-gateway-istio 8080:80

  ── (C) API-key path ──────────────────────────────────────────
    curl -i -H "x-api-key: mbl-prod-a1b2c3" \
      http://localhost:8080/api/payments/get
    # → sourcesystem: mobile-app   (sourcesystem-via: apikey)

  ── (B) JWT path ──────────────────────────────────────────────
    # Mint a client-credentials token from inside the cluster, then call:
    kubectl run tok --rm -it --image=curlimages/curl --restart=Never -- sh -c '
      T=$(curl -s -X POST \
        http://keycloak.idp.svc.cluster.local:8080/realms/internal/protocol/openid-connect/token \
        -d grant_type=client_credentials -d client_id=app-c -d client_secret=app-c-secret \
        | sed -n "s/.*\"access_token\":\"\([^\"]*\)\".*/\1/p");
      curl -s -H "Authorization: Bearer $T" \
        http://poc-gateway-istio.infra.svc.cluster.local/api/payments/get'
    # → sourcesystem: app-c        (sourcesystem-via: jwt)
    # A tampered token is rejected by jwt_authn before Lua ever runs.

  ── Anti-spoof check ──────────────────────────────────────────
    curl -i -H "x-api-key: mbl-prod-a1b2c3" -H "sourcesystem: admin" \
      http://localhost:8080/api/payments/get
    # → the forged "admin" is stripped; stamped value is mobile-app

  ── (A) mTLS cert-SAN path ────────────────────────────────────
    Needs the :443 mutual-TLS listener + Vault PKI certs:
      kubectl apply -f vault/vault/pki-init-job.yaml      # issue gateway cert
      kubectl apply -f api-governance/internal-auth/gateway-mtls-listener.yaml

  ── Benchmark all sources ─────────────────────────────────────
    ./benchmark/run-ew-benchmark.sh
══════════════════════════════════════════════════════════════
EOF
