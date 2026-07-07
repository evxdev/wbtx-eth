#!/usr/bin/env bash
# monitor.sh — offline-consumable alerting pass over a sampled EVX Ethereum
# wBTX event/state stream (ETH-WBTX-R8).
#
# Reads a JSON-Lines stream (one JSON object per line, each either
# {"type":"state", ...} or {"type":"event", "kind":..., ...} — see
# samples/*.jsonl and README.md for the exact shape) plus a threshold config
# file, and emits one line per triggered alert:
#
#   ALERT <TYPE> <severity> <compact-json-detail>
#
# Checks implemented (see monitor.config.json for the threshold each reads):
#   STREAM_EMPTY             no JSON-Lines entries were supplied
#   STATE_STREAM_MISSING     entries exist but no state snapshots were supplied
#   RESERVE_DRIFT            totalSupply vs reserve feed drift (bps)
#   QUEUED_MINT_GROWTH       queuedMintWbtx growth across the stream
#   PENDING_REDEEM_GROWTH    pendingRedeemWbtx growth across the stream
#   WINDOW_UTILIZATION_HIGH  per-window mint utilization
#   STALE_RESERVE_FEED       reserve feed age vs max staleness
#   STALE_PROOF_CURSOR       proof-producer cursor lag vs chain height
#   DUPLICATE_SOURCE_OBJECT  duplicate (sourceTxid,vout) mint attempts
#   TRUST_ROOT_EVENT         verifier/reserve/admin/validator trust-root events
#   LONG_LIVED_REDEMPTION    an open redeem request older than the max age
#
# Exit code: 0 if no alerts fired, 1 if at least one alert fired, 2 on usage
# or input error.
#
# Usage:
#   monitor.sh <stream.jsonl> [config.json]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  echo "usage: $(basename "$0") <stream.jsonl> [config.json]" >&2
  exit 2
}

