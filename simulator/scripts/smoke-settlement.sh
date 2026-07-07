#!/usr/bin/env bash
# smoke-settlement.sh — Workstream C4: the CONTRACT-side WBTXSettlement smoke on local Anvil.
#
# This exercises WBTXSettlement itself (v1: upfront-funded + EIP-2612 permit modes; BTX-origin is
# deferred to v2 and has no entrypoint at all — see WBTXSettlement's contract-header deferral note).
# The full lite-bridge-daemon integration smoke (services/lite-bridge/, off-chain proof pipeline) is
# a SEPARATE lane pending that backend; this script never touches it.
#
# Flow:
#   1. anvil up + DeployEthereumWBTX (dev, reused if already deployed) + DeployWBTXSettlement (dev
#      mock USDC/USDT/WBTC counter-assets, ETH implicitly allowed) + ConfigureWBTXSettlement
#      (idempotency re-run).
#   2. Fund a maker with real bridge-minted wBTX (COMMITTEE_V1 proof).
#   3. Upfront createAgreement + fillAgreement with ETH — assert wBTX -> wbtxRecipient,
#      ETH -> counterAssetRecipient.
#   4. Upfront createAgreement + fill with the USDC mock (SafeERC20 + balance-delta).
#   5. fillWithPermit — atomic create+fill from a maker EIP-712 signature + a REAL EIP-2612 permit
#      signature (counter-asset: WBTC mock).
#   6. Expiry refund path: a short-expiry agreement is created, real Anvil wall-clock time is
#      advanced past its expiry (`evm_increaseTime`/`evm_mine` — a forge script cannot itself
#      advance the real node's clock, only its own local simulation), then the maker reclaims it.
#   7. A monitor stream mapping WBTXSettlement's `openWbtxLiabilities <= wbtx.balanceOf(this)`
#      invariant onto the existing bridge monitor's RESERVE_DRIFT check (liabilities-owed as
#      "totalSupply", wBTX backing as "reserveAmount") is run through the unmodified
#      tools/monitor/monitor.sh; asserts a clean pass (no alerts of any severity).
#   8. ValidateEthereumWBTXReadiness.checkSettlementReadiness: a dev config (production=false)
#      passes; a placeholder EOA-admin production config is proven to REJECT.
set -euo pipefail

cast_uint() {
  cast call "$@" | sed 's/[[:space:]].*//'
}

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SIM_DIR="$ROOT/simulator"
ENGINE="${ETHWBTX_ENGINE:-anvil}"
RPC_URL="${ETHWBTX_RPC_URL:-http://127.0.0.1:21645}"
PRIVATE_KEY="${ETHWBTX_PRIVATE_KEY:-0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80}"
ADDRS="$SIM_DIR/.out/$ENGINE/addresses.json"
WORK_DIR="$SIM_DIR/.out/$ENGINE/settlement-smoke"
REFUND_CANDIDATE="$WORK_DIR/refund-candidate.json"
STREAM="$WORK_DIR/monitor-stream.jsonl"

if [ "$ENGINE" != "anvil" ]; then
  echo "settlement smoke uses Anvil time travel (evm_increaseTime); set ETHWBTX_ENGINE=anvil" >&2
  exit 2
fi

cd "$ROOT"
mkdir -p "$WORK_DIR"
: >"$STREAM"

append_state() {
  local label="$1" settlement="$2" token="$3" ts block reserve supply
  ts="$(cast block latest --json --rpc-url "$RPC_URL" | jq -r '.timestamp')"
  ts="$((ts))"
  block="$(cast block-number --rpc-url "$RPC_URL")"
  # Maps WBTXSettlement's HARD invariant (openWbtxLiabilities <= wbtx.balanceOf(this)) onto the
  # existing bridge monitor's RESERVE_DRIFT check: "totalSupply" = liabilities owed,
  # "reserveAmount" = wBTX actually held as backing. queuedMint/pendingRedeem/window fields have no
  # settlement-side analog and are held constant at 0/0 across every sample (no growth -> no
  # alert); reserveUpdatedAt/chainHeight/proofCursorHeight are set to "now" every sample (no
  # staleness/lag).
  supply="$(cast_uint "$settlement" 'openWbtxLiabilities()(uint256)' --rpc-url "$RPC_URL")"
  reserve="$(cast_uint "$token" 'balanceOf(address)(uint256)' "$settlement" --rpc-url "$RPC_URL")"
  jq -nc \
    --arg label "$label" --argjson ts "$ts" --argjson block "$block" \
    --argjson totalSupply "$supply" --argjson reserveAmount "$reserve" \
    '{type:"state", label:$label, ts:$ts, totalSupply:$totalSupply, reserveAmount:$reserveAmount,
      queuedMintWbtx:0, pendingRedeemWbtx:0, windowMintCapSat:0, windowMintedSat:0,
      reserveUpdatedAt:$ts, chainHeight:$block, proofCursorHeight:$block}' >>"$STREAM"
}

