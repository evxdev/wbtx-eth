#!/usr/bin/env bash
# pause-redeem-requests.sh — runbook automation for
# docs/runbooks/eth-wbtx-pause-redeem-requests.md (ETH-WBTX-R8). Calls
# EthereumWBTXBridge.setRedeemPaused(true). This blocks NEW requestRedeem()
# calls only; it does not affect fulfillRedeem()/refundRedeem() on already
# pending requests (see docs/runbooks for why those are handled
# separately via preserve-fulfill-refund.sh).
#
# Guarded: refuses to run against a manifest for an unrecognized chainId, or
# whose contractsCodehash doesn't match the supplied observed on-chain state
# (see lib/manifest-guard.sh).
#
# Usage:
#   pause-redeem-requests.sh <manifest.json> <observed-state.json>
#
# By default this is a DRY RUN: it prints the `cast send` command it would
# issue and exits 0 without touching any network. Set EXECUTE=1 plus
# RPC_URL and PRIVATE_KEY to actually send the transaction (requires
# PAUSER_ROLE on the bridge).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/manifest-guard.sh
source "$SCRIPT_DIR/lib/manifest-guard.sh"

usage() {
  echo "usage: $(basename "$0") <manifest.json> <observed-state.json>" >&2
  exit 2
}

if [[ $# -ne 2 ]]; then
  usage
fi

MANIFEST="$1"
OBSERVED="$2"

if ! ops_guard_manifest "$MANIFEST" "$OBSERVED"; then
  exit 1
fi

BRIDGE="$(jq -r '.bridge' "$MANIFEST")"
CHAIN_ID="$(jq -r '.chainId' "$MANIFEST")"

if [[ "${EXECUTE:-0}" == "1" ]]; then
  : "${RPC_URL:?pause-redeem-requests: RPC_URL must be set when EXECUTE=1}"
  : "${PRIVATE_KEY:?pause-redeem-requests: PRIVATE_KEY must be set when EXECUTE=1 (holder must have PAUSER_ROLE)}"
  echo "pause-redeem-requests: EXECUTING setRedeemPaused(true) on chainId=$CHAIN_ID bridge=$BRIDGE" >&2
  cast send "$BRIDGE" "setRedeemPaused(bool)" true --rpc-url "$RPC_URL" --private-key "$PRIVATE_KEY"
else
  echo "[dry-run] would call: cast send $BRIDGE \"setRedeemPaused(bool)\" true --rpc-url <RPC_URL> --private-key <PRIVATE_KEY>"
  echo "[dry-run] chainId=$CHAIN_ID; set EXECUTE=1 with RPC_URL/PRIVATE_KEY to actually send this transaction." >&2
fi
