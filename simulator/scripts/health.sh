#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SIM_DIR="$ROOT/simulator"
ENGINE="${ETHWBTX_ENGINE:-anvil}"
RPC_URL="${ETHWBTX_RPC_URL:-http://127.0.0.1:21645}"
ADDRS="$SIM_DIR/.out/$ENGINE/addresses.json"

rpc() {
  curl -fsS -H 'content-type: application/json' --data "$1" "$RPC_URL"
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || { echo "missing command: $1" >&2; exit 2; }
}

require_cmd jq
require_cmd cast

chain_id_hex="$(rpc '{"jsonrpc":"2.0","id":1,"method":"eth_chainId","params":[]}' | jq -r .result)"
chain_id_dec="$((chain_id_hex))"
client="$(rpc '{"jsonrpc":"2.0","id":1,"method":"web3_clientVersion","params":[]}' | jq -r .result)"
block_a="$(rpc '{"jsonrpc":"2.0","id":1,"method":"eth_blockNumber","params":[]}' | jq -r .result)"
sleep 2
block_b="$(rpc '{"jsonrpc":"2.0","id":1,"method":"eth_blockNumber","params":[]}' | jq -r .result)"

case "$ENGINE" in
  anvil) echo "$client" | grep -qi anvil ;;
  geth) echo "$client" | grep -qi geth ;;
esac

if [ "$block_a" = "$block_b" ]; then
  echo "warning: block number did not advance over 2s ($block_a)"
fi

test -f "$ADDRS" || { echo "missing deployment output: $ADDRS" >&2; exit 1; }

artifact_chain_id="$(jq -r '.chainId' "$ADDRS")"
if [ "$artifact_chain_id" != "$chain_id_dec" ]; then
  echo "deployment chainId $artifact_chain_id does not match RPC chainId $chain_id_dec" >&2
  exit 1
fi

token="$(jq -r '.contracts.EthereumWBTX' "$ADDRS")"
bridge="$(jq -r '.contracts.EthereumWBTXBridge' "$ADDRS")"
registry="$(jq -r '.contracts.BTXOutpointRegistry' "$ADDRS")"
reserve="$(jq -r '.contracts.ManualReserveGate' "$ADDRS")"
verifier="$(jq -r '.contracts.EthereumWBTXCommitteeVerifier' "$ADDRS")"

for name in token bridge registry reserve verifier; do
  addr="${!name}"
  code="$(cast code "$addr" --rpc-url "$RPC_URL")"
  if [ "$code" = "0x" ]; then
    echo "$name has no code at $addr" >&2
    exit 1
  fi
done

strip_quotes() {
  sed -e 's/^"//' -e 's/"$//'
}

name="$(cast call "$token" 'name()(string)' --rpc-url "$RPC_URL" | strip_quotes)"
symbol="$(cast call "$token" 'symbol()(string)' --rpc-url "$RPC_URL" | strip_quotes)"
decimals="$(cast call "$token" 'decimals()(uint8)' --rpc-url "$RPC_URL")"
bridge_token="$(cast call "$bridge" 'token()(address)' --rpc-url "$RPC_URL")"
token_bridge="$(cast call "$token" 'bridge()(address)' --rpc-url "$RPC_URL")"

test "$name" = "Ethereum-Wrapped BTX"
test "$symbol" = "eWBTX"
test "$decimals" = "18"
test "$(echo "$bridge_token" | tr '[:upper:]' '[:lower:]')" = "$(echo "$token" | tr '[:upper:]' '[:lower:]')"
test "$(echo "$token_bridge" | tr '[:upper:]' '[:lower:]')" = "$(echo "$bridge" | tr '[:upper:]' '[:lower:]')"

# Production gate (R12): a COMMITTEE_V1-only deployment is a phase-1
# few-key-custody bridge (see EthereumWBTXCommitteeVerifier / the readiness
# script's `committee threshold too low` check) — acceptable for dev/pilot,
# but ETH_WBTX_PRODUCTION=true asserts the phase-2 EVX validator-set light
# client (EVX_LC_V1) is actually wired, not just deployed. Read the two
# per-mode verifier slots straight off the bridge (the same
# bridge.verifiers(bytes32) mapping ValidateEthereumWBTXReadiness.s.sol
# reads) rather than trusting the deployment artifact, which can drift from
# on-chain state after a `setVerifier` rotation.
if [ "${ETH_WBTX_PRODUCTION:-false}" = "true" ]; then
  committee_mode="$(cast keccak "COMMITTEE_V1")"
  evx_lc_mode="$(cast keccak "EVX_LC_V1")"
  committee_verifier="$(cast call "$bridge" 'verifiers(bytes32)(address)' "$committee_mode" --rpc-url "$RPC_URL")"
  evx_lc_verifier="$(cast call "$bridge" 'verifiers(bytes32)(address)' "$evx_lc_mode" --rpc-url "$RPC_URL")"
  zero_addr="0x0000000000000000000000000000000000000000"
  if [ "$(echo "$evx_lc_verifier" | tr '[:upper:]' '[:lower:]')" = "$zero_addr" ]; then
    echo "production requires EVX_LC verifier: EVX_LC_V1 mode is unwired on bridge $bridge (committee=$committee_verifier evxLc=$evx_lc_verifier)" >&2
    exit 1
  fi
  echo "ok: production gate satisfied (evxLcVerifier=$evx_lc_verifier committeeVerifier=$committee_verifier)"
fi

echo "ok: engine=$ENGINE chainId=$chain_id_hex client=$client token=$token bridge=$bridge"
