#!/usr/bin/env bash
# Unseal OpenBao after a reboot (needs 3 of the 5 keys). Installed as /usr/local/bin/bao-unseal.
set -euo pipefail
while docker exec openbao bao status -format=json | jq -e '.sealed' >/dev/null; do
  read -rsp "Unseal key (hidden): " k; echo
  docker exec openbao bao operator unseal "$k" >/dev/null || echo "Rejected"
done
echo "OpenBao unsealed."
