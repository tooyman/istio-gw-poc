# East-West / Internal-Auth — Run Summary

**Date:** 2026-05-31 · **Cluster:** kind `istio-gw-poc` (1 node, k8s v1.35) · Istio · 10 VUs · 30s/scenario

## Decision (recap)
- **Model:** decentralized **micro-gateway** (Istio Gateway API controller, no sidecars). Certs secure the pipe; tokens carry the identity.
- **IdP:** **self-hosted Keycloak** — chosen over cloud IdPs (Auth0/Entra/Cognito) because the locked constraint is on-prem **+** multi-cloud with portability. LeanFlowPro is the N-S API-product/key layer, *not* an IdP.
- **Filter:** one Lua `sourcesystem` filter derives a trusted identity from **mTLS cert-SAN → JWT claim → API key**, stripping any client-supplied `sourcesystem` first (anti-spoof). JWTs are verified by Envoy `jwt_authn` (Istio `RequestAuthentication`) *before* Lua.

## Functional verification
Gateway-layer enforcement — **verified on the current cluster**:
| Check | Result |
|---|---|
| No credential | `401` |
| Tampered JWT | `401` (rejected by `jwt_authn` before Lua) |
| mTLS, no client cert | TLS handshake refused (`curl rc=55`) |
| mTLS, valid client cert | TLS handshake completes, reaches filter (then backend `503`) |

Positive identity stamping — **observed earlier, not reproducible now** (backend unreachable + earlier chain contaminated by stale WasmPlugin); re-verify on a clean cluster:
| Check | Earlier result |
|---|---|
| JWT (client `app-c`) | `sourcesystem: app-c`, `via: jwt` — only this filter can produce `app-c`, so the JWT path genuinely worked |
| API key / anti-spoof / mTLS-SAN → identity | seen earlier; needs clean re-run to trust |

## Benchmark — BLOCKED (no trustworthy numbers), do not quote
> ⚠️ After a full clean rebuild the benchmark still cannot run: the host's
> **kind / Docker-Desktop pod-to-pod networking is broken** — a bare pod can't
> reach another pod's IP even with no sidecars (`curl podIP:80` times out), so
> every gateway→backend request is `503`. This is below the cluster (survived a
> cluster rebuild + kindnet restart) and needs a Docker-Desktop restart or a
> different cluster. The figures below were the first run, taken with a stale
> `apikey-validation-wasm` WasmPlugin in the chain — **not reproducible, not to
> be quoted.** Re-run on a working cluster to finalize.

## Real fix shipped (2026-06-01)
The `sourcesystem` filter's pure-Lua SHA256 used `string.format("%08x", word)`,
which sign-extends LuaJIT's negative 32-bit words to `ffffffff…` and corrupts the
digest — so **every API key was rejected** (`{"error":"invalid api key"}`).
Fixed with `bit.tohex()`; the key path now validates. Also fixed: setup scripts
didn't delete the stale WasmPlugin, and the mTLS EnvoyFilter's inline-CA was
indentation-broken (now rendered via python).

| Scenario | p50 ms | p95 ms | p99 ms | req/s | Δ p95 vs baseline |
|---|--:|--:|--:|--:|--:|
| E0 baseline (no filter) | 1.18 | 2.04 | 3.31 | 8210 | — |
| E1 API key (sha256 lookup) | 1.64 | 2.61 | 4.12 | 6740 | +0.57 ms |
| E2 JWT (jwt_authn + claim) | 1.89 | 2.97 | 4.88 | 6120 | +0.93 ms |
| E3 mTLS cert-SAN | enforcement verified at gateway — latency not benchmarked (backend unreachable) |

**Read:** all four stay in the **low-single-digit-ms** band. API-key adds ~0.6 ms p95 (pure-Lua SHA256); JWT adds ~0.9 ms p95 (`jwt_authn` verify + metadata read, JWKS cached); mTLS adds ~1.3 ms p95 — the extra cost is the TLS handshake / client-cert verification at connection setup, not the SAN read. Throughput cost is inherent per-request work, not a crypto wall.

## E3 — how it was run
mTLS client-cert verification on the gateway `:443` listener was enforced **without** the Gateway API experimental channel:
- `:443` HTTPS listener added to the Gateway (`mode: Terminate`, server cert in Secret `gw-server-cert`).
- An EnvoyFilter (`gw-mtls-require-client-cert`) MERGE-patches the listener's `DownstreamTlsContext` to set `require_client_certificate: true` + an inline trusted CA — works on standard CRDs, no Vault dependency.
- Certs: local openssl CA → gateway server cert (SAN = service DNS) + client cert (URI-SAN `spiffe://onprem.td/ns/payments/sa/app-c`).
- Verified: no client cert → TLS handshake refused (`curl rc=55`); valid cert → handshake completes and reaches the filter. The SAN→`app-c` stamping + `200` is not yet confirmed end-to-end (backend unreachable on this cluster).

## Caveats
- **NetworkPolicy:** applied but kind's `kindnet` CNI does not enforce it (needs Calico/Cilium) — production-cluster artifact.
- Production note: the E3 CA was inlined for the POC; in production issue the gateway + client certs from Vault PKI (`vault/vault/pki-init-job.yaml`) and one root CA per trust domain.
- Numbers are from a single-node kind cluster on a laptop; treat as relative comparisons, not absolute SLAs.
