# Ethereum wBTX Tests

The test suite covers token behavior, bridge accounting, proof binding,
governance/readiness controls, reserve gates, settlement, adversarial cases, and
invariants.

Run all Solidity tests:

```sh
FOUNDRY_CONFIG=foundry.toml forge test --root . --offline
```

Run a focused test file:

```sh
FOUNDRY_CONFIG=foundry.toml forge test --root . \
  --match-path test/EthereumWBTXBridgeTest.t.sol
```

## Test Map

| File | Purpose |
| --- | --- |
| `EthereumWBTXTest.t.sol` | Token roles, decimals, cap, bridge wiring, and ERC-20 behavior. |
| `EthereumWBTXBridgeTest.t.sol` | Mint proof binding, replay protection, caps, reserve gate, redeem, fulfill, refund, pausing, and dust behavior. |
| `EthereumWBTXBridgeProofBindingTest.t.sol` | Real committee proof binding and cross-bridge replay prevention. |
| `EthereumWBTXBridgeModesTest.t.sol` | Per-proof-mode verifier registration and rotation behavior. |
| `EthereumWBTXRedeemDestinationTest.t.sol` | BTX P2MR destination acceptance/rejection, including legacy and P2TR failure paths. |
| `EthereumWBTXCommitteeVerifierTest.t.sol` | Committee verifier signature, threshold, and ordering rules. |
| `EthereumWBTXEVXVerifierTest.t.sol` | EVX checkpoint inclusion proof verification. |
| `EVXValidatorLightClientTest.t.sol` | EVX validator light-client checkpoint and validator rotation behavior. |
| `EthereumWBTXDeployReadinessTest.t.sol` | Production/pilot readiness checks and deployment-shape gates. |
| `EthereumWBTXAdversarialPack.t.sol` | Replay, mutation, stale reserve, proof tampering, and paused-path adversarial cases. |
| `EthereumWBTXGuardMutationTest.t.sol` | Regression coverage for guards and digest field binding. |
| `EthereumWBTXInvariants.t.sol` | Core supply, escrow, queue, and backing invariants. |
| `EthereumWBTXExtendedInvariants.t.sol` | Extended redeem, payout, registry, and backing invariants. |
| `EthereumWBTXScaleFixtures.t.sol` | Decimal conversion, cap, and large-amount fixture tests. |
| `EthereumWBTXSignatureFixtures.t.sol` | Signature fixtures and ERC-20 behavior used by verifier tests. |
| `EthereumWBTXStagedRotationTest.t.sol` | Staged verifier/reserve-gate rotation behavior. |
| `EthereumWBTXDustFloorTest.t.sol` | Redeem dust floor checks. |
| `EthereumWBTXRefundWindowTest.t.sol` | Redeem refund timeout and refund safety behavior. |
| `BTXOutpointRegistryTest.t.sol` | Source object and payout replay registry behavior. |
| `QuorumReserveGateTest.t.sol` | Reporter quorum, deviation, freshness, and halt behavior. |
| `WBTXSettlement*.t.sol` | Settlement contract unit, adversarial, permit, and invariant coverage. |

Every security-critical control needs a failure-path test that asserts both:

1. The exploit or unsafe action reverts.
2. Token supply, escrow, replay state, and balances are unchanged.

## Invariant Expectations

The invariant suites focus on:

- supply equals known balances plus escrow;
- queued mints and pending redeems never exceed reserve backing;
- replay registries are terminal once consumed;
- redeem requests can close only through fulfillment or refund;
- settlement open liabilities never exceed funded balances.

When changing bridge accounting or settlement logic, run the full suite rather
than a focused file.