append_event() {
  local kind="$1"
  local ts
  ts="$(cast block latest --json --rpc-url "$RPC_URL" | jq -r '.timestamp')"
  jq -nc --arg kind "$kind" --argjson ts "$((ts))" '{type:"event", kind:$kind, ts:$ts}' >>"$STREAM"
}

# ---- Step 1: up + deploy + configure ----

"$SIM_DIR/bin/eth-wbtx-sim" up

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

ETH_WBTX_TOKEN="$token" \
ETH_WBTX_BRIDGE="$bridge" \
ETH_WBTX_SETTLEMENT_DEPLOYMENT_OUT="$ADDRS" \
FOUNDRY_CONFIG=foundry.toml \
  forge script --root . script/DeployWBTXSettlement.s.sol \
  --sig run --rpc-url "$RPC_URL" --private-key "$PRIVATE_KEY" --broadcast >/dev/null

settlement="$(jq -r '.contracts.WBTXSettlement' "$ADDRS")"
usdc="$(jq -r '.settlement.allowedCounterAssets[0]' "$ADDRS")"
usdt="$(jq -r '.settlement.allowedCounterAssets[1]' "$ADDRS")"
wbtc="$(jq -r '.settlement.allowedCounterAssets[2]' "$ADDRS")"

if [ -z "$settlement" ] || [ "$settlement" = "null" ]; then
  echo "DeployWBTXSettlement did not record .contracts.WBTXSettlement in $ADDRS" >&2
  exit 1
fi

echo "ok: WBTXSettlement deployed $settlement (usdc=$usdc usdt=$usdt wbtc=$wbtc)"

# Idempotency re-run: dev deploy already granted PAUSER/RESCUER + allowlisted every counter asset
# (admin == deployer branch), so this must be a pure no-op (every guard skipped, no revert).
ETH_WBTX_SETTLEMENT="$settlement" \
ETH_WBTX_SETTLEMENT_USDC="$usdc" \
ETH_WBTX_SETTLEMENT_USDT="$usdt" \
ETH_WBTX_SETTLEMENT_WBTC="$wbtc" \
FOUNDRY_CONFIG=foundry.toml \
  forge script --root . script/ConfigureWBTXSettlement.s.sol \
  --sig run --rpc-url "$RPC_URL" --private-key "$PRIVATE_KEY" --broadcast >/dev/null
echo "ok: ConfigureWBTXSettlement idempotent re-run passed"

append_state "post-deploy" "$settlement" "$token"

# ---- Steps 2-5: fund + ETH leg + USDC leg + permit leg (+ refund-candidate creation) ----

rm -f "$REFUND_CANDIDATE"
ETH_WBTX_TOKEN="$token" \
ETH_WBTX_BRIDGE="$bridge" \
ETH_WBTX_SETTLEMENT="$settlement" \
ETH_WBTX_SETTLEMENT_USDC="$usdc" \
ETH_WBTX_SETTLEMENT_WBTC="$wbtc" \
ETH_WBTX_SETTLEMENT_SMOKE_OUT="$REFUND_CANDIDATE" \
FOUNDRY_CONFIG=foundry.toml \
  forge script --root . script/SmokeWBTXSettlement.s.sol \
  --sig run --rpc-url "$RPC_URL" --private-key "$PRIVATE_KEY" --broadcast

append_event "agreementFunded"
append_event "agreementFilled"
append_state "post-legs" "$settlement" "$token"

echo "ok: fund + ETH leg + USDC leg + EIP-2612 permit leg all settled"

# ---- Step 6: expiry refund path ----

if [ ! -f "$REFUND_CANDIDATE" ]; then
  echo "SmokeWBTXSettlement did not write $REFUND_CANDIDATE" >&2
  exit 1
fi

maker_pk="$(cast keccak "eth-wbtx-settlement-smoke-maker")"
maker="$(cast wallet address --private-key "$maker_pk")"
agreement_id="$(jq -r '.agreementId' "$REFUND_CANDIDATE")"
refund_wbtx_amount="$(jq -r '.wbtxAmount' "$REFUND_CANDIDATE")"

recorded_maker="$(jq -r '.maker' "$REFUND_CANDIDATE" | tr '[:upper:]' '[:lower:]')"
if [ "$recorded_maker" != "$(printf '%s' "$maker" | tr '[:upper:]' '[:lower:]')" ]; then
  echo "refund-candidate maker mismatch: $recorded_maker != $maker" >&2
  exit 1
