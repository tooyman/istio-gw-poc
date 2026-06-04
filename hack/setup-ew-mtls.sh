#!/usr/bin/env bash
# setup-ew-mtls.sh — enable the E3 mTLS cert-SAN path on the running gateway.
# ─────────────────────────────────────────────────────────────────────────────
# Adds client-cert verification to the gateway WITHOUT the Gateway API
# experimental channel: a :443 Terminate listener + an EnvoyFilter that sets
# require_client_certificate + an inline trusted CA. Generates a local openssl
# CA, a gateway server cert, and a client cert with a SPIFFE URI-SAN that maps to
# `app-c` in the sourcesystem filter's SPIFFE_TO_SYSTEM table.
#
# Run from repo root AFTER hack/setup-internal-auth.sh. Usage: ./hack/setup-ew-mtls.sh
# (Production: issue these certs from Vault PKI instead — vault/vault/pki-init-job.yaml.)
set -euo pipefail

NS=infra
SVC="poc-gateway-istio.infra.svc.cluster.local"
SPIFFE="spiffe://onprem.td/ns/payments/sa/app-c"
D=$(mktemp -d)
log() { echo ""; echo "── $* ──"; }

log "Step 1: Generate CA + gateway server cert + client cert (openssl)"
openssl genrsa -out "$D/ca.key" 2048 >/dev/null 2>&1
openssl req -x509 -new -nodes -key "$D/ca.key" -sha256 -days 365 -subj "/CN=onprem.td root" -out "$D/ca.crt" >/dev/null 2>&1

openssl genrsa -out "$D/server.key" 2048 >/dev/null 2>&1
openssl req -new -key "$D/server.key" -subj "/CN=$SVC" -out "$D/server.csr" >/dev/null 2>&1
printf "subjectAltName=DNS:%s\n" "$SVC" > "$D/server.ext"
openssl x509 -req -in "$D/server.csr" -CA "$D/ca.crt" -CAkey "$D/ca.key" -CAcreateserial \
  -days 365 -sha256 -extfile "$D/server.ext" -out "$D/server.crt" >/dev/null 2>&1

openssl genrsa -out "$D/client.key" 2048 >/dev/null 2>&1
openssl req -new -key "$D/client.key" -subj "/CN=app-c" -out "$D/client.csr" >/dev/null 2>&1
printf "subjectAltName=URI:%s\n" "$SPIFFE" > "$D/client.ext"
openssl x509 -req -in "$D/client.csr" -CA "$D/ca.crt" -CAkey "$D/ca.key" -CAcreateserial \
  -days 365 -sha256 -extfile "$D/client.ext" -out "$D/client.crt" >/dev/null 2>&1
echo "   ✓ client URI-SAN: $SPIFFE"

log "Step 2: Create secrets (server cert + client-cert bundle for k6/curl)"
kubectl create secret tls gw-server-cert -n "$NS" \
  --cert="$D/server.crt" --key="$D/server.key" --dry-run=client -o yaml | kubectl apply -f -
kubectl create secret generic ew-client-certs -n "$NS" \
  --from-file=client.crt="$D/client.crt" --from-file=client.key="$D/client.key" \
  --from-file=ca.crt="$D/ca.crt" --dry-run=client -o yaml | kubectl apply -f -

log "Step 3: Add the :443 Terminate listener"
kubectl apply -f api-governance/internal-auth/gateway-mtls-listener.yaml
# In kind there's no LoadBalancer, so the Gateway never reports Programmed
# (AddressNotAssigned) — wait for the gateway Deployment instead.
kubectl rollout status deployment/poc-gateway-istio -n "$NS" --timeout=120s || true
sleep 6

log "Step 4: Apply the require-client-cert EnvoyFilter (CA inlined)"
# Render via python (NOT sed): the inline CA must be indented deeper than the
# inline_string: key, and BSD sed mishandles multi-line replacements.
python3 - "$D/ca.crt" api-governance/internal-auth/envoyfilter-mtls-require-client-cert.yaml <<'PY' | kubectl apply -f -
import sys
ca   = open(sys.argv[1]).read().rstrip("\n")
tmpl = open(sys.argv[2]).read()
block = "\n".join(" " * 22 + line for line in ca.split("\n"))
print(tmpl.replace("|__TRUSTED_CA_PEM__", "|\n" + block))
PY

rm -rf "$D"
cat <<EOF

══════════════════════════════════════════════════════════════
  E3 mTLS path ready. Test (in-cluster):
    kubectl run ew --rm -it --image=curlimages/curl --restart=Never -n $NS \\
      --overrides='{"spec":{"volumes":[{"name":"c","secret":{"secretName":"ew-client-certs"}}],"containers":[{"name":"ew","image":"curlimages/curl","stdin":true,"tty":true,"volumeMounts":[{"name":"c","mountPath":"/c"}]}]}}' \\
      -- sh
    # inside: curl --cacert /c/ca.crt --cert /c/client.crt --key /c/client.key \\
    #   https://$SVC/api/payments/get | grep -i sourcesystem
    # → sourcesystem: app-c  (sourcesystem-via: mtls)
══════════════════════════════════════════════════════════════
EOF
