#!/usr/bin/env bash
# monitor_test.sh — offline fixture test for monitor.sh (ETH-WBTX-R8).
#
# Proves both directions for every alert rule:
#   - the clean sample triggers NO alerts (no false positives), and
#   - each dedicated trigger-*.jsonl sample fires EXACTLY its own alert type
#     and no other alert type (isolation, not just "something fired").
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MONITOR="$SCRIPT_DIR/monitor.sh"
CONFIG="$SCRIPT_DIR/monitor.config.json"
SAMPLES="$SCRIPT_DIR/samples"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

fail=0
pass=0

run_monitor() {
  local stream="$1"
  set +e
  OUT="$("$MONITOR" "$stream" "$CONFIG" 2>/dev/null)"
  CODE=$?
  set -e
}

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

# --- clean sample: zero alerts, exit 0 ---
run_monitor "$SAMPLES/clean.jsonl"
check "clean.jsonl triggers no alerts" [ -z "$OUT" ]
check "clean.jsonl exits 0" [ "$CODE" -eq 0 ]

# --- stream health: empty input and event-only input are alerts, not clean passes ---
EMPTY_STREAM="$TMP_DIR/empty.jsonl"
NO_STATE_STREAM="$TMP_DIR/no-state.jsonl"
: >"$EMPTY_STREAM"
printf '%s\n' '{"type":"event","ts":1000,"kind":"mintAttempt","sourceTxid":"0xabc","vout":0}' >"$NO_STATE_STREAM"

run_monitor "$EMPTY_STREAM"
alert_types="$(echo "$OUT" | awk '{print $2}' | sort -u | tr '\n' ',' | sed 's/,$//')"
check "empty stream fires (exit nonzero)" [ "$CODE" -ne 0 ]
check "empty stream fires STREAM_EMPTY" bash -c "echo \"\$1\" | grep -q \"^ALERT STREAM_EMPTY \"" _ "$OUT"
check "empty stream fires ONLY STREAM_EMPTY (got: $alert_types)" [ "$alert_types" = "STREAM_EMPTY" ]

run_monitor "$NO_STATE_STREAM"
alert_types="$(echo "$OUT" | awk '{print $2}' | sort -u | tr '\n' ',' | sed 's/,$//')"
check "event-only stream fires (exit nonzero)" [ "$CODE" -ne 0 ]
check "event-only stream fires STATE_STREAM_MISSING" bash -c "echo \"\$1\" | grep -q \"^ALERT STATE_STREAM_MISSING \"" _ "$OUT"
check "event-only stream fires ONLY STATE_STREAM_MISSING (got: $alert_types)" [ "$alert_types" = "STATE_STREAM_MISSING" ]

# --- each trigger sample fires exactly its own alert type ---
while IFS=: read -r file expected; do
  run_monitor "$SAMPLES/$file"

  alert_types="$(echo "$OUT" | awk '{print $2}' | sort -u | tr '\n' ',' | sed 's/,$//')"

  check "$file fires (exit nonzero)" [ "$CODE" -ne 0 ]
  check "$file fires $expected" bash -c "echo \"\$1\" | grep -q \"^ALERT $expected \"" _ "$OUT"
  check "$file fires ONLY $expected (got: $alert_types)" [ "$alert_types" = "$expected" ]
done <<'CASES'
trigger-reserve-drift.jsonl:RESERVE_DRIFT
trigger-queued-mint-growth.jsonl:QUEUED_MINT_GROWTH
trigger-pending-redeem-growth.jsonl:PENDING_REDEEM_GROWTH
trigger-window-utilization.jsonl:WINDOW_UTILIZATION_HIGH
trigger-stale-reserve.jsonl:STALE_RESERVE_FEED
trigger-stale-proof-cursor.jsonl:STALE_PROOF_CURSOR
trigger-duplicate-source.jsonl:DUPLICATE_SOURCE_OBJECT
trigger-rotation-event.jsonl:TRUST_ROOT_EVENT
trigger-long-lived-redemption.jsonl:LONG_LIVED_REDEMPTION
CASES

# --- every trust-root event kind is surfaced as TRUST_ROOT_EVENT ---
make_trust_stream() {
  local kind="$1"
  local stream="$TMP_DIR/trust-$kind.jsonl"
  printf '%s\n' \
    '{"type":"state","ts":1000,"totalSupply":10000,"reserveAmount":10500,"reserveUpdatedAt":950,"queuedMintWbtx":100,"pendingRedeemWbtx":100,"windowMintedSat":1000000,"windowMintCapSat":100000000,"proofCursorHeight":100000,"chainHeight":100010}' \
    "{\"type\":\"event\",\"ts\":1500,\"kind\":\"$kind\"}" \
    '{"type":"state","ts":2000,"totalSupply":10050,"reserveAmount":10600,"reserveUpdatedAt":1950,"queuedMintWbtx":110,"pendingRedeemWbtx":105,"windowMintedSat":1000000,"windowMintCapSat":100000000,"proofCursorHeight":100010,"chainHeight":100015}' \
    >"$stream"
  printf '%s\n' "$stream"
}

for kind in \
  VerifierRotated \
  ReserveGateRotated \
  DefaultAdminTransferComplete \
  RotationStaged \
  RotationVetoed \
  ValidatorsRotated \
  Halted \
  RoundDiverged \
  SignersRotated
do
  trust_stream="$(make_trust_stream "$kind")"
  run_monitor "$trust_stream"
  alert_types="$(echo "$OUT" | awk '{print $2}' | sort -u | tr '\n' ',' | sed 's/,$//')"

  check "$kind fires (exit nonzero)" [ "$CODE" -ne 0 ]
  check "$kind fires TRUST_ROOT_EVENT" bash -c "echo \"\$1\" | grep -q \"^ALERT TRUST_ROOT_EVENT \"" _ "$OUT"
  check "$kind fires ONLY TRUST_ROOT_EVENT (got: $alert_types)" [ "$alert_types" = "TRUST_ROOT_EVENT" ]
done

echo "----"
echo "monitor_test: $pass passed, $fail failed"
if [[ "$fail" -ne 0 ]]; then
  exit 1
fi
