#!/usr/bin/env bash
# smoke-production.sh — R12 production-proof lane: exercises the PRODUCTION
# EVX_LC_V1 verifier (the bonded EVX validator-set light client) end to end,
# driven by the durable Go proof-producer
# (services/proof-producer) instead of a forge script
# hand-signing everything in one atomic transaction the way smoke.sh's
# committee/EVX_LC legs do.
#
# NOTE: COMMITTEE_V1 (exercised by scripts/smoke.sh) is a pilot/dev-only
# proof mode (see EthereumWBTXCommitteeVerifier /
# ValidateEthereumWBTXReadiness.s.sol's "committee threshold too low" gate).
# This scenario is the production lane: EVX_LC_V1, checkpoint-anchored to the
# bonded EVX validator set.
#
# Flow:
#   1. up anvil + deploy (DeployEthereumWBTX.s.sol already wires EVX_LC).
#   2. Write a BTX deposit fixture; `proof-producer plan` computes its
#      checkpoint root; ProduceEVXCheckpoint.s.sol submits that
#      quorum-signed checkpoint (reusing the same dev EVX validator keys
#      SmokeEthereumWBTX.s.sol uses); `proof-producer run` broadcasts the
#      live mint and asserts it lands (receipt status 0x1).
#   3. Request a redeem on-chain (P2MR witness-v2 destination), then repeat the
#      plan/checkpoint/producer cycle for the payout leg, asserting the live
#      fulfillRedeem lands.
set -euo pipefail

# Newer `cast` renders large uints with a scientific-notation annotation, e.g.
# `20000000000 [2e10]`. Strip everything after the first token so the value is a
# bare integer safe for `[ ... -ge ... ]` and JSON interpolation. Without this,
# the integer tests below error out and (inside `if`) are silently treated as
# false — masking a real assertion failure (a "fake green").
cast_uint() {
  cast call "$@" | sed 's/[[:space:]].*//'
}

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SIM_DIR="$ROOT/simulator"
PRODUCER_DIR="$ROOT/services/proof-producer"
ENGINE="${ETHWBTX_ENGINE:-anvil}"
ADDRS="$SIM_DIR/.out/$ENGINE/addresses.json"
RPC_URL="${ETHWBTX_RPC_URL:-http://127.0.0.1:21645}"
PRIVATE_KEY="${ETHWBTX_PRIVATE_KEY:-0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80}"
WORK_DIR="$SIM_DIR/.out/$ENGINE/production-proof"

# Resolve a Go toolchain: prefer the pinned offline-capable install this repo's
# CLAUDE.md documents, fall back to whatever `go` is on PATH.
GO_BIN="${ETHWBTX_GO_BIN:-}"
if [ -z "$GO_BIN" ]; then
  if [ -x /home/administrator/.local/go/bin/go ]; then
    GO_BIN=/home/administrator/.local/go/bin/go
  else
    GO_BIN="$(command -v go || true)"
  fi
fi
if [ -z "$GO_BIN" ]; then
  echo "no go toolchain found; set ETHWBTX_GO_BIN=/path/to/go" >&2
  exit 2
fi

# go_run invokes the proof-producer CLI fully offline (no module proxy, no
# sumdb, no go.work interference from the repo root) — see CLAUDE.md's
# offline-Go-build convention.
go_run() {
  (
    cd "$PRODUCER_DIR" &&
      GOWORK=off GOPROXY=off GOSUMDB=off GOFLAGS=-mod=mod "$GO_BIN" run ./cmd/proof-producer "$@"
  )
}

submit_checkpoint() {
  local height="$1" root="$2"
  ETH_WBTX_EVX_LC="$evx_lc" \
    ETH_WBTX_CHECKPOINT_HEIGHT="$height" \
    ETH_WBTX_CHECKPOINT_ROOT="$root" \
    FOUNDRY_CONFIG=foundry.toml \
    forge script --root . script/ProduceEVXCheckpoint.s.sol \
    --sig run --rpc-url "$RPC_URL" --private-key "$PRIVATE_KEY" --broadcast >/dev/null
}

cd "$ROOT"
mkdir -p "$WORK_DIR"
# This smoke creates fresh height-1 fixtures on every run. Reusing an old
# producer cursor would make the file feed skip the new object at the same
# synthetic height, so clear only this script's generated cursors.
rm -f "$WORK_DIR/deposit-cursor.json" "$WORK_DIR/payout-cursor.json"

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

echo "note: COMMITTEE_V1 (scripts/smoke.sh) is pilot/dev only; this scenario exercises the PRODUCTION EVX_LC_V1 lane (bonded EVX validator-set light client)."

actor="$(cast wallet address "$PRIVATE_KEY")"
btx_chain_id="$(cast call "$bridge" 'btxChainId()(uint64)' --rpc-url "$RPC_URL")"
dest_chain_id="$(cast chain-id --rpc-url "$RPC_URL")"
proof_mode="$(cast keccak "EVX_LC_V1")"

# ---- Leg 1: BTX deposit -> live EVX_LC mint, delivered by the producer ----