if [[ $# -lt 1 || $# -gt 2 ]]; then
  usage
fi

STREAM="$1"
CONFIG="${2:-$SCRIPT_DIR/monitor.config.json}"

if ! command -v jq >/dev/null 2>&1; then
  echo "monitor: error: jq is required but not found on PATH" >&2
  exit 2
fi

if [[ ! -f "$STREAM" ]]; then
  echo "monitor: error: stream file not found: $STREAM" >&2
  exit 2
fi

if [[ ! -f "$CONFIG" ]]; then
  echo "monitor: error: config file not found: $CONFIG" >&2
  exit 2
fi

if ! jq empty "$CONFIG" >/dev/null 2>&1; then
  echo "monitor: error: config is not valid JSON: $CONFIG" >&2
  exit 2
fi

ALL_JSON="$(jq -c -s '.' "$STREAM" 2>/dev/null)" || {
  echo "monitor: error: stream is not valid JSON-Lines: $STREAM" >&2
  exit 2
}

read -r -d '' JQ_PROGRAM <<'EOF' || true
def states: [$all[] | select(.type=="state")];
def events: [$all[] | select(.type=="event")];
def trustRootKind:
  . == "VerifierRotated"
  or . == "ReserveGateRotated"
  or . == "DefaultAdminTransferComplete"
  or . == "RotationStaged"
  or . == "RotationVetoed"
  or . == "ValidatorsRotated"
  or . == "Halted"
  or . == "RoundDiverged"
  or . == "SignersRotated";

($all | length) as $entryCount
| (([$all[].ts] | max) // 0) as $now
| states as $states
| events as $events
| (if ($states|length)==0 then {} else $states[-1] end) as $lastState
| (if ($states|length)==0 then {} else $states[0] end) as $firstState

| (($lastState.reserveAmount // 0)) as $reserve
| (($lastState.totalSupply // 0)) as $supply
| (if $reserve==0 then (if $supply>0 then ($cfg.reserveDriftBps + 1) else 0 end)
   else (($supply - $reserve) * 10000 / $reserve) end) as $driftBps

| (($lastState.queuedMintWbtx // 0) - ($firstState.queuedMintWbtx // 0)) as $queuedGrowth
| (($lastState.pendingRedeemWbtx // 0) - ($firstState.pendingRedeemWbtx // 0)) as $redeemGrowth

| (($lastState.windowMintCapSat // 0)) as $cap
| (($lastState.windowMintedSat // 0)) as $used
| (if $cap==0 then 0 else ($used * 100 / $cap) end) as $utilPct

| (($lastState.reserveUpdatedAt // 0)) as $reserveUpdatedAt
| ($now - $reserveUpdatedAt) as $reserveAge

| ((($lastState.chainHeight // 0)) - (($lastState.proofCursorHeight // 0))) as $cursorLag

| ([$events[] | select(.kind=="mintAttempt")
    | ((.sourceTxid // "") + ":" + ((.vout // 0) | tostring))]
   | group_by(.) | map(select(length > 1) | .[0])) as $dupKeys

| ([$events[] | select((.kind // "") | trustRootKind)]) as $trustRootEvents

| ([$events[] | select(.kind=="redeemFulfilled" or .kind=="redeemRefunded") | .redeemId]) as $closedIds
| ([$events[] | select(.kind=="redeemRequested")
    | select(([.redeemId] - $closedIds) == [.redeemId])]) as $openRequests

| (
    [
      (if $entryCount == 0 then
        {alert:"STREAM_EMPTY", severity:"critical", detail:{}}
       else empty end),
      (if $entryCount > 0 and ($states|length)==0 then
        {alert:"STATE_STREAM_MISSING", severity:"critical", detail:{entries:$entryCount}}
       else empty end),
      (if ($states|length)>0 and $driftBps > $cfg.reserveDriftBps then
        {alert:"RESERVE_DRIFT", severity:"critical",
         detail:{driftBps:$driftBps, totalSupply:$supply, reserveAmount:$reserve, thresholdBps:$cfg.reserveDriftBps}}
       else empty end),
      (if ($states|length)>0 and $queuedGrowth > $cfg.queuedMintGrowthThreshold then
        {alert:"QUEUED_MINT_GROWTH", severity:"warning",
         detail:{growth:$queuedGrowth, threshold:$cfg.queuedMintGrowthThreshold}}
       else empty end),
      (if ($states|length)>0 and $redeemGrowth > $cfg.pendingRedeemGrowthThreshold then
        {alert:"PENDING_REDEEM_GROWTH", severity:"warning",
         detail:{growth:$redeemGrowth, threshold:$cfg.pendingRedeemGrowthThreshold}}
       else empty end),
      (if ($states|length)>0 and $utilPct >= $cfg.windowUtilizationPct then
        {alert:"WINDOW_UTILIZATION_HIGH", severity:"warning",
         detail:{pct:$utilPct, threshold:$cfg.windowUtilizationPct}}
       else empty end),
      (if ($states|length)>0 and $reserveAge > $cfg.maxStalenessSec then
        {alert:"STALE_RESERVE_FEED", severity:"critical",
         detail:{ageSec:$reserveAge, threshold:$cfg.maxStalenessSec}}
       else empty end),
      (if ($states|length)>0 and $cursorLag > $cfg.maxProofCursorLagBlocks then
        {alert:"STALE_PROOF_CURSOR", severity:"warning",
         detail:{lagBlocks:$cursorLag, threshold:$cfg.maxProofCursorLagBlocks}}
       else empty end)
    ]
    + ($dupKeys | map({alert:"DUPLICATE_SOURCE_OBJECT", severity:"critical", detail:{key:.}}))
    + ($trustRootEvents | map({alert:"TRUST_ROOT_EVENT", severity:"info", detail:(. | del(.type))}))
    + ([$openRequests[]
        | select(($now - (.requestedAt // 0)) > $cfg.maxRedeemAgeSec)
        | {alert:"LONG_LIVED_REDEMPTION", severity:"warning",
           detail:{redeemId:.redeemId, ageSec:($now - (.requestedAt // 0)), threshold:$cfg.maxRedeemAgeSec}}])
  ) as $alerts
| $alerts[]
EOF

ALERTS_JSON="$(jq -c --argjson all "$ALL_JSON" --argjson cfg "$(cat "$CONFIG")" -n "$JQ_PROGRAM")"

ALERT_COUNT=0
if [[ -n "$ALERTS_JSON" ]]; then
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    ALERT_TYPE="$(echo "$line" | jq -r '.alert')"
    SEVERITY="$(echo "$line" | jq -r '.severity')"
    DETAIL="$(echo "$line" | jq -c '.detail')"
    echo "ALERT $ALERT_TYPE $SEVERITY $DETAIL"
    ALERT_COUNT=$((ALERT_COUNT + 1))
  done <<<"$ALERTS_JSON"
fi

echo "monitor: $ALERT_COUNT alert(s) from $STREAM" >&2

if [[ "$ALERT_COUNT" -gt 0 ]]; then
  exit 1
fi
exit 0
