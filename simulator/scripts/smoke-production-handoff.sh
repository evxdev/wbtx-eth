#!/usr/bin/env bash
# smoke-production-handoff.sh — live JSON-RPC coverage for the production-like
# handoff paths that the normal dev smoke intentionally skips:
#   * admin != deployer, with a contract admin executing ConfigureEthereumWBTX;
#   * QuorumReserveGate wired into the bridge and gating a live EVX_LC mint;
#   * request -> timeout -> refund over JSON-RPC;
#   * monitor/ops tooling run against this deployment's observed state.
set -euo pipefail

cast_uint() {
  cast call "$@" | sed 's/[[:space:]].*//'
}

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SIM_DIR="$ROOT/simulator"
ENGINE="${ETHWBTX_ENGINE:-anvil}"
RPC_URL="${ETHWBTX_RPC_URL:-http://127.0.0.1:21645}"
PRIVATE_KEY="${ETHWBTX_PRIVATE_KEY:-0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80}"
OUT_DIR="$SIM_DIR/.out/$ENGINE"
ADDRS="$OUT_DIR/addresses.json"
ADMIN_OUT="$OUT_DIR/admin-executor.json"
WORK_DIR="$OUT_DIR/production-handoff"
STREAM="$WORK_DIR/live-monitor.jsonl"
OBSERVED="$WORK_DIR/observed-codehash.json"
MANIFEST="$WORK_DIR/canonical-rehearsal.manifest.json"

if [ "$ENGINE" != "anvil" ]; then
  echo "production-handoff smoke uses Anvil time travel; set ETHWBTX_ENGINE=anvil" >&2
  exit 2
fi

cd "$ROOT"
mkdir -p "$WORK_DIR"
: >"$STREAM"

key_for() {
  cast keccak "$1"
}

addr_for_key() {
  cast wallet address --private-key "$1" | tr '[:upper:]' '[:lower:]'
}

normalize_addr() {
  local raw
  raw="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  raw="${raw#0x}"
  printf '0x%s\n' "${raw: -40}"
}

json_num() {
  local raw="$1"
  if [[ "$raw" == 0x* ]]; then
    cast --to-dec "$raw"
  else
    printf '%s\n' "$raw"
  fi
}

sorted_placeholder_validators() {
  for i in 1 2 3 4; do
    addr_for_key "$(key_for "eth-wbtx-live-evx-validator-$i")"
  done | sort
}

send_json() {
  local out
  out="$(cast send "$@" --rpc-url "$RPC_URL" --private-key "$PRIVATE_KEY" --json)"
  printf '%s\n' "$out" | jq -r '.transactionHash // .hash'
}

send_json_pk() {
  local pk="$1"
  shift
  local out
  out="$(cast send "$@" --rpc-url "$RPC_URL" --private-key "$pk" --json)"
  printf '%s\n' "$out" | jq -r '.transactionHash // .hash'
}

append_state() {
  local label="$1" token="$2" bridge="$3" reserve="$4" ts block reserve_amount supply queued pending cap minted reserve_updated
  mkdir -p "$(dirname "$STREAM")"
  ts="$(json_num "$(cast block latest --json --rpc-url "$RPC_URL" | jq -r '.timestamp')")"
  block="$(json_num "$(cast block-number --rpc-url "$RPC_URL")")"
  reserve_amount="$(cast_uint "$reserve" 'availableBackingWbtx()(uint256)' --rpc-url "$RPC_URL")"
  reserve_updated="$(cast_uint "$reserve" 'lastUpdatedAt()(uint64)' --rpc-url "$RPC_URL")"
  supply="$(cast_uint "$token" 'totalSupply()(uint256)' --rpc-url "$RPC_URL")"
  queued="$(cast_uint "$bridge" 'queuedMintWbtx()(uint256)' --rpc-url "$RPC_URL")"
  pending="$(cast_uint "$bridge" 'pendingRedeemWbtx()(uint256)' --rpc-url "$RPC_URL")"
  cap="$(cast_uint "$bridge" 'windowMintCapSat()(uint64)' --rpc-url "$RPC_URL")"
  minted="$(cast_uint "$bridge" 'windowMintedSat()(uint64)' --rpc-url "$RPC_URL")"
  jq -nc \
    --arg label "$label" \
    --argjson ts "$ts" \
    --argjson reserveAmount "$reserve_amount" \
    --argjson totalSupply "$supply" \
    --argjson queuedMintWbtx "$queued" \
    --argjson pendingRedeemWbtx "$pending" \
    --argjson windowMintCapSat "$cap" \
    --argjson windowMintedSat "$minted" \
    --argjson reserveUpdatedAt "$reserve_updated" \
    --argjson chainHeight "$block" \
    '{type:"state", label:$label, ts:$ts, reserveAmount:$reserveAmount, totalSupply:$totalSupply,
      queuedMintWbtx:$queuedMintWbtx, pendingRedeemWbtx:$pendingRedeemWbtx,
      windowMintCapSat:$windowMintCapSat, windowMintedSat:$windowMintedSat,
      reserveUpdatedAt:$reserveUpdatedAt, chainHeight:$chainHeight, proofCursorHeight:$chainHeight}' >>"$STREAM"
}

