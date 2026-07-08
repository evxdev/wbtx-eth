# tools/ops — guarded operator utilities

These scripts automate common emergency and recovery actions for WBTX bridge
operations. They are intentionally conservative:

1. each script calls `ops_guard_manifest` before doing anything else; and
2. each script defaults to dry-run mode, printing the exact `cast send` command
   it would issue without touching a network.

Set `EXECUTE=1` plus `RPC_URL` and `PRIVATE_KEY` to actually send a
transaction. Scripts that require a specific role (PAUSER_ROLE,
GUARDIAN_ROLE — see each script's header comment) do not check the signer's
role client-side; the chain will revert if the wrong key is used, same as
any other privileged `cast send`.

## The guard (`lib/manifest-guard.sh`)

`ops_guard_manifest <manifest.json> <observed-state.json>` refuses
(nonzero return, `refuse: ...` on stderr) unless:

- the manifest's `chainId` is in the tooling's known-chain allow-list
  (`OPS_KNOWN_CHAIN_IDS` in the lib file — currently mainnet/Sepolia/local
  anvil), and
- the manifest is a canonical manifest, not the raw deployment artifact
  emitted by `script/DeployEthereumWBTX.s.sol`, and
- every entry in the manifest's `contractsCodehash` map matches an
  address-bound entry in the supplied observed-state JSON file.

The observed-state file is intentionally a plain JSON file rather than a
live RPC call baked into the guard, so the guard itself is a pure,
offline-testable function — see `samples/` and `ops_test.sh`. In real usage
this file is produced by running `cast codehash <address> --rpc-url
<RPC_URL>` for each address named in the manifest and writing:

```json
{
  "EthereumWBTX": {
    "address": "0x<manifest token address>",
    "codehash": "0x<observed extcodehash>"
  }
}
```

Name-only files such as `{"EthereumWBTX":"0x..."}` are rejected because they
can hide address swaps between a deploy artifact and the canonical manifest.

## Scripts

| Script | Bridge call |
|---|---|
| `pause-mint.sh` | `setMintPaused(true)` |
| `pause-redeem-requests.sh` | `setRedeemPaused(true)` |
| `cancel-queued-mint.sh` | `cancelQueuedMint(...)` |
| `preserve-fulfill-refund.sh` | `fulfillRedeem(...)` or `refundRedeem(...)` |
| `resume-after-reconciliation.sh` | `setMintPaused(false)` + `setRedeemPaused(false)`, gated on a reconciliation report |

## Usage Pattern

Dry-run first:

```sh
./pause-mint.sh <manifest.json> <observed-state.json>
```

Execute only after reviewing the printed command, signer role, manifest, and
observed codehash state:

```sh
EXECUTE=1 RPC_URL=<rpc-url> PRIVATE_KEY=<role-key> \
  ./pause-mint.sh <manifest.json> <observed-state.json>
```

Do not store role keys in this repository.

## Testing

`ops_test.sh` runs every script (always in dry-run — `EXECUTE` is never set)
against the fixtures in `samples/` and asserts:

- each script **refuses** against `samples/manifest-unknown-chain.json`
  (chainId not in the allow-list);
- each script **refuses** against `samples/manifest.json` combined with
  `samples/observed-mismatch.json` (a codehash mismatch);
- each script **refuses** against `samples/manifest.json` combined with
  `samples/observed-address-mismatch.json` (right names, wrong addresses);
- each script **refuses** against `samples/deployment-artifact.json` because
  it is not a canonical manifest;
- each script **proceeds** (dry-run) against `samples/manifest.json`
  combined with `samples/observed-match.json`;
- `resume-after-reconciliation.sh` additionally **refuses**
  `samples/reconciliation-short.json` (reserve still short of supply) even
  with a fully matching manifest, and proceeds with
  `samples/reconciliation-ok.json`.

Run it directly: `./ops_test.sh`.
