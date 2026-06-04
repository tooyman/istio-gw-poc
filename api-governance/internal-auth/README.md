# Internal Auth — Micro-Gateway (East-West)

Implementation of the decentralized micro-gateway model from
[`internal-auth-plan.html`](../../internal-auth-plan.html). No stretched service
mesh: the Istio Gateway API controller runs as a per-cluster micro-gateway
(no sidecars). **Certs secure the pipe; tokens carry the identity.**

## What's here

| File | Role |
|---|---|
| `envoyfilter-sourcesystem.yaml` | The deliverable. One Lua filter derives a trusted `sourcesystem` header from **mTLS cert-SAN**, **verified JWT claim**, or **API key** (in that order). Strips any client-supplied `sourcesystem` first (anti-spoof). |
| `request-authentication.yaml` | Istio `RequestAuthentication` → installs Envoy `jwt_authn`, which verifies Keycloak tokens **before** Lua and publishes claims to dynamic metadata. |
| `peer-auth.yaml` | De-mesh: `PeerAuthentication` `STRICT` → `PERMISSIVE`. mTLS stays available (opt-in) without forcing a sidecar on every pod. |
| `networkpolicy.yaml` | "Cluster = trust zone." Replaces per-workload `AuthorizationPolicy` with network-layer guardrails (needs a NetworkPolicy-capable CNI). |
| `gateway-mtls-listener.yaml` | Phase 2: a `:443` mutual-TLS listener so the gateway can terminate + verify peer certs (enables the cert-SAN path; gateway-to-gateway pipe). |

Related: `idp/keycloak/` (the IdP), `vault/vault/pki-init-job.yaml` (gateway
certs), `benchmark/run-ew-benchmark.sh` (head-to-head overhead).

## Why Keycloak

The locked constraints are **on-prem + multi-cloud with portability**. A
cloud-native IdP pins identity to one cloud; **Keycloak** is open-source, runs
identically everywhere, speaks OAuth2 **client-credentials** for
service-to-service, and exposes a standard **JWKS** endpoint Istio consumes
natively. LeanFlowPro is the API-product / key layer (N-S) — **not** an IdP.

## The three derivation sources (head-to-head)

```
                       ┌─ (A) mTLS cert  → URI SAN / SPIFFE   (strongest)
caller → micro-gateway ┼─ (B) JWT        → client_id/azp/sub  (portable, e2e)
                       └─ (C) API key    → sha256 → KEY_TABLE  (Kong parity)
                              │
                              ▼  stamp trusted  sourcesystem:<who>
                                             (sourcesystem-via: mtls|jwt|apikey)
```

**JWT is never verified in Lua** — `jwt_authn` does that first; Lua only reads
the already-trusted claim. **Re-validate the token at every gateway hop.**

## Run

```bash
./hack/setup.sh                 # base POC (gateway + backend)
./hack/setup-vault-eso.sh       # optional: API-key path (Vault/ESO keys)
./hack/setup-internal-auth.sh   # Keycloak + RequestAuthentication + filter
./benchmark/run-ew-benchmark.sh # compare baseline vs key vs jwt
```

See `setup-internal-auth.sh` output for per-path curl checks (incl. the
anti-spoof test).
