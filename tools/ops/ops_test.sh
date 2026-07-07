#!/usr/bin/env bash
# ops_test.sh — offline fixture test for tools/ops/*.sh (ETH-WBTX-R8).
#
# Proves the manifest-guard is actually wired at the top of every runbook
# script (not just present in lib/manifest-guard.sh):
#   - each script REFUSES against an unknown chainId manifest;
#   - each script REFUSES against a manifest whose contractsCodehash
#     doesn't match the observed on-chain state;
#   - each script REFUSES when observed codehashes are attached to the
#     right names but the wrong manifest addresses;
#   - each script REFUSES raw deployment artifacts that have not been
#     converted/reviewed into canonical manifests;
#   - each script PROCEEDS (dry-run) when both checks pass, proving the
#     guard doesn't just fail everything.
# Also proves the resume-after-reconciliation-specific reserve-short guard.
#
# All scripts run in default dry-run mode (EXECUTE is left unset), so this
# never touches a network and needs no `cast`/RPC.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SAMPLES="$SCRIPT_DIR/samples"

fail=0
pass=0

check() {
  local desc="$1"
  shift
  if "$@"; then
    echo "PASS: $desc"
    pass=$((pass + 1))
  else
    echo "FAIL: $desc"
    fail=$((fail + 1))
  fi
}

run_refuses() {
  local script="$1"
  shift
  local out
  set +e
  out="$("$SCRIPT_DIR/$script" "$@" 2>&1)"
  local code=$?
  set -e
  [[ "$code" -ne 0 ]] && echo "$out" | grep -q "refuse:"
}

run_succeeds_dryrun() {
  local script="$1"
  shift
  local out
  set +e
  out="$("$SCRIPT_DIR/$script" "$@" 2>&1)"
  local code=$?
  set -e
  [[ "$code" -eq 0 ]] && echo "$out" | grep -q "\[dry-run\]"
}

# --- scripts that take (manifest, observed) as their first two args ---
SIMPLE_SCRIPTS=(pause-mint.sh pause-redeem-requests.sh)

for script in "${SIMPLE_SCRIPTS[@]}"; do
  check "$script refuses unknown chainId" \
    run_refuses "$script" "$SAMPLES/manifest-unknown-chain.json" "$SAMPLES/observed-match.json"
  check "$script refuses codehash mismatch" \
    run_refuses "$script" "$SAMPLES/manifest.json" "$SAMPLES/observed-mismatch.json"
  check "$script refuses address-bound codehash mismatch" \
    run_refuses "$script" "$SAMPLES/manifest.json" "$SAMPLES/observed-address-mismatch.json"
  check "$script refuses raw deployment artifact" \
    run_refuses "$script" "$SAMPLES/deployment-artifact.json" "$SAMPLES/observed-match.json"
  check "$script refuses missing observed-state file" \
    run_refuses "$script" "$SAMPLES/manifest.json" "$SAMPLES/does-not-exist.json"
  check "$script proceeds (dry-run) on a matching manifest" \
    run_succeeds_dryrun "$script" "$SAMPLES/manifest.json" "$SAMPLES/observed-match.json"
done

# --- cancel-queued-mint.sh takes 4 extra positional args ---
check "cancel-queued-mint.sh refuses unknown chainId" \
  run_refuses cancel-queued-mint.sh "$SAMPLES/manifest-unknown-chain.json" "$SAMPLES/observed-match.json" 1001 0xdead 0 0xbeef
check "cancel-queued-mint.sh refuses codehash mismatch" \
  run_refuses cancel-queued-mint.sh "$SAMPLES/manifest.json" "$SAMPLES/observed-mismatch.json" 1001 0xdead 0 0xbeef
check "cancel-queued-mint.sh refuses address-bound codehash mismatch" \
  run_refuses cancel-queued-mint.sh "$SAMPLES/manifest.json" "$SAMPLES/observed-address-mismatch.json" 1001 0xdead 0 0xbeef
