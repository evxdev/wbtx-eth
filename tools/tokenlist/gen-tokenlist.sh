#!/usr/bin/env bash
# gen-tokenlist.sh — emit a Uniswap-style token-list JSON from a canonical
# EVX Ethereum wBTX deployment manifest (ETH-WBTX-R9).
#
# REFUSES (nonzero exit, no output file written) unless the canonical manifest
# declares productionWired == true, doNotIntegrate == false, and
# tokenListReady == true. A raw deployment artifact or a manifest that has not
# cleared token-list review must never produce a distributable token list.
#
# Usage:
#   gen-tokenlist.sh <manifest.json> [output.json]
#
# If <output.json> is omitted, the token list is written to stdout.
#
# See ./README.md for the schema this consumes and the list format produced.
set -euo pipefail

usage() {
  echo "usage: $(basename "$0") <manifest.json> [output.json]" >&2
  exit 2
}

if [[ $# -lt 1 || $# -gt 2 ]]; then
  usage
fi

MANIFEST="$1"
OUT="${2:-}"

if ! command -v jq >/dev/null 2>&1; then
  echo "gen-tokenlist: refuse: jq is required but not found on PATH" >&2
  exit 1
fi

if [[ ! -f "$MANIFEST" ]]; then
  echo "gen-tokenlist: refuse: manifest not found: $MANIFEST" >&2
  exit 1
fi

if ! jq empty "$MANIFEST" >/dev/null 2>&1; then
  echo "gen-tokenlist: refuse: manifest is not valid JSON: $MANIFEST" >&2
  exit 1
fi

if jq -e '((has("contracts") or has("caps") or has("status")) and ((has("token")|not) or (has("bridge")|not) or (has("capPolicy")|not)))' "$MANIFEST" >/dev/null; then
  echo "gen-tokenlist: refuse: deployment artifact is not a canonical manifest ($MANIFEST)" >&2
  exit 1
fi

# NOTE: jq's `//` alternative operator treats `false` as falsy (same as
# `null`), so `.field // <default>` silently overwrites an EXPLICIT `false`
# with <default>. Use explicit null-checks instead so real false values are
# honored as-is.
PRODUCTION_WIRED="$(jq -r 'if .productionWired == null then false else .productionWired end' "$MANIFEST")"
DO_NOT_INTEGRATE="$(jq -r 'if .doNotIntegrate == null then true else .doNotIntegrate end' "$MANIFEST")"
TOKEN_LIST_READY="$(jq -r 'if .tokenListReady == null then false else .tokenListReady end' "$MANIFEST")"

if [[ "$PRODUCTION_WIRED" != "true" ]]; then
  echo "gen-tokenlist: refuse: manifest.productionWired is not true ($MANIFEST)" >&2
  exit 1
fi

if [[ "$DO_NOT_INTEGRATE" == "true" ]]; then
  echo "gen-tokenlist: refuse: manifest.doNotIntegrate is true ($MANIFEST)" >&2
  exit 1
fi

if [[ "$TOKEN_LIST_READY" != "true" ]]; then
  echo "gen-tokenlist: refuse: manifest.tokenListReady is not true ($MANIFEST)" >&2
  exit 1
fi

CHAIN_ID="$(jq -r '.chainId' "$MANIFEST")"
TOKEN_ADDR="$(jq -r '.token' "$MANIFEST")"

if [[ -z "$CHAIN_ID" || "$CHAIN_ID" == "null" ]]; then
  echo "gen-tokenlist: refuse: manifest.chainId missing" >&2
  exit 1
fi
if [[ -z "$TOKEN_ADDR" || "$TOKEN_ADDR" == "null" ]]; then
  echo "gen-tokenlist: refuse: manifest.token missing" >&2
  exit 1
fi

TIMESTAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
INTEGRATOR_NOTE="1 sat = 1e10 wei (EthereumWBTX is 18-decimal, BTX is 8-decimal satoshis); issuance pause (EthereumWBTX.pauseIssuance) does not freeze existing transfers, it only blocks new bridge mints."

TOKENLIST_JSON="$(jq -n \
  --arg name "EVX wBTX" \
  --arg timestamp "$TIMESTAMP" \
  --arg note "$INTEGRATOR_NOTE" \
  --argjson chainId "$CHAIN_ID" \
  --arg address "$TOKEN_ADDR" \
  '{
    name: $name,
    timestamp: $timestamp,
    version: { major: 1, minor: 0, patch: 0 },
    tags: {},
    logoURI: "",
    keywords: ["wbtx", "wrapped-btx", "evx", "bridge"],
    tokens: [
      {
        chainId: $chainId,
        address: $address,
        name: "Ethereum-Wrapped BTX",
        symbol: "eWBTX",
        decimals: 18,
        logoURI: "",
        extensions: {
          integratorNote: $note
        }
      }
    ]
  }'
)"

if [[ -n "$OUT" ]]; then
  printf '%s\n' "$TOKENLIST_JSON" >"$OUT"
  echo "gen-tokenlist: wrote $OUT" >&2
else
  printf '%s\n' "$TOKENLIST_JSON"
fi
