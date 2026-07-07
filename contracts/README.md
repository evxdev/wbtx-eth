# Ethereum Solidity Layout

Initial implementation lives here. It is production-shaped but not yet
production-ready.

Planned files:

| File | Purpose |
| --- | --- |
| `EthereumWBTX.sol` | Canonical Ethereum ERC-20 token. |
| `EthereumWBTXBridge.sol` | Ethereum mint/redeem bridge; calls token mint/burn/escrow directly. |
| `BTXOutpointRegistry.sol` | Shared source-object and payout replay registry. |
| `interfaces/IEthereumWBTXProofVerifier.sol` | Verifier boundary for source proofs. |
| `interfaces/IReserveGate.sol` | Reserve health and freshness gate. |
| `reserve/ManualReserveGate.sol` | Strict manual reserve gate for local/devnet and initial wiring. |
| `verifiers/EthereumWBTXCommitteeVerifier.sol` | Optional phase-1 M-of-N verifier. |

Implementation rule: do not copy `packages/contracts-wbtx/src/WBTXBridge.sol`
unchanged. Its mint path is native-EVX event-only and is not an Ethereum ERC-20
mint path.
