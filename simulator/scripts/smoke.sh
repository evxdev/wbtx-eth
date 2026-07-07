#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SIM_DIR="$ROOT/simulator"
ENGINE="${ETHWBTX_ENGINE:-anvil}"
ADDRS="$SIM_DIR/.out/$ENGINE/addresses.json"

cd "$ROOT"
"$SIM_DIR/bin/eth-wbtx-sim" up
FOUNDRY_CONFIG=foundry.toml forge test --root . --offline

ensure_deployment() {
  if [ ! -f "$ADDRS" ]; then
    "$SIM_DIR/bin/eth-wbtx-sim" deploy
    return
  fi

  if "$SIM_DIR/scripts/health.sh" >/dev/null 2>&1; then
    return
  fi

  echo "deployment output is stale for the live RPC; redeploying"
  rm -f "$ADDRS"
  "$SIM_DIR/bin/eth-wbtx-sim" deploy
}

ensure_deployment

"$SIM_DIR/scripts/health.sh"

token="$(jq -r '.contracts.EthereumWBTX' "$ADDRS")"
bridge="$(jq -r '.contracts.EthereumWBTXBridge' "$ADDRS")"
evx_lc="$(jq -r '.contracts.EVXValidatorLightClient' "$ADDRS")"
evx_verifier="$(jq -r '.contracts.EthereumWBTXEVXVerifier' "$ADDRS")"

ETH_WBTX_TOKEN="$token" \
ETH_WBTX_BRIDGE="$bridge" \
ETH_WBTX_EVX_LC="$evx_lc" \
ETH_WBTX_EVX_VERIFIER="$evx_verifier" \
ETH_WBTX_SMOKE_PRIVATE_KEY="${ETHWBTX_PRIVATE_KEY:-0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80}" \
FOUNDRY_CONFIG=foundry.toml \
forge script --root . script/SmokeEthereumWBTX.s.sol \
  --sig run --rpc-url "${ETHWBTX_RPC_URL:-http://127.0.0.1:21645}" --broadcast

echo "ok: live mint/redeem smoke passed"
