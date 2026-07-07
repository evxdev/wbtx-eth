#!/usr/bin/env bash
# preserve-fulfill-refund.sh — runbook automation for
# docs/runbooks/eth-wbtx-preserve-fulfill-refund.md (ETH-WBTX-R8).
#
# Resolves ONE already-pending redeem (identified by redeemId) without
# losing track of it ("preserve") by either:
#   - fulfilling it (EthereumWBTXBridge.fulfillRedeem) if a valid off-chain
#     proof is supplied, or
#   - refunding it (EthereumWBTXBridge.refundRedeem) once its refund window
#     has opened.
# Both functions are permissionless on the bridge (no role check) so this
# script does not require any special role — but it MUST still pass the
# manifest guard so it can never be pointed at the wrong deployment.
#
# Guarded: refuses to run against a manifest for an unrecognized chainId, or
# whose contractsCodehash doesn't match the supplied observed on-chain state
# (see lib/manifest-guard.sh).
#
# Usage (fulfill path — all 5 proof args required together):
#   preserve-fulfill-refund.sh <manifest.json> <observed-state.json> \
#       fulfill <redeemId> <btxTxid> <vout> <expiry> <proofMode> <proofHex>
#
# Usage (refund path — only valid once block.timestamp >= refundAfter):
#   preserve-fulfill-refund.sh <manifest.json> <observed-state.json> \
#       refund <redeemId>
#
# By default this is a DRY RUN: it prints the `cast send` command it would
# issue and exits 0 without touching any network. Set EXECUTE=1 plus
# RPC_URL and PRIVATE_KEY to actually send the transaction.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/manifest-guard.sh
source "$SCRIPT_DIR/lib/manifest-guard.sh"

usage() {
  cat >&2 <<'USAGE'
usage:
  preserve-fulfill-refund.sh <manifest.json> <observed-state.json> fulfill <redeemId> <btxTxid> <vout> <expiry> <proofMode> <proofHex>
  preserve-fulfill-refund.sh <manifest.json> <observed-state.json> refund <redeemId>
USAGE
  exit 2
}

if [[ $# -lt 4 ]]; then
  usage
fi

MANIFEST="$1"
OBSERVED="$2"
MODE="$3"
REDEEM_ID="$4"

if ! ops_guard_manifest "$MANIFEST" "$OBSERVED"; then
  exit 1
fi

BRIDGE="$(jq -r '.bridge' "$MANIFEST")"
CHAIN_ID="$(jq -r '.chainId' "$MANIFEST")"

case "$MODE" in
  fulfill)
    if [[ $# -ne 9 ]]; then
      usage
    fi
    BTX_TXID="$5"
    VOUT="$6"
    EXPIRY="$7"
    PROOF_MODE="$8"
    PROOF_HEX="$9"
    if [[ "${EXECUTE:-0}" == "1" ]]; then
      : "${RPC_URL:?preserve-fulfill-refund: RPC_URL must be set when EXECUTE=1}"
      : "${PRIVATE_KEY:?preserve-fulfill-refund: PRIVATE_KEY must be set when EXECUTE=1}"
      echo "preserve-fulfill-refund: EXECUTING fulfillRedeem($REDEEM_ID, ...) on chainId=$CHAIN_ID bridge=$BRIDGE" >&2
      cast send "$BRIDGE" "fulfillRedeem(uint256,bytes32,uint32,uint64,bytes32,bytes)" \
        "$REDEEM_ID" "$BTX_TXID" "$VOUT" "$EXPIRY" "$PROOF_MODE" "$PROOF_HEX" \
        --rpc-url "$RPC_URL" --private-key "$PRIVATE_KEY"
    else
      echo "[dry-run] would call: cast send $BRIDGE \"fulfillRedeem(uint256,bytes32,uint32,uint64,bytes32,bytes)\" $REDEEM_ID $BTX_TXID $VOUT $EXPIRY $PROOF_MODE $PROOF_HEX --rpc-url <RPC_URL> --private-key <PRIVATE_KEY>"
      echo "[dry-run] chainId=$CHAIN_ID; set EXECUTE=1 with RPC_URL/PRIVATE_KEY to actually send this transaction." >&2
    fi
    ;;
  refund)
    if [[ $# -ne 4 ]]; then
      usage
    fi
    if [[ "${EXECUTE:-0}" == "1" ]]; then
      : "${RPC_URL:?preserve-fulfill-refund: RPC_URL must be set when EXECUTE=1}"
      : "${PRIVATE_KEY:?preserve-fulfill-refund: PRIVATE_KEY must be set when EXECUTE=1}"
      echo "preserve-fulfill-refund: EXECUTING refundRedeem($REDEEM_ID) on chainId=$CHAIN_ID bridge=$BRIDGE" >&2
      cast send "$BRIDGE" "refundRedeem(uint256)" "$REDEEM_ID" --rpc-url "$RPC_URL" --private-key "$PRIVATE_KEY"
    else
      echo "[dry-run] would call: cast send $BRIDGE \"refundRedeem(uint256)\" $REDEEM_ID --rpc-url <RPC_URL> --private-key <PRIVATE_KEY>"
      echo "[dry-run] chainId=$CHAIN_ID; set EXECUTE=1 with RPC_URL/PRIVATE_KEY to actually send this transaction." >&2
    fi
    ;;
  *)
    usage
    ;;
esac