append_event() {
  local kind="$1" ts="$2" redeem_id="${3:-}"
  ts="$(json_num "$ts")"
  mkdir -p "$(dirname "$STREAM")"
  if [ -n "$redeem_id" ]; then
    jq -nc --arg kind "$kind" --argjson ts "$ts" --argjson redeemId "$redeem_id" \
      '{type:"event", kind:$kind, ts:$ts, redeemId:$redeemId, requestedAt:$ts}' >>"$STREAM"
  else
    jq -nc --arg kind "$kind" --argjson ts "$ts" '{type:"event", kind:$kind, ts:$ts}' >>"$STREAM"
  fi
}

write_observed_codehashes() {
  local key addr hash tmp
  tmp="$(mktemp)"
  while IFS= read -r key; do
    addr="$(jq -r --arg key "$key" '
      if $key == "EthereumWBTX" then .token
      elif $key == "EthereumWBTXBridge" then .bridge
      elif $key == "BTXOutpointRegistry" then .outpointRegistry
      elif ($key == "ReserveGate" or $key == "ManualReserveGate" or $key == "QuorumReserveGate") then .reserveGate
      elif $key == "EthereumWBTXCommitteeVerifier" then .verifiers.committee
      elif $key == "EthereumWBTXEVXVerifier" then .verifiers.evxLc
      elif $key == "EVXValidatorLightClient" then .lightClient
      else empty end
    ' "$MANIFEST")"
    hash="$(cast codehash "$addr" --rpc-url "$RPC_URL")"
    jq -n --arg k "$key" --arg addr "$addr" --arg hash "$hash" \
      '{key:$k,value:{address:$addr,codehash:$hash}}' >>"$tmp"
  done < <(jq -r '.contractsCodehash | keys[]' "$MANIFEST")
  jq -S -s 'from_entries' "$tmp" >"$OBSERVED"
  rm -f "$tmp"
}

write_rehearsal_manifest() {
  jq -S '
    {
      "$schema": "../../../manifests/canonical-manifest.schema.json",
      chainId: .chainId,
      token: .contracts.EthereumWBTX,
      bridge: .contracts.EthereumWBTXBridge,
      verifiers: {
        committee: .contracts.EthereumWBTXCommitteeVerifier,
        evxLc: .contracts.EthereumWBTXEVXVerifier
      },
      reserveGate: .contracts.ReserveGate,
      outpointRegistry: .contracts.BTXOutpointRegistry,
      lightClient: .contracts.EVXValidatorLightClient,
      deploymentBlock: .deploymentBlock,
      contractsCodehash: .contractsCodehash,
      admin: .admin,
      adminDelay: .adminDelay,
      capPolicy: {
        maxSupply: (.caps.maxSupply | tonumber),
        windowMintCapSat: .caps.windowMintCapSat,
        windowDuration: .caps.windowDuration,
        optimisticThresholdSat: .caps.optimisticThresholdSat,
        guardianDelay: .caps.guardianDelay,
        refundTimeout: .caps.redeemRefundTimeout,
        rotationDelay: .caps.rotationDelay
      },
      reserveKind: .reserveKind,
      productionWired: true,
      doNotIntegrate: true,
      tokenListReady: false
    }
  ' "$ADDRS" >"$MANIFEST"
}

