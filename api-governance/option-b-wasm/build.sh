#!/usr/bin/env bash
# build.sh — build the WASM filter image and load it into the kind cluster.
#
# Prerequisites:
#   • Docker
#   • kind cluster named istio-gw-poc is running
#
# Usage:
#   cd api-governance/option-b-wasm
#   ./build.sh
set -euo pipefail

CLUSTER_NAME="istio-gw-poc"
IMAGE_NAME="wasm-server:latest"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

echo "── Building WASM filter image ──"
docker build -t "$IMAGE_NAME" "$SCRIPT_DIR"

echo "── Loading image into kind cluster ($CLUSTER_NAME) ──"
kind load docker-image "$IMAGE_NAME" --name "$CLUSTER_NAME"

echo ""
echo "Done. Deploy with:"
echo "  kubectl apply -f api-governance/option-b-wasm/wasm-server.yaml"
echo "  kubectl apply -f api-governance/option-b-wasm/wasmplugin.yaml"