deposit_txid="$(cast keccak "eth-wbtx-production-proof-deposit-$(date +%s%N)")"
deposit_fixture="$WORK_DIR/deposit-fixture.json"
cat >"$deposit_fixture" <<JSON
[
  {
    "kind": "deposit",
    "blockHeight": 1,
    "blockHash": "0xblock1",
    "txid": "$deposit_txid",
    "vout": 0,
    "amountSat": 300000,
    "sourceChainId": $btx_chain_id,
    "recipient": "$actor"
  }
]
JSON

deposit_plan="$WORK_DIR/deposit-plan.json"
go_run plan \
  --fixture "$deposit_fixture" \
  --rpc-url "$RPC_URL" \
  --bridge "$bridge" \
  --proof-mode "$proof_mode" \
  --destination-chain-id "$dest_chain_id" \
  --light-client "$evx_lc" \
  --out "$deposit_plan"

deposit_height="$(jq -r '.checkpointHeight' "$deposit_plan")"
deposit_root="$(jq -r '.root' "$deposit_plan")"
submit_checkpoint "$deposit_height" "$deposit_root"

balance_before="$(cast_uint "$token" 'balanceOf(address)(uint256)' "$actor" --rpc-url "$RPC_URL")"

go_run run \
  --plan "$deposit_plan" \
  --rpc-url "$RPC_URL" \
  --bridge "$bridge" \
  --from "$actor" \
  --proof-mode "$proof_mode" \
  --destination-chain-id "$dest_chain_id" \
  --min-confirmations 0 \
  --allow-zero-confirmations \
  --cursor "$WORK_DIR/deposit-cursor.json"

balance_after="$(cast_uint "$token" 'balanceOf(address)(uint256)' "$actor" --rpc-url "$RPC_URL")"
if [ "$balance_after" = "$balance_before" ]; then
  echo "production-proof mint did not increase actor balance ($balance_before -> $balance_after)" >&2
  exit 1
fi
echo "ok: EVX_LC mint delivered (balance $balance_before -> $balance_after)"

# ---- Leg 2: on-chain redeem request + producer-built fulfillment proof ----

redeem_wbtx="20000000000" # 2 * SAT_SCALE (1e10) -> amountSat=2
redeem_sat=2
# BTX P2MR (post-quantum, witness v2) destination: OP_2 (0x52) PUSH32 (0x20)
# + 32 nonzero bytes = 34-byte scriptPubKey. Legacy/P2TR are rejected.
destination="0x5220$(printf '11%.0s' $(seq 1 32))"

cast send "$token" 'approve(address,uint256)' "$bridge" "$redeem_wbtx" \
  --rpc-url "$RPC_URL" --private-key "$PRIVATE_KEY" >/dev/null
cast send "$bridge" 'requestRedeem(uint256,bytes)' "$redeem_wbtx" "$destination" \
  --rpc-url "$RPC_URL" --private-key "$PRIVATE_KEY" >/dev/null

redeem_id="$(cast_uint "$bridge" 'redeemNonce()(uint256)' --rpc-url "$RPC_URL")"
dest_hash="0x$(printf '%s' "${destination#0x}" | xxd -r -p | openssl dgst -sha256 -binary | xxd -p -c 256)"

payout_txid="$(cast keccak "eth-wbtx-production-proof-payout-$(date +%s%N)")"
payout_fixture="$WORK_DIR/payout-fixture.json"
cat >"$payout_fixture" <<JSON
[
  {
    "kind": "payout",
    "blockHeight": 1,
    "blockHash": "0xblock1",
    "txid": "$payout_txid",
    "vout": 0,
    "amountSat": $redeem_sat,
    "redeemId": $redeem_id,
    "destinationScriptPubKey": "$destination",
    "destinationHash": "$dest_hash"
  }
]
JSON

payout_plan="$WORK_DIR/payout-plan.json"
go_run plan \
  --fixture "$payout_fixture" \
  --rpc-url "$RPC_URL" \
  --bridge "$bridge" \
  --proof-mode "$proof_mode" \
  --destination-chain-id "$dest_chain_id" \
  --light-client "$evx_lc" \
  --out "$payout_plan"

payout_height="$(jq -r '.checkpointHeight' "$payout_plan")"
payout_root="$(jq -r '.root' "$payout_plan")"
submit_checkpoint "$payout_height" "$payout_root"

pending_before="$(cast_uint "$bridge" 'pendingRedeemWbtx()(uint256)' --rpc-url "$RPC_URL")"

go_run run \
  --plan "$payout_plan" \
  --rpc-url "$RPC_URL" \
  --bridge "$bridge" \
  --from "$actor" \
  --proof-mode "$proof_mode" \
  --min-confirmations 0 \
  --allow-zero-confirmations \
  --cursor "$WORK_DIR/payout-cursor.json"

pending_after="$(cast_uint "$bridge" 'pendingRedeemWbtx()(uint256)' --rpc-url "$RPC_URL")"
if [ "$pending_after" -ge "$pending_before" ]; then
  echo "production-proof fulfillRedeem did not reduce pendingRedeemWbtx ($pending_before -> $pending_after)" >&2
  exit 1
fi
echo "ok: EVX_LC redeem fulfillment delivered (pendingRedeemWbtx $pending_before -> $pending_after)"

echo "ok: production-proof smoke passed"