fi

maker_wbtx_before="$(cast_uint "$token" 'balanceOf(address)(uint256)' "$maker" --rpc-url "$RPC_URL")"

# The refund candidate's expiry is `creation-time + 3600s` (see SmokeWBTXSettlement.s.sol's
# _createRefundCandidate for why the margin is generous rather than tight); jump well past it.
cast rpc evm_increaseTime 3700 --rpc-url "$RPC_URL" >/dev/null
cast rpc evm_mine --rpc-url "$RPC_URL" >/dev/null

cast send "$settlement" 'refundAgreement(bytes32)' "$agreement_id" \
  --rpc-url "$RPC_URL" --private-key "$maker_pk" >/dev/null

maker_wbtx_after="$(cast_uint "$token" 'balanceOf(address)(uint256)' "$maker" --rpc-url "$RPC_URL")"
expected_after="$((maker_wbtx_before + refund_wbtx_amount))"
if [ "$maker_wbtx_after" != "$expected_after" ]; then
  echo "refund did not credit maker as expected ($maker_wbtx_before -> $maker_wbtx_after, expected $expected_after)" >&2
  exit 1
fi

append_event "agreementRefunded"
append_state "post-refund" "$settlement" "$token"

echo "ok: expiry refund path settled (maker wBTX $maker_wbtx_before -> $maker_wbtx_after)"

# ---- Step 7: monitor pass (no alerts of any severity) ----

if ! "$ROOT/tools/monitor/monitor.sh" "$STREAM" "$ROOT/tools/monitor/monitor.config.json"; then
  echo "monitor raised an alert against the settlement stream $STREAM" >&2
  exit 1
fi
echo "ok: monitor stream $STREAM clean (no alerts)"

# ---- Step 8: readiness — dev config passes; placeholder EOA-admin production config rejects ----

good_out="$WORK_DIR/readiness-good.log"
if ! ETH_WBTX_TOKEN="$token" ETH_WBTX_BRIDGE="$bridge" \
  FOUNDRY_CONFIG=foundry.toml \
  forge script --root . script/ValidateEthereumWBTXReadiness.s.sol \
  --sig 'checkSettlementReadiness(address,address,address,bool,address[],bytes32)' \
  "$settlement" "$token" "$bridge" false "[$usdc,$usdt,$wbtc]" \
  0x0000000000000000000000000000000000000000000000000000000000000000 \
  --rpc-url "$RPC_URL" >"$good_out" 2>&1; then
  echo "settlement readiness (dev, production=false) should have PASSED but did not:" >&2
  cat "$good_out" >&2
  exit 1
fi
echo "ok: settlement readiness dev config passes"

# A placeholder counter-asset (not a dev-mock, but also never allowlisted by the dev deploy) run
# under production=true; the dev deployment's admin defaults to the deployer (a plain EOA), so
# this must be rejected on "settlement admin is EOA" once past the allowlist checks. Allowlist the
# placeholder first so the failure isolates to the admin check rather than an allowlist miss.
placeholder_asset="0x000000000000000000000000000000000000bEEF"
cast send "$settlement" 'allowCounterAsset(address)' "$placeholder_asset" \
  --rpc-url "$RPC_URL" --private-key "$PRIVATE_KEY" >/dev/null

bad_out="$WORK_DIR/readiness-bad.log"
if ETH_WBTX_TOKEN="$token" ETH_WBTX_BRIDGE="$bridge" \
  FOUNDRY_CONFIG=foundry.toml \
  forge script --root . script/ValidateEthereumWBTXReadiness.s.sol \
  --sig 'checkSettlementReadiness(address,address,address,bool,address[],bytes32)' \
  "$settlement" "$token" "$bridge" true "[$placeholder_asset]" \
  0x0000000000000000000000000000000000000000000000000000000000000000 \
  --rpc-url "$RPC_URL" >"$bad_out" 2>&1; then
  echo "settlement readiness (placeholder EOA-admin, production=true) should have REJECTED but passed:" >&2
  cat "$bad_out" >&2
  exit 1
fi
if ! grep -q "settlement admin is EOA" "$bad_out"; then
  echo "settlement readiness rejected for the wrong reason (expected 'settlement admin is EOA'):" >&2
  cat "$bad_out" >&2
  exit 1
fi
echo "ok: settlement readiness placeholder EOA-admin production config rejects (settlement admin is EOA)"

echo "ok: settlement smoke passed (deploy+configure, fund, ETH leg, USDC leg, permit leg, expiry refund, monitor, readiness)"
