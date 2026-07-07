#!/usr/bin/env bash
# gen-tokenlist_test.sh — offline fixture test for gen-tokenlist.sh (ETH-WBTX-R9).
#
# Proves:
#   1. a fully-wired manifest succeeds and emits the expected token-list shape
#      (the trigger / positive case);
#   2. productionWired=false refuses (no false positive);
#   3. doNotIntegrate=true refuses even when productionWired=true;
#   4. tokenListReady=false refuses even when productionWired=true and
#      doNotIntegrate=false;
#   5. raw deployment artifacts refuse because they are not canonical manifests;
#   6. the checked-in example-mainnet manifest refuses (it is explicitly
#      marked doNotIntegrate:true / productionWired:false).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GEN="$SCRIPT_DIR/gen-tokenlist.sh"
SAMPLES="$SCRIPT_DIR/samples"
MANIFESTS_DIR="$SCRIPT_DIR/../../manifests"

fail=0
pass=0

expect_success() {
  local desc="$1" manifest="$2"
  local out
  if out="$("$GEN" "$manifest" 2>&1)"; then
    if echo "$out" | jq -e '.tokens[0].decimals == 18 and .tokens[0].symbol == "eWBTX"' >/dev/null 2>&1; then
      echo "PASS: $desc"
      pass=$((pass + 1))
    else
      echo "FAIL: $desc (succeeded but output shape is wrong): $out"
      fail=$((fail + 1))
    fi
  else
    echo "FAIL: $desc (expected success, got refusal): $out"
    fail=$((fail + 1))
  fi
}

expect_refuse() {
  local desc="$1" manifest="$2"
  local out
  if out="$("$GEN" "$manifest" 2>&1)"; then
    echo "FAIL: $desc (expected refusal, but it succeeded): $out"
    fail=$((fail + 1))
  else
    echo "PASS: $desc (refused as expected)"
    pass=$((pass + 1))
  fi
}

expect_success "production-wired manifest emits a token list" "$SAMPLES/production-ready.manifest.json"
expect_refuse "productionWired=false refuses" "$SAMPLES/not-wired.manifest.json"
expect_refuse "doNotIntegrate=true refuses even when productionWired=true" "$SAMPLES/do-not-integrate.manifest.json"
expect_refuse "tokenListReady=false refuses even when otherwise production-ready" "$SAMPLES/not-tokenlist-ready.manifest.json"
expect_refuse "raw deployment artifact refuses" "$SAMPLES/deployment-artifact.json"
expect_refuse "checked-in example-mainnet manifest refuses" "$MANIFESTS_DIR/example-mainnet.manifest.json"
expect_refuse "missing manifest file refuses" "$SAMPLES/does-not-exist.manifest.json"

echo "----"
echo "gen-tokenlist_test: $pass passed, $fail failed"
if [[ "$fail" -ne 0 ]]; then
  exit 1
fi
