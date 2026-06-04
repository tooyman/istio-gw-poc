#!/usr/bin/env bash
# sync-keys.sh — reads the ESO-synced k8s Secret, hashes each key value
# with SHA256, and patches WasmPlugin.spec.pluginConfig.consumers.
#
# Run this after:
#   • ESO syncs new/rotated keys from Vault
#   • After initial deployment of the WasmPlugin
#
# Production: replace with the key-sync controller (P0 backlog item).
#
# Usage: ./api-governance/option-b-wasm/sync-keys.sh
set -euo pipefail

NAMESPACE="infra"
SECRET_NAME="gateway-consumer-keys"
WASMPLUGIN_NAME="apikey-validation-wasm"

echo "Reading consumer keys from Secret $NAMESPACE/$SECRET_NAME ..."

# Build SHA256-hashed consumers map: sha256hex(api-key-value) → consumer-name
CONSUMERS=$(kubectl get secret "$SECRET_NAME" -n "$NAMESPACE" -o json | python3 -c "
import sys, json, base64, hashlib

secret = json.load(sys.stdin)
consumers = {}
for consumer_name, b64_key in secret['data'].items():
    if consumer_name.startswith('.'):
        continue
    raw_key = base64.b64decode(b64_key).decode('utf-8').strip()
    if not raw_key:
        continue
    key_hash = hashlib.sha256(raw_key.encode()).hexdigest()
    consumers[key_hash] = consumer_name
    print(f'  hashed {consumer_name}: sha256=***{key_hash[-8:]}', file=sys.stderr)

print(json.dumps(consumers, indent=2))
")

echo ""
echo "Patching WasmPlugin $NAMESPACE/$WASMPLUGIN_NAME with SHA256 hashes..."

kubectl patch wasmplugin "$WASMPLUGIN_NAME" -n "$NAMESPACE" \
  --type merge \
  --patch "{\"spec\":{\"pluginConfig\":{\"consumers\":$CONSUMERS}}}"

echo ""
echo "Done. WasmPlugin consumers map updated with $(echo "$CONSUMERS" | python3 -c "import sys,json; print(len(json.load(sys.stdin)))") SHA256-hashed key(s)."
echo "Istio will hot-reload the WASM plugin on the gateway pod."
