# Ethereum wBTX Tests

The wrapper test suite must include unit, integration, invariant, and fork tests.

Required test files:

| File | Purpose |
| --- | --- |
| `EthereumWBTX.t.sol` | Token roles, decimals, transfers, permit, EIP-3009 if enabled. |
| `EthereumWBTXBridgeTest.t.sol` | Mint proof binding, replay, caps, reserve gate, redeem, refund. |
| `EthereumWBTXBridgeProofBindingTest.t.sol` | Real committee proof binding and cross-bridge replay tests. |
| `EthereumWBTXRedeemDestinationTest.t.sol` | BTX P2MR-only destination acceptance/rejection, including legacy/P2TR failure paths. |
| `EthereumWBTXCommitteeVerifierTest.t.sol` | Phase-1 committee verifier. |
| `EthereumWBTXBridgeGovernance.t.sol` | Timelock/admin/role handoff and fail-closed readiness. |
| `EthereumWBTXInvariants.t.sol` | Supply/backing/replay state invariants. |
| `EthereumWBTXFork.t.sol` | Ethereum mainnet/fork compatibility once deployment config exists. |

Every security-critical control needs a failure-path test that asserts both:

1. The exploit or unsafe action reverts.
2. Token supply, escrow, replay state, and balances are unchanged.
