#!/usr/bin/env bash
# teardown.sh — delete the POC kind cluster.
set -euo pipefail

kind delete cluster --name istio-gw-poc
echo "Cluster istio-gw-poc deleted."