check "cancel-queued-mint.sh refuses raw deployment artifact" \
  run_refuses cancel-queued-mint.sh "$SAMPLES/deployment-artifact.json" "$SAMPLES/observed-match.json" 1001 0xdead 0 0xbeef
check "cancel-queued-mint.sh proceeds (dry-run) on a matching manifest" \
  run_succeeds_dryrun cancel-queued-mint.sh "$SAMPLES/manifest.json" "$SAMPLES/observed-match.json" 1001 0xdead 0 0xbeef

# --- preserve-fulfill-refund.sh (refund sub-mode) ---
check "preserve-fulfill-refund.sh refuses unknown chainId" \
  run_refuses preserve-fulfill-refund.sh "$SAMPLES/manifest-unknown-chain.json" "$SAMPLES/observed-match.json" refund 7
check "preserve-fulfill-refund.sh refuses codehash mismatch" \
  run_refuses preserve-fulfill-refund.sh "$SAMPLES/manifest.json" "$SAMPLES/observed-mismatch.json" refund 7
check "preserve-fulfill-refund.sh refuses address-bound codehash mismatch" \
  run_refuses preserve-fulfill-refund.sh "$SAMPLES/manifest.json" "$SAMPLES/observed-address-mismatch.json" refund 7
check "preserve-fulfill-refund.sh refuses raw deployment artifact" \
  run_refuses preserve-fulfill-refund.sh "$SAMPLES/deployment-artifact.json" "$SAMPLES/observed-match.json" refund 7
check "preserve-fulfill-refund.sh proceeds (dry-run) refund on a matching manifest" \
  run_succeeds_dryrun preserve-fulfill-refund.sh "$SAMPLES/manifest.json" "$SAMPLES/observed-match.json" refund 7
check "preserve-fulfill-refund.sh proceeds (dry-run) fulfill on a matching manifest" \
  run_succeeds_dryrun preserve-fulfill-refund.sh "$SAMPLES/manifest.json" "$SAMPLES/observed-match.json" fulfill 7 0xbeef 0 99999 0xproofmode 0xproofhex

# --- resume-after-reconciliation.sh: guard + reserve-short refusal ---
check "resume-after-reconciliation.sh refuses unknown chainId" \
  run_refuses resume-after-reconciliation.sh "$SAMPLES/manifest-unknown-chain.json" "$SAMPLES/observed-match.json" "$SAMPLES/reconciliation-ok.json"
check "resume-after-reconciliation.sh refuses codehash mismatch" \
  run_refuses resume-after-reconciliation.sh "$SAMPLES/manifest.json" "$SAMPLES/observed-mismatch.json" "$SAMPLES/reconciliation-ok.json"
check "resume-after-reconciliation.sh refuses address-bound codehash mismatch" \
  run_refuses resume-after-reconciliation.sh "$SAMPLES/manifest.json" "$SAMPLES/observed-address-mismatch.json" "$SAMPLES/reconciliation-ok.json"
check "resume-after-reconciliation.sh refuses raw deployment artifact" \
  run_refuses resume-after-reconciliation.sh "$SAMPLES/deployment-artifact.json" "$SAMPLES/observed-match.json" "$SAMPLES/reconciliation-ok.json"
check "resume-after-reconciliation.sh refuses a still-short reserve even with a matching manifest" \
  run_refuses resume-after-reconciliation.sh "$SAMPLES/manifest.json" "$SAMPLES/observed-match.json" "$SAMPLES/reconciliation-short.json"
check "resume-after-reconciliation.sh proceeds (dry-run) once reconciled" \
  run_succeeds_dryrun resume-after-reconciliation.sh "$SAMPLES/manifest.json" "$SAMPLES/observed-match.json" "$SAMPLES/reconciliation-ok.json"

echo "----"
echo "ops_test: $pass passed, $fail failed"
if [[ "$fail" -ne 0 ]]; then
  exit 1
fi