"$SIM_DIR/bin/eth-wbtx-sim" reset
"$SIM_DIR/bin/eth-wbtx-sim" up

actor="$(cast wallet address "$PRIVATE_KEY" | tr '[:upper:]' '[:lower:]')"
reporter1_pk="$(key_for "eth-wbtx-live-reserve-reporter-1")"
reporter2_pk="$(key_for "eth-wbtx-live-reserve-reporter-2")"
reporter1="$(addr_for_key "$reporter1_pk")"
reporter2="$(addr_for_key "$reporter2_pk")"
# X-3 (wBTX two-product reserve reconciliation): QuorumReserveGate.reportReserve
# now requires a custodyCommitment_ arg matching the governance-pinned
# custodyCommitment (else WrongCustodyCommitment / fail-closed isHealthy).
# This smoke rehearsal does not exercise WBTXCustodyCensus itself, so it pins
# and reports a fixed placeholder commitment throughout.
custody_commitment="$(cast keccak "smoke-production-handoff-eth-wrapper-commitment")"

ETH_WBTX_SIM_ADMIN_OWNER="$actor" \
ETH_WBTX_SIM_ADMIN_OUT="$ADMIN_OUT" \
FOUNDRY_CONFIG=foundry.toml \
forge script --root . script/SimulatorAdminExecutor.s.sol:DeploySimulatorAdminExecutor \
  --sig run --rpc-url "$RPC_URL" --private-key "$PRIVATE_KEY" --broadcast >/dev/null

admin="$(jq -r '.address' "$ADMIN_OUT" | tr '[:upper:]' '[:lower:]')"

validators=()
while IFS= read -r validator; do
  validators+=("$validator")
done < <(sorted_placeholder_validators)

signer1="$(addr_for_key "$(key_for "eth-wbtx-live-committee-signer-1")")"
signer2="$(addr_for_key "$(key_for "eth-wbtx-live-committee-signer-2")")"
signer3="$(addr_for_key "$(key_for "eth-wbtx-live-committee-signer-3")")"

ETH_WBTX_MODE=production \
ETH_WBTX_ADMIN="$admin" \
ETH_WBTX_ADMIN_DELAY=172800 \
ETH_WBTX_RESERVE_KIND=quorum \
ETH_WBTX_RESERVE_QUORUM=2 \
ETH_WBTX_RESERVE_DEVIATION_BPS=100 \
ETH_WBTX_INITIAL_RESERVE=1000000000000000000000 \
ETH_WBTX_WINDOW_CAP_SAT=100000000 \
ETH_WBTX_WINDOW_DURATION=86400 \
ETH_WBTX_OPTIMISTIC_THRESHOLD_SAT=100000000 \
ETH_WBTX_GUARDIAN_DELAY=2 \
ETH_WBTX_REFUND_TIMEOUT=30 \
ETH_WBTX_ROTATION_DELAY=172800 \
ETH_WBTX_THRESHOLD=3 \
ETH_WBTX_SIGNER_0="$signer1" \
ETH_WBTX_SIGNER_1="$signer2" \
ETH_WBTX_SIGNER_2="$signer3" \
ETH_WBTX_EVX_VALIDATOR_0="${validators[0]}" \
ETH_WBTX_EVX_VALIDATOR_1="${validators[1]}" \
ETH_WBTX_EVX_VALIDATOR_2="${validators[2]}" \
ETH_WBTX_EVX_VALIDATOR_3="${validators[3]}" \
ETH_WBTX_DEPLOYMENT_OUT="$ADDRS" \
FOUNDRY_CONFIG=foundry.toml \
forge script --root . script/DeployEthereumWBTX.s.sol \
  --sig run --rpc-url "$RPC_URL" --private-key "$PRIVATE_KEY" --broadcast >/dev/null

