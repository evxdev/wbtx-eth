#!/usr/bin/env bash
# manifest-guard.sh — shared safety guard sourced by every tools/ops/*.sh
# runbook script (ETH-WBTX-R8).
#
# Every runbook script that can send a transaction MUST call
# `ops_guard_manifest <manifest.json> <observed-state.json>` before doing
# anything else. It REFUSES (returns nonzero, prints to stderr, callers must
# `exit` on failure) unless:
#
#   1. the manifest's declared chainId is one of the chain ids this tooling
#      recognizes (OPS_KNOWN_CHAIN_IDS below) — this stops a runbook from
#      being pointed at a manifest for a chain nobody has vetted this
#      tooling against;
#   2. an "observed state" file is supplied and, for every contract name in
#      the manifest's contractsCodehash map, the observed address matches the
#      manifest address for that contract and its live codehash matches the
#      manifest fingerprint.
#
# Observed state: in production this file is produced by shelling out to
# `cast codehash <address> --rpc-url <RPC_URL>` for every address named in
# the manifest and writing
# `{"<ContractName>":{"address":"0x<manifest-address>","codehash":"0x..."}}`;
# that network round-trip is deliberately NOT baked into this guard so the
# guard itself stays a pure, offline-testable function of two JSON files. See
# ../README (docs/runbooks) for the live wiring.
set -euo pipefail

# Chain ids this tooling has been reviewed against. Add a chain here only
# after the corresponding manifest schema + readiness gate have been
# exercised for it.
OPS_KNOWN_CHAIN_IDS=(1 11155111 31337)

ops_die() {
  echo "ops-guard: refuse: $*" >&2
  return 1
}

ops_require_jq() {
  if ! command -v jq >/dev/null 2>&1; then
    ops_die "jq is required but not found on PATH"
    return 1
  fi
}

ops_chain_known() {
  local chain_id="$1" known
  for known in "${OPS_KNOWN_CHAIN_IDS[@]}"; do
    if [[ "$known" == "$chain_id" ]]; then
      return 0
    fi
  done
  return 1
}

# ops_guard_manifest <manifest.json> <observed-state.json>
#
# Prints a one-line confirmation to stderr and returns 0 on success; prints
# a "refuse: ..." reason to stderr and returns nonzero on any failure. Never
# exits the shell itself so callers can decide how to fail (tests rely on
# this to check the return code without killing the test runner).
ops_guard_manifest() {
  local manifest="$1" observed="$2"

  ops_require_jq || return 1

  if [[ ! -f "$manifest" ]]; then
    ops_die "manifest not found: $manifest"
    return 1
  fi
  if ! jq empty "$manifest" >/dev/null 2>&1; then
    ops_die "manifest is not valid JSON: $manifest"
    return 1
  fi

  local chain_id
  chain_id="$(jq -r '.chainId // empty' "$manifest")"
  if [[ -z "$chain_id" ]]; then
    ops_die "manifest missing chainId: $manifest"
    return 1
  fi
  if ! ops_chain_known "$chain_id"; then
    ops_die "unknown chainId $chain_id in manifest $manifest (known: ${OPS_KNOWN_CHAIN_IDS[*]})"
    return 1
  fi

  if jq -e '((has("contracts") or has("caps") or has("status")) and ((has("token")|not) or (has("bridge")|not) or (has("capPolicy")|not)))' "$manifest" >/dev/null; then
    ops_die "deployment artifact is not a canonical manifest: $manifest (convert/review into manifests/*.manifest.json before running ops)"
    return 1
  fi

  local codehash_count
  codehash_count="$(jq -r '.contractsCodehash // {} | length' "$manifest")"
  if [[ "$codehash_count" -eq 0 ]]; then
    ops_die "manifest has no contractsCodehash entries to verify: $manifest"
    return 1
  fi

  if [[ -z "$observed" ]]; then
    ops_die "no observed-state file supplied; refusing to operate without a live codehash check"
    return 1
  fi
  if [[ ! -f "$observed" ]]; then
    ops_die "observed-state file not found: $observed"
    return 1
  fi
  if ! jq empty "$observed" >/dev/null 2>&1; then
    ops_die "observed-state file is not valid JSON: $observed"
    return 1
  fi

  local mismatches
  mismatches="$(jq -r -n --slurpfile manifest "$manifest" --slurpfile observed "$observed" '
    def lower: if type == "string" then ascii_downcase else . end;
    def address_for($m; $name):
      if $name == "EthereumWBTX" then $m.token
      elif $name == "EthereumWBTXBridge" then $m.bridge
      elif $name == "BTXOutpointRegistry" then $m.outpointRegistry
      elif ($name == "ReserveGate" or $name == "ManualReserveGate" or $name == "QuorumReserveGate") then $m.reserveGate
      elif $name == "EthereumWBTXCommitteeVerifier" then $m.verifiers.committee
      elif $name == "EthereumWBTXEVXVerifier" then $m.verifiers.evxLc
      elif $name == "EVXValidatorLightClient" then $m.lightClient
      elif $name == "WBTXSettlement" then $m.settlement.contract
      else null end;

    ($manifest[0]) as $m
    | ($m.contractsCodehash // {}) as $expected
    | ($observed[0] // {}) as $obs
    | [
        $expected
        | to_entries[]
        | .key as $name
        | .value as $expectedCodehash
        | (address_for($m; $name)) as $expectedAddress
        | ($obs[$name] // null) as $entry
        | if ($expectedAddress == null or $expectedAddress == "") then
            "\($name): no manifest address to bind"
          elif (($entry | type) != "object") then
            "\($name): observed entry must be {address,codehash}"
          elif ((($entry.address // "") | lower) != ($expectedAddress | lower)) then
            "\($name): address \($entry.address // "<missing>") != \($expectedAddress)"
          elif (((($entry.codehash // $entry.codeHash) // "") | lower) != ($expectedCodehash | lower)) then
            "\($name): codehash \((($entry.codehash // $entry.codeHash) // "<missing>")) != \($expectedCodehash)"
          else empty end
      ]
    | join("; ")
  ')"

  if [[ -n "$mismatches" ]]; then
    ops_die "observed state mismatch for: $mismatches (manifest=$manifest, observed=$observed)"
    return 1
  fi

  echo "ops-guard: verified manifest for chainId=$chain_id ($codehash_count address-bound codehash(es) matched)" >&2
  return 0
}
