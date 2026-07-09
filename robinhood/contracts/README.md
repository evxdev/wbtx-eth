# Contracts

Solidity contracts for the Robinhood Chain WBTX wrapper live here. The contracts are
designed so auditors can review the money movement, proof verification, reserve
gates, and replay protections without relying on private infrastructure.

## Core Contracts

| File | Purpose |
| --- | --- |
| `RobinhoodWBTX.sol` | 18-decimal ERC-20 WBTX token with bridge-controlled mint/burn and capped supply. |
| `RobinhoodWBTXBridge.sol` | Mint/redeem bridge state machine for WBTX. Verifies source proofs, mints WBTX, escrows redeem requests, supports fulfillment/refund, and enforces caps, pausing, and reserve health. |
| `BTXOutpointRegistry.sol` | Replay registry for source deposits and payout fulfillments. |
| `WBTXSettlement.sol` | Optional WBTX settlement agreement contract used by settlement tests and integrations. |

## Reserve Gates

| File | Purpose |
| --- | --- |
| `reserve/ManualReserveGate.sol` | Manual reserve gate for local/devnet/testnet wiring and controlled rehearsals. |
| `reserve/QuorumReserveGate.sol` | Reporter-quorum reserve gate with staleness, deviation, and operational-buffer controls. |

## Proof Verifiers

| File | Purpose |
| --- | --- |
| `verifiers/RobinhoodWBTXCommitteeVerifier.sol` | M-of-N committee proof verifier for committee-authorized mint and redeem fulfillment paths. |
| `verifiers/EVXValidatorLightClient.sol` | EVX validator-set light client for signed checkpoint roots. |
| `verifiers/RobinhoodWBTXEVXVerifier.sol` | Inclusion-proof verifier that binds EVX checkpoint leaves to bridge mint/redeem parameters. |

## Interfaces

| File | Purpose |
| --- | --- |
| `interfaces/IRobinhoodWBTX.sol` | Token interface used by bridge and tests. |
| `interfaces/IRobinhoodWBTXBridgeReader.sol` | Minimal bridge read surface consumed by verifiers. |
| `interfaces/IRobinhoodWBTXProofVerifier.sol` | Verifier boundary for source proof modes. |
| `interfaces/IReserveGate.sol` | Reserve health and freshness boundary. |
| `interfaces/IWBTXSettlement.sol` | Settlement contract interface. |

## Accounting Model

- WBTX is 18 decimal.
- BTX source amounts are represented in satoshis.
- The bridge conversion is `1 satoshi = 10,000,000,000 WBTX base units`.
- Redeem requests escrow WBTX before a BTX payout proof or refund closes the
  request.
- Mint and fulfill paths are replay-protected by source object and proof mode.

## Production Review Notes

Before any mainnet deployment, reviewers should verify:

- the bridge is the only WBTX minter/burner;
- admin and rotation controls are contract-governed;
- reserve gate configuration is fresh and codehash-bound in the manifest;
- verifier trust classes match the enabled proof modes;
- mint caps, guardian queue, redeem dust floor, and refund window are set;
- no dev signer, local Anvil key, or simulator artifact is used.
