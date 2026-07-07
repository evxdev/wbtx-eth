# tools/monitor — offline stream-driven alerting (ETH-WBTX-R8)

`monitor.sh` consumes a sampled JSON-Lines event/state stream for one
EVX Ethereum wBTX deployment and prints one `ALERT <TYPE> <severity>
<detail>` line per triggered rule. It never talks to a chain itself — it is
a pure function of the stream file, so it is fully testable offline and can
be wired to whatever real feed (indexer, `cast logs` tail, etc.) an operator
already runs by simply producing lines in this shape.

## Stream shape

One JSON object per line, `"type"` is either `"state"` or `"event"`.

`state` lines are periodic snapshots:

```json
{"type":"state","ts":1000,"totalSupply":10000,"reserveAmount":10500,
 "reserveUpdatedAt":900,"queuedMintWbtx":200,"pendingRedeemWbtx":100,
 "windowMintedSat":1000000,"windowMintCapSat":100000000,
 "proofCursorHeight":100000,"chainHeight":100010}
```

`event` lines are point-in-time occurrences, `"kind"` selects the shape:

- `mintAttempt` — `{"sourceTxid":"0x..","vout":0}`
- `redeemRequested` — `{"redeemId":7,"requestedAt":1200,"amountWbtx":50}`
- `redeemFulfilled` / `redeemRefunded` — `{"redeemId":7}`
- trust-root events: `VerifierRotated`, `ReserveGateRotated`,
  `DefaultAdminTransferComplete`, `RotationStaged`, `RotationVetoed`,
  `ValidatorsRotated`, `Halted`, `RoundDiverged`, and `SignersRotated`.
  These mirror the bridge, light-client, reserve, committee-verifier, and
  OpenZeppelin admin event names; any extra fields are passed through into
  the alert detail.

All amounts are in the same unit as `totalSupply` (wBTX wei); `*Sat` fields
are BTX satoshis. `ts` is a monotonically-non-decreasing unix-seconds clock;
the rules below treat the maximum `ts` seen in the stream as "now".

## Rules (see `monitor.config.json` for the threshold each reads)

| Alert | Trigger |
|---|---|
| `STREAM_EMPTY` | the stream has no JSON-Lines entries |
| `STATE_STREAM_MISSING` | entries exist but none are `state` snapshots |
| `RESERVE_DRIFT` | last state: `(totalSupply - reserveAmount) / reserveAmount` (bps) exceeds `reserveDriftBps` |
| `QUEUED_MINT_GROWTH` | `queuedMintWbtx` grew by more than `queuedMintGrowthThreshold` from the first to the last state sample |
| `PENDING_REDEEM_GROWTH` | `pendingRedeemWbtx` grew by more than `pendingRedeemGrowthThreshold` from the first to the last state sample |
| `WINDOW_UTILIZATION_HIGH` | last state: `windowMintedSat / windowMintCapSat * 100` reaches `windowUtilizationPct` |
| `STALE_RESERVE_FEED` | last state: `now - reserveUpdatedAt` exceeds `maxStalenessSec` |
| `STALE_PROOF_CURSOR` | last state: `chainHeight - proofCursorHeight` exceeds `maxProofCursorLagBlocks` |
| `DUPLICATE_SOURCE_OBJECT` | two or more `mintAttempt` events share the same `(sourceTxid, vout)` |
| `TRUST_ROOT_EVENT` | any trust-root event listed above (informational — always reported, no threshold) |
| `LONG_LIVED_REDEMPTION` | a `redeemRequested` event with no matching `redeemFulfilled`/`redeemRefunded` whose age (`now - requestedAt`) exceeds `maxRedeemAgeSec` |

## Usage

```sh
./monitor.sh <stream.jsonl> [config.json]
```

`config.json` defaults to `./monitor.config.json` if omitted. Exit code is
`0` if no alert fired, `1` if at least one alert fired, `2` on a usage/input
error (missing `jq`, bad JSON, missing files).

## Testing

`samples/` has one `clean.jsonl` (a healthy deployment — asserted to trigger
**zero** alerts) plus one `trigger-<rule>.jsonl` per rule above, each
constructed to breach exactly that rule's threshold while staying well
inside every other rule's threshold.

`monitor_test.sh` runs `monitor.sh` against every sample and asserts:

- `clean.jsonl` produces no `ALERT` lines and exits `0`;
- empty/event-only streams produce stream-health alerts and exit nonzero;
- each `trigger-*.jsonl` produces **exactly** its own alert type (not just
  "some alert fired") and exits nonzero.

Run it directly: `./monitor_test.sh`.
