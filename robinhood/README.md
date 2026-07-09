# Robinhood Chain rhWBTX

This directory is the public audit and integration bundle for `rhWBTX`, the
Robinhood Chain testnet representation of BTX. It mirrors the source-level
contracts, deploy scripts, and manifests needed to understand and verify the
Robinhood deployment mechanics without publishing private operator state,
wallet material, run caches, faucet sessions, or local test chain data.

The operational `wbtx-robinhood` repository remains private. This public bundle
is intended for auditors, integrators, and community testers.

This bundle should contain no wallet keys, GitHub tokens, Cloudflare tokens, or
private operator configuration. Script files may reference environment variable
names, and `FundTestnetFaucet.s.sol` includes Foundry's public default Anvil key
for local-only development.

## Live Testnet Deployment

The current Robinhood Chain testnet deployment was created on July 9, 2026.
It is a pilot deployment, not production WBTX.

| Item | Value |
| --- | --- |
| Network | Robinhood Chain Testnet |
| Chain ID | `46630` |
| RPC | `https://rpc.testnet.chain.robinhood.com` |
| Explorer | `https://explorer.testnet.chain.robinhood.com` |
| Token | `0xb6EA74CdaCdaB15c55dc45D2e77cC15435862Ee7` |
| Bridge | `0x0C18b12ec90e7d863BE1340fFc09b9A8e4a9cCBF` |
| Committee verifier | `0x11b823471d5400cB3Ae2Fa1d4c5c31ff00ae8672` |
| EVX verifier | `0xE524423c17E0D8A65d09d8E2728A397567A97ea2` |
| EVX light client | `0x29e137A3745031cD1d9025844f4b41dabbbe49Fb` |
| Outpoint registry | `0x675839d80F3f4811409547193F2bb80088Df7092` |
| Reserve gate | `0xc4ECc1FDD4affEe5C22098d94835CC15355dE565` |

The canonical pilot manifest is
[`manifests/eip155-46630.testnet-pilot.json`](./manifests/eip155-46630.testnet-pilot.json).
It has `productionWired=false`, `doNotIntegrate=true`, and
`tokenListReady=false`.

The live tester is hosted separately at <https://robinhood.btx.supply>.

## What Is Included

| Path | Purpose |
| --- | --- |
| [`contracts/RobinhoodWBTX.sol`](./contracts/RobinhoodWBTX.sol) | 18-decimal ERC-20 wrapper with permit, transfer authorization, bridge-only mint/burn, pauses, and rescue hooks. |
| [`contracts/RobinhoodWBTXBridge.sol`](./contracts/RobinhoodWBTXBridge.sol) | Mint/redeem state machine that binds BTX outpoints, recipients, amounts, destination chain, bridge ID, token, verifier, proof mode, and expiry. |
| [`contracts/BTXOutpointRegistry.sol`](./contracts/BTXOutpointRegistry.sol) | Replay protection for BTX deposit outpoints and payout outpoints. |
| [`contracts/BTXP2MRDestinationLib.sol`](./contracts/BTXP2MRDestinationLib.sol) | Validation for BTX witness-v2 P2MR redeem destinations. |
| [`contracts/verifiers/`](./contracts/verifiers) | Committee and EVX light-client verifier implementations. |
| [`contracts/reserve/`](./contracts/reserve) | Manual and quorum reserve-gate implementations. |
| [`contracts/WBTXSettlement.sol`](./contracts/WBTXSettlement.sol) | Optional settlement/maker-taker contract used for test market handoff flows. |
| [`script/`](./script) | Deployment, readiness, smoke, checkpoint, and pilot scripts. |
| [`manifests/`](./manifests) | Manifest schema, examples, and current testnet pilot deployment record. |

## Unit Scale

`rhWBTX` keeps the same 18-decimal scale as the Ethereum WBTX wrapper:

```text
1 BTX satoshi = 10,000,000,000 rhWBTX wei
1 BTX = 100,000,000 sats = 1e18 rhWBTX wei
```

The bridge rejects sub-satoshi redeem amounts and applies a redeem dust floor.
The live self-hosted BTX pilot uses `1,000` sats as the native BTX regtest
minimum because the real BTX wallet rejects smaller P2MR outputs as dust.

