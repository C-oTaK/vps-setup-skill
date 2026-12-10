#!/usr/bin/env bash
# Unseal OpenBao after a reboot (needs 3 of the 5 keys). Installed as /usr/local/bin/bao-unseal.
set -euo pipefail
# Prints "true" or "false". `bao status` exits 2 when sealed but still prints JSON, so its exit
# code is ignored and the JSON is checked instead; anything else (container down) is an error.
bao_sealed() {
  local out s
  out="$(docker exec openbao bao status -format=json 2>/dev/null || true)"
  s="$(jq -r '.sealed | if type == "boolean" then tostring else empty end' <<<"$out" 2>/dev/null || true)"
  [[ -n "$s" ]] || { echo "Cannot read OpenBao status (is the openbao container running?)" >&2; return 2; }
  echo "$s"
}

while [[ "$(bao_sealed)" == true ]]; do
  read -rsp "Unseal key (hidden): " k; echo
  docker exec openbao bao operator unseal "$k" >/dev/null || echo "Rejected"
done
[[ "$(bao_sealed)" == false ]] || { echo "OpenBao is still not unsealed." >&2; exit 1; }
echo "OpenBao unsealed."
