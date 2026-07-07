#!/usr/bin/env bash
# resume-after-reconciliation.sh — runbook automation for
# docs/runbooks/eth-wbtx-resume-after-reconciliation.md (ETH-WBTX-R8).
#
# Unpauses both mint and redeem-request intake
# (EthereumWBTXBridge.setMintPaused(false) / setRedeemPaused(false)) but
# ONLY after a reconciliation report shows the reserve feed is no longer
# short: reconciliation.availableBackingWbtx must be >= reconciliation.totalSupply.
# This mirrors the RESERVE_DRIFT check in tools/monitor/monitor.sh — a halt
# should not be lifted while the same condition that (or one just like it)
# triggered it is still true.
#
# Guarded: refuses to run against a manifest for an unrecognized chainId, or
# whose contractsCodehash doesn't match the supplied observed on-chain state
# (see lib/manifest-guard.sh). ALSO refuses if the reconciliation report
# still shows an under-collateralized reserve.
#
# Usage:
#   resume-after-reconciliation.sh <manifest.json> <observed-state.json> <reconciliation-report.json>
#
# <reconciliation-report.json> shape: {"totalSupply": <int>, "availableBackingWbtx": <int>}
#
# By default this is a DRY RUN: it prints the `cast send` commands it would
# issue and exits 0 without touching any network. Set EXECUTE=1 plus
# RPC_URL and PRIVATE_KEY to actually send the transactions (requires
# PAUSER_ROLE/UNPAUSER-equivalent on the bridge — setMintPaused/
# setRedeemPaused are both gated on PAUSER_ROLE).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/manifest-guard.sh
source "$SCRIPT_DIR/lib/manifest-guard.sh"

usage() {
  echo "usage: $(basename "$0") <manifest.json> <observed-state.json> <reconciliation-report.json>" >&2
  exit 2
}

if [[ $# -ne 3 ]]; then
  usage
fi

MANIFEST="$1"
OBSERVED="$2"
RECONCILIATION="$3"

if ! ops_guard_manifest "$MANIFEST" "$OBSERVED"; then
  exit 1
fi

if [[ ! -f "$RECONCILIATION" ]]; then
  echo "resume-after-reconciliation: refuse: reconciliation report not found: $RECONCILIATION" >&2
  exit 1
fi
if ! jq empty "$RECONCILIATION" >/dev/null 2>&1; then
  echo "resume-after-reconciliation: refuse: reconciliation report is not valid JSON: $RECONCILIATION" >&2
  exit 1
fi

TOTAL_SUPPLY="$(jq -r '.totalSupply // empty' "$RECONCILIATION")"
AVAILABLE_BACKING_WBTX="$(jq -r '.availableBackingWbtx // empty' "$RECONCILIATION")"

if [[ -z "$TOTAL_SUPPLY" || -z "$AVAILABLE_BACKING_WBTX" ]]; then
  echo "resume-after-reconciliation: refuse: reconciliation report missing totalSupply/availableBackingWbtx: $RECONCILIATION" >&2
  exit 1
fi

if [[ "$AVAILABLE_BACKING_WBTX" -lt "$TOTAL_SUPPLY" ]]; then
  echo "resume-after-reconciliation: refuse: reserve still short (availableBackingWbtx=$AVAILABLE_BACKING_WBTX < totalSupply=$TOTAL_SUPPLY); do not resume" >&2
  exit 1
fi

BRIDGE="$(jq -r '.bridge' "$MANIFEST")"
CHAIN_ID="$(jq -r '.chainId' "$MANIFEST")"

if [[ "${EXECUTE:-0}" == "1" ]]; then
  : "${RPC_URL:?resume-after-reconciliation: RPC_URL must be set when EXECUTE=1}"
  : "${PRIVATE_KEY:?resume-after-reconciliation: PRIVATE_KEY must be set when EXECUTE=1 (holder must have PAUSER_ROLE)}"
  echo "resume-after-reconciliation: EXECUTING setMintPaused(false) + setRedeemPaused(false) on chainId=$CHAIN_ID bridge=$BRIDGE" >&2
  cast send "$BRIDGE" "setMintPaused(bool)" false --rpc-url "$RPC_URL" --private-key "$PRIVATE_KEY"
  cast send "$BRIDGE" "setRedeemPaused(bool)" false --rpc-url "$RPC_URL" --private-key "$PRIVATE_KEY"
else
  echo "[dry-run] reconciliation OK (availableBackingWbtx=$AVAILABLE_BACKING_WBTX >= totalSupply=$TOTAL_SUPPLY)"
  echo "[dry-run] would call: cast send $BRIDGE \"setMintPaused(bool)\" false --rpc-url <RPC_URL> --private-key <PRIVATE_KEY>"
  echo "[dry-run] would call: cast send $BRIDGE \"setRedeemPaused(bool)\" false --rpc-url <RPC_URL> --private-key <PRIVATE_KEY>"
  echo "[dry-run] chainId=$CHAIN_ID; set EXECUTE=1 with RPC_URL/PRIVATE_KEY to actually send these transactions." >&2
fi