## Bridge-In Mechanics

Bridge-in mints `rhWBTX` on Robinhood Chain after a BTX-side vault deposit is
observed and proven.

The BTX deposit memo is canonical and 49 bytes:

```text
0x01 || recipient(32 bytes, left-padded EVM address) || amountSat(uint64 LE) || destinationChainId(uint64 LE)
```

The bridge mint authorization binds:

- BTX source chain ID
- BTX deposit txid and vout
- Robinhood recipient
- BTX satoshi amount
- expiry
- destination Robinhood chain ID
- bridge ID
- token address
- verifier address
- proof mode

The outpoint registry prevents the same BTX deposit outpoint from minting
twice.

## Bridge-Out Mechanics

Bridge-out starts on Robinhood Chain:

1. Holder approves the bridge for an exact rhWBTX amount.
2. Holder calls `requestRedeem(amountWbtx, btxDestination)`.
3. The destination must be a BTX P2MR scriptPubKey:

```text
0x5220 || 32-byte nonzero P2MR merkle root
```

The bridge transfers rhWBTX into escrow and records a redeem ID, amount, and
destination hash. After the BTX payout transaction is broadcast and mined, the
fulfillment proof binds:

- redeem ID
- requester
- amount
- destination hash
- BTX payout txid and vout
- source chain ID
- destination chain ID
- bridge ID
- token address
- verifier address

Successful fulfillment burns the escrowed rhWBTX and returns
`pendingRedeemWbtx` to zero for that request.

## Proof Modes

The pilot deployment supports two verifier modes:

- `COMMITTEE_V1`: capped testnet and pilot mode using configured committee
  signatures.
- `EVX_LC_V1`: EVX validator light-client checkpoints plus Merkle inclusion
  proofs for deposit and payout leaves.

Production should use decentralized reserve reporting and governance, not the
pilot manual reserve gate or development signer set.

## Latest Full-Loop Test

The current live tester displays a completed self-hosted BTX regtest to
Robinhood testnet loop. The latest verified run:

- Local BTX deposit: `edc7a0bd71aaaae6b43c0109365a18afb24904dc307df78f876869aba4dafa64:0`
- Robinhood redeem ID: `3`
- Local BTX payout: `8bd32874a755025f6ecafe9ab38657bc1765c342b64f31874a0bef16facb66fc:0`
- Robinhood `pendingRedeemWbtx` after fulfillment: `0`

The live status JSON is at
<https://robinhood.btx.supply/pilot-status.json>.

## Compile the Public Bundle

From the `wbtx-eth` repo root:

```sh
FOUNDRY_CONFIG=robinhood/foundry.toml forge build --root . --skip script
```

This compiles the Robinhood contracts from this public bundle using the shared
OpenZeppelin and forge-std vendored dependencies already present in the
repository. Scripts are included for review and operational transparency; skip
them for the fast audit compile.

## Integration Checklist

For testnet integrations:

1. Add Robinhood Chain Testnet to the wallet: chain ID `46630`, native gas
   symbol `ETH`, RPC `https://rpc.testnet.chain.robinhood.com`.
2. Import token `0xb6EA74CdaCdaB15c55dc45D2e77cC15435862Ee7` with symbol
   `rhWBTX` and `18` decimals.
3. Treat amounts in BTX satoshis at the UI boundary and convert with
   `amountWbtx = amountSat * 1e10`.
4. For redeem requests, require a 34-byte P2MR scriptPubKey beginning with
   `0x5220`.
5. Read bridge counters from `RobinhoodWBTXBridge`:
   `windowMintCapSat()`, `pendingRedeemWbtx()`, and `redeemNonce()`.
6. Do not represent this pilot token as production-ready while the manifest
   remains `doNotIntegrate=true`.

## Production Notes

Before production, the deployment must replace pilot-only choices with
production governance and operations:

- multisig/timelock admin
- production reserve gate and reserve reporters
- production signer or EVX validator set
- final BTX custody vault
- final unique bridge ID
- codehash-pinned manifest review
- external audit and readiness signoff
