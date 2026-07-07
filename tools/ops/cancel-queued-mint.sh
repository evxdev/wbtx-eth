#!/usr/bin/env bash
# cancel-queued-mint.sh — runbook automation for
# docs/runbooks/eth-wbtx-cancel-queued-mint.md (ETH-WBTX-R8). Calls
# EthereumWBTXBridge.cancelQueuedMint(sourceChainId, sourceTxid, sourceVout,
# proofMode), which requires GUARDIAN_ROLE and unwinds a mint that was
# queued (optimistic-threshold path) but must not be allowed to execute.
#
# Guarded: refuses to run against a manifest for an unrecognized chainId, or
# whose contractsCodehash doesn't match the supplied observed on-chain state
# (see lib/manifest-guard.sh).
#
# Usage:
#   cancel-queued-mint.sh <manifest.json> <observed-state.json> \
#       <sourceChainId> <sourceTxid> <sourceVout> <proofMode>
#
# By default this is a DRY RUN: it prints the `cast send` command it would
# issue and exits 0 without touching any network. Set EXECUTE=1 plus
# RPC_URL and PRIVATE_KEY to actually send the transaction (requires
# GUARDIAN_ROLE on the bridge).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/manifest-guard.sh
source "$SCRIPT_DIR/lib/manifest-guard.sh"

usage() {
  echo "usage: $(basename "$0") <manifest.json> <observed-state.json> <sourceChainId> <sourceTxid> <sourceVout> <proofMode>" >&2
  exit 2
}

if [[ $# -ne 6 ]]; then
  usage
fi

MANIFEST="$1"
OBSERVED="$2"
SOURCE_CHAIN_ID="$3"
SOURCE_TXID="$4"
SOURCE_VOUT="$5"
PROOF_MODE="$6"

if ! ops_guard_manifest "$MANIFEST" "$OBSERVED"; then
  exit 1
fi

BRIDGE="$(jq -r '.bridge' "$MANIFEST")"
CHAIN_ID="$(jq -r '.chainId' "$MANIFEST")"

if [[ "${EXECUTE:-0}" == "1" ]]; then
  : "${RPC_URL:?cancel-queued-mint: RPC_URL must be set when EXECUTE=1}"
  : "${PRIVATE_KEY:?cancel-queued-mint: PRIVATE_KEY must be set when EXECUTE=1 (holder must have GUARDIAN_ROLE)}"
  echo "cancel-queued-mint: EXECUTING cancelQueuedMint($SOURCE_CHAIN_ID, $SOURCE_TXID, $SOURCE_VOUT, $PROOF_MODE) on chainId=$CHAIN_ID bridge=$BRIDGE" >&2
  cast send "$BRIDGE" "cancelQueuedMint(uint64,bytes32,uint32,bytes32)" \
    "$SOURCE_CHAIN_ID" "$SOURCE_TXID" "$SOURCE_VOUT" "$PROOF_MODE" \
    --rpc-url "$RPC_URL" --private-key "$PRIVATE_KEY"
else
  echo "[dry-run] would call: cast send $BRIDGE \"cancelQueuedMint(uint64,bytes32,uint32,bytes32)\" $SOURCE_CHAIN_ID $SOURCE_TXID $SOURCE_VOUT $PROOF_MODE --rpc-url <RPC_URL> --private-key <PRIVATE_KEY>"
  echo "[dry-run] chainId=$CHAIN_ID; set EXECUTE=1 with RPC_URL/PRIVATE_KEY to actually send this transaction." >&2
fi