token="$(jq -r '.contracts.EthereumWBTX' "$ADDRS")"
bridge="$(jq -r '.contracts.EthereumWBTXBridge' "$ADDRS")"
registry="$(jq -r '.contracts.BTXOutpointRegistry' "$ADDRS")"
reserve="$(jq -r '.contracts.ReserveGate' "$ADDRS")"
evx_lc="$(jq -r '.contracts.EVXValidatorLightClient' "$ADDRS")"
evx_verifier="$(jq -r '.contracts.EthereumWBTXEVXVerifier' "$ADDRS")"

ETH_WBTX_TOKEN="$token" \
ETH_WBTX_BRIDGE="$bridge" \
ETH_WBTX_OUTPOINT_REGISTRY="$registry" \
ETH_WBTX_RESERVE_GATE="$reserve" \
ETH_WBTX_EVX_VERIFIER="$evx_verifier" \
ETH_WBTX_ADMIN_EXECUTOR="$admin" \
ETH_WBTX_GUARDIAN="$actor" \
ETH_WBTX_PAUSER="$actor" \
ETH_WBTX_RESERVE_REPORTER_0="$reporter1" \
ETH_WBTX_RESERVE_REPORTER_1="$reporter2" \
ETH_WBTX_CUSTODY_COMMITMENT="$custody_commitment" \
ETH_WBTX_WINDOW_CAP_SAT=100000000 \
ETH_WBTX_WINDOW_DURATION=86400 \
ETH_WBTX_OPTIMISTIC_THRESHOLD_SAT=100000000 \
ETH_WBTX_GUARDIAN_DELAY=2 \
ETH_WBTX_REFUND_TIMEOUT=30 \
ETH_WBTX_ROTATION_DELAY=172800 \
FOUNDRY_CONFIG=foundry.toml \
forge script --root . script/ConfigureEthereumWBTX.s.sol \
  --sig run --rpc-url "$RPC_URL" --private-key "$PRIVATE_KEY" --broadcast >/dev/null

wired_bridge="$(normalize_addr "$(cast call "$token" 'bridge()(address)' --rpc-url "$RPC_URL")")"
if [ "$wired_bridge" != "$(normalize_addr "$bridge")" ]; then
  echo "configure handoff failed: token bridge not wired" >&2
  exit 1
fi

# Fund the independent reserve reporters, then finalize a real quorum round.
cast send "$reporter1" --value 100000000000000000 --rpc-url "$RPC_URL" --private-key "$PRIVATE_KEY" >/dev/null
cast send "$reporter2" --value 100000000000000000 --rpc-url "$RPC_URL" --private-key "$PRIVATE_KEY" >/dev/null
send_json_pk "$reporter1_pk" "$reserve" 'reportReserve(uint64,uint256,bytes32)' 1 1000000000000000000000 "$custody_commitment" >/dev/null
send_json_pk "$reporter2_pk" "$reserve" 'reportReserve(uint64,uint256,bytes32)' 1 1000000000000000000000 "$custody_commitment" >/dev/null

round="$(cast_uint "$reserve" 'lastFinalizedRound()(uint64)' --rpc-url "$RPC_URL")"
if [ "$round" != "1" ]; then
  echo "quorum reserve did not finalize round 1" >&2
  exit 1
fi

append_state "post-quorum-config" "$token" "$bridge" "$reserve"

