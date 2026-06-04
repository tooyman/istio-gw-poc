# Istio Distributed Gateway — POC

Proof-of-concept for the distributed gateway leg of the hybrid enterprise API strategy.
Demonstrates that Istio Gateway API can enforce `x-api-key` header validation, mTLS, and
AuthorizationPolicy using the multi-team role model built into the Gateway API spec.

**Kong (centralised gateway) and LeanFlowPro are unchanged and not in scope here.**

---

## POC Goals

| # | Goal | Success Signal |
|---|---|---|
| 1 | Prove governance works | `x-api-key` validation + AuthorizationPolicy + mTLS enforce end-to-end |
| 2 | Identify gaps | Gap analysis section below |
| 3 | Demonstrate multi-team discipline | Three independent folder domains, each deployable by a different team |

---

## Prerequisites

- [`kind`](https://kind.sigs.k8s.io/docs/user/quick-start/#installation)
- [`kubectl`](https://kubernetes.io/docs/tasks/tools/)
- [`istioctl`](https://istio.io/latest/docs/setup/getting-started/#download) v1.23+
- `curl`

---

## Quick Start

```bash
# From repo root
./hack/setup.sh
```

In a separate terminal, port-forward the gateway:

```bash
kubectl port-forward -n infra svc/poc-gateway-istio 8080:80
```

Then run the [verification tests](#verification).

Tear down when done:

```bash
./hack/teardown.sh
```

---

## Multi-Team Model

Gateway API resources map directly to team ownership boundaries:

```
┌──────────────┬─────────────────────────────────────┬──────────────────┐
│ Team / Role  │ Owns                                │ Namespace        │
├──────────────┼─────────────────────────────────────┼──────────────────┤
│ Infra Team   │ GatewayClass, Gateway               │ cluster / infra  │
│ App Team     │ HTTPRoute, Service, ReferenceGrant  │ team-payments    │
│ API Gov Team │ EnvoyFilter, AuthorizationPolicy,   │ infra / team-*   │
│ (LeanFlowPro)│ PeerAuthentication, interface specs │                  │
└──────────────┴─────────────────────────────────────┴──────────────────┘
```

The critical mechanic is **cross-namespace routing**:

1. Infra team creates `Gateway` in the `infra` namespace — done once.
2. App team creates `HTTPRoute` in `team-payments` with `parentRef` pointing to `infra/poc-gateway`.
3. App team creates `ReferenceGrant` in `team-payments` — grants the gateway permission to serve their routes.
4. No infra team involvement needed for step 2 or 3.

This self-service model is what nginx Ingress annotations could never cleanly provide.

---

## Verification

```bash
# Port-forward must be running first (see Quick Start)

# 1. Missing key → 401
curl -i http://localhost:8080/api/payments/get

# 2. Invalid key → 401
curl -i -H "x-api-key: wrong-key" http://localhost:8080/api/payments/get

# 3. Valid key → 200
curl -i -H "x-api-key: demo-key-001" http://localhost:8080/api/payments/get

# 4. Check cross-namespace HTTPRoute is accepted
kubectl get httproute -n team-payments
# Accepted: True   Programmed: True

# 5. Confirm mTLS STRICT is active on the backend pod
istioctl x describe pod \
  $(kubectl get pod -n team-payments -l app=backend -o name | head -1) \
  -n team-payments

# 6. Confirm direct pod bypass is denied (AuthorizationPolicy deny-all enforcing)
kubectl run -n team-payments bypass --image=curlimages/curl --rm -it \
  -- curl http://backend-svc:8080/get
# → RBAC: access denied
```

---

## Gap Analysis

### What Gateway API gives natively

| Capability | Mechanism |
|---|---|
| Role-separated resource ownership | GatewayClass / Gateway / HTTPRoute hierarchy |
| Cross-namespace route self-service | `parentRef` + `ReferenceGrant` |
| App team registers routes without infra access | HTTPRoute in their own namespace |
| Portable config | Works with Istio, Envoy Gateway, nginx-gateway-fabric |
| Native TLS termination | Gateway listener + cert Secret ref |
| Traffic splitting / weighted routing | HTTPRoute `backendRefs[].weight` |
| Header-based routing | HTTPRoute `matches[].headers` |
| Request header manipulation | HTTPRoute `filters[].requestHeaderModifier` |

### What still needs to be built (production path)

| Gap | What's needed | Priority |
|---|---|---|
| API key validation | EnvoyFilter (Lua/WASM) — no native Gateway API auth mechanism | P0 |
| LeanFlowPro → Istio provisioning bridge | Key-sync controller watching consumer Secrets | P0 |
| Rate limiting | EnvoyFilter or Envoy RLS (Redis-backed) | P1 |
| Key rotation | ESO refresh + EnvoyFilter reload trigger | P1 |
| Policy-as-code pipeline | GitOps (ArgoCD/Flux) reconciling `api-governance/` per cluster | P1 |
| Audit logging | Istio access log config + Envoy telemetry tap | P2 |
| Consumer identity propagation | Forward resolved consumer ID as `x-consumer-id` header | P2 |

---

## LeanFlowPro Interface Contracts

Defined in `api-governance/interface/`. No LeanFlowPro code changes needed for this POC —
these are the specs LeanFlowPro implements in the production integration phase.

| File | Purpose |
|---|---|
| `schemas/apikey-provision.json` | JSON Schema: payload LeanFlowPro sends when a key is approved |
| `schemas/policy-assign.json` | JSON Schema: payload LeanFlowPro sends when a policy is assigned |
| `templates/consumer-secret.yaml` | k8s Secret template: one per approved consumer, created in `infra` namespace |
| `templates/envoyfilter-delta.yaml` | Shows how the EnvoyFilter's allowed-keys table changes when a key is added |
| `templates/authz-allow.yaml` | Parameterised AuthorizationPolicy for service-to-service allow rules |

**Production provisioning flow:**

```
LeanFlowPro (key approved)
  └─► renders consumer-secret.yaml template
        └─► creates Secret in infra namespace
              └─► key-sync controller watches istio-gw/consumer=true Secrets
                    └─► patches EnvoyFilter inline_code with updated allowed-keys table
```

---

## Repository Layout

```
istio-gw/
├── hack/
│   ├── setup.sh                              # one-command setup
│   └── teardown.sh
├── infra-team/                               # Infra team owns
│   ├── namespace.yaml
│   ├── gatewayclass.yaml
│   └── gateway.yaml
├── app-team/
│   └── team-payments/                        # App team owns
│       ├── namespace.yaml
│       ├── backend.yaml
│       ├── httproute.yaml
│       └── referencegrant.yaml
└── api-governance/                           # Enterprise API team owns
    ├── envoyfilter/
    │   └── apikey-validation.yaml
    ├── security/
    │   ├── peer-auth.yaml
    │   └── authz-policy.yaml
    └── interface/
        ├── schemas/
        │   ├── apikey-provision.json
        │   └── policy-assign.json
        └── templates/
            ├── consumer-secret.yaml
            ├── envoyfilter-delta.yaml
            └── authz-allow.yaml
```