# Drive the already-existing production EVX_LC proof-producer lane against this
# contract-admin/quorum deployment. It will not redeploy while addresses.json exists.
ETH_WBTX_CHECKPOINT_SIGNER_KEY_0="$(key_for "eth-wbtx-live-evx-validator-1")" \
ETH_WBTX_CHECKPOINT_SIGNER_KEY_1="$(key_for "eth-wbtx-live-evx-validator-2")" \
ETH_WBTX_CHECKPOINT_SIGNER_KEY_2="$(key_for "eth-wbtx-live-evx-validator-3")" \
ETH_WBTX_CHECKPOINT_SIGNER_KEY_3="$(key_for "eth-wbtx-live-evx-validator-4")" \
  "$SIM_DIR/scripts/smoke-production.sh"

append_state "post-production-proof" "$token" "$bridge" "$reserve"

# Live refund path: request -> timeout -> refund over JSON-RPC. Use one sat so
# the refund path is isolated from the larger proof-producer fulfill leg above.
redeem_wbtx=10000000000
destination="0x5220$(printf '22%.0s' $(seq 1 32))"
cast send "$token" 'approve(address,uint256)' "$bridge" "$redeem_wbtx" \
  --rpc-url "$RPC_URL" --private-key "$PRIVATE_KEY" >/dev/null
request_tx="$(send_json "$bridge" 'requestRedeem(uint256,bytes)' "$redeem_wbtx" "$destination")"
redeem_id="$(cast_uint "$bridge" 'redeemNonce()(uint256)' --rpc-url "$RPC_URL")"
request_ts="$(cast receipt "$request_tx" --json --rpc-url "$RPC_URL" | jq -r '.blockTimestamp // empty')"
if [ -z "$request_ts" ] || [ "$request_ts" = "null" ]; then
  request_ts="$(cast block latest --json --rpc-url "$RPC_URL" | jq -r '.timestamp')"
fi
append_event "redeemRequested" "$request_ts" "$redeem_id"
append_state "post-refund-request" "$token" "$bridge" "$reserve"

cast rpc evm_increaseTime 31 --rpc-url "$RPC_URL" >/dev/null
cast rpc evm_mine --rpc-url "$RPC_URL" >/dev/null

pending_before="$(cast_uint "$bridge" 'pendingRedeemWbtx()(uint256)' --rpc-url "$RPC_URL")"
refund_tx="$(send_json "$bridge" 'refundRedeem(uint256)' "$redeem_id")"
pending_after="$(cast_uint "$bridge" 'pendingRedeemWbtx()(uint256)' --rpc-url "$RPC_URL")"
if [ "$pending_after" -ge "$pending_before" ]; then
  echo "refundRedeem did not reduce pendingRedeemWbtx ($pending_before -> $pending_after)" >&2
  exit 1
fi
refund_ts="$(cast receipt "$refund_tx" --json --rpc-url "$RPC_URL" | jq -r '.blockTimestamp // empty')"
if [ -z "$refund_ts" ] || [ "$refund_ts" = "null" ]; then
  refund_ts="$(cast block latest --json --rpc-url "$RPC_URL" | jq -r '.timestamp')"
fi
append_event "redeemRefunded" "$refund_ts" "$redeem_id"
append_state "post-refund" "$token" "$bridge" "$reserve"

write_rehearsal_manifest
write_observed_codehashes
(
  source "$ROOT/tools/ops/lib/manifest-guard.sh"
  ops_guard_manifest "$MANIFEST" "$OBSERVED"
)
"$ROOT/tools/monitor/monitor.sh" "$STREAM" "$ROOT/tools/monitor/monitor.config.json"

echo "ok: production handoff smoke passed"
echo "ok: contract admin executor $admin configured token/bridge/registry"
echo "ok: quorum reserve finalized and gated live EVX_LC mint"
echo "ok: live refund path executed redeemId=$redeem_id"
echo "ok: monitor stream $STREAM, manifest $MANIFEST, and observed codehash $OBSERVED verified"
