# wbtx-eth

Ethereum smart contracts, lite validator services, proof tooling, and local
test harnesses for WBTX, the Ethereum-compatible wrapped BTX token.

This repository is intended to be public and audit-friendly. It contains the
code that should be inspected by integrators, auditors, validator operators, and
community testers. It does not contain private deployment credentials,
production operator keys, hosting credentials, or custody material.

Public tester site and guide: <https://btx.supply>

## What This Repository Contains

| Path | Purpose |
| --- | --- |
| `contracts/` | WBTX ERC-20 token, bridge, reserve gates, proof verifiers, settlement contract, and interfaces. |
| `test/` | Foundry unit, integration, adversarial, invariant, readiness, and settlement tests. |
| `script/` | Foundry deployment, configuration, readiness, smoke, checkpoint, and testnet helper scripts. |
| `services/lite-bridge/` | Lite validator, aggregator, watcher, emitter, reserve reporter, reconciler, settlement API, and indexer services. |
| `services/proof-producer/` | Durable EVX checkpoint/proof planning and broadcast service. |
| `simulator/` | Local Anvil/geth simulator and smoke-test harnesses. |
| `tools/` | Offline monitor, guarded operator utilities, and token-list generation. |
| `manifests/` | Canonical deployment manifest schema and examples. |
| `third_party/` | Vendored Solidity dependencies needed for standalone Foundry builds. |

## Safety Boundaries

- This repo is not a production deployment record.
- Testnet and simulator funds have no value.
- The default simulator keys are public development keys.
- The public testnet can reset.
- Mainnet deployment requires independent operator review, production keys,
  finalized manifests, reserve reporting, and readiness checks.
- Do not put API keys, private keys, RPC credentials, tunnel tokens, or hosting
  credentials in this repository.

## Prerequisites

- Foundry: `forge`, `cast`, `anvil`
- Go 1.24 or newer for the services
- `jq`
- Docker, optional, for Docker-backed simulator engines

Install Foundry from <https://getfoundry.sh>. Install Go from
<https://go.dev/dl/>.

## Quick Start

Run the Solidity test suite:

```sh
FOUNDRY_CONFIG=foundry.toml forge test --root . --offline
```

Run all local simulator checks:

```sh
simulator/bin/eth-wbtx-sim test
```

Run Go service tests:

```sh
(cd services/proof-producer && go test ./...)
(cd services/lite-bridge && go test ./...)
```

Run a local Anvil smoke flow:

```sh
simulator/bin/eth-wbtx-sim up
simulator/bin/eth-wbtx-sim deploy
simulator/bin/eth-wbtx-sim smoke
simulator/bin/eth-wbtx-sim down
```

The local smoke deploys contracts, mints through the bridge proof path, requests
a redeem, fulfills the redeem, and checks the resulting accounting. It is meant
for development confidence, not for production launch approval.

## Public Testnet

The public testnet front end, faucet, and step-by-step user guide live at:

```text
https://btx.supply
```

Use the site to:

- add the WBTX testnet to an EVM wallet,
- request testnet ETH and WBTX,
- inspect live reserve and bridge status,
- generate BTX deposit memos,
- test ERC-20 and DeFi-style integrations, and
- request WBTX-to-BTX redeems.

The testnet exists so users and integrators can test behavior without spending
mainnet gas or using real assets.

## Contract Architecture

The Ethereum wrapper is centered on:

- `EthereumWBTX`: 18-decimal ERC-20 token.
- `EthereumWBTXBridge`: bridge mint/redeem state machine.
- `BTXOutpointRegistry`: replay protection for source deposits and payouts.
- `ManualReserveGate` / `QuorumReserveGate`: reserve-health controls.
- `EthereumWBTXCommitteeVerifier`: committee proof verification.
- `EVXValidatorLightClient` and `EthereumWBTXEVXVerifier`: EVX checkpoint and
  inclusion-proof verification.
- `WBTXSettlement`: optional settlement flow for WBTX-denominated agreements.

Read [contracts/README.md](contracts/README.md) for contract-level details.

## Deployment Scripts

Deployment and configuration scripts are under `script/`. The high-level flow is:

1. deploy token, bridge, registry, verifiers, and reserve gate;
2. configure roles, limits, verifier modes, and reserve controls;
3. run readiness checks;
4. run smoke tests against the deployed contracts;
5. export or review a canonical manifest before integration.

Read [script/README.md](script/README.md) before running scripts against any
shared network.

## Lite Bridge Services

`services/lite-bridge` contains small Go services that can watch source and
destination activity, aggregate validator attestations, emit checkpoints, report
reserve state, release payouts, and expose settlement APIs.

`services/proof-producer` builds durable checkpoint/proof plans and calldata for
the EVX light-client proof lane.

These services are designed to be testable locally. Production operation needs
independent operators and real key management.

## Manifests And Integrations

Canonical manifests describe reviewed deployments. Token lists are generated
from reviewed manifests only. Example manifests in this repo are fixtures and
must not be treated as active mainnet declarations.

Use `tools/tokenlist/gen-tokenlist.sh` to generate a Uniswap-style token list
from a manifest after the manifest passes its refusal gates.

## Security Review Checklist

For mainnet readiness, reviewers should verify at minimum:

- admin is a contract-controlled governance path, not an EOA;
- admin delay and rotation delay are nonzero;
- bridge is the only minter/burner for WBTX;
- enabled proof verifiers match their trust class;
- reserve gate is configured, fresh, and not manually stale;
- mint caps and guardian queues are active;
- replay protection covers source deposits and payout fulfillments;
- redeem dust floors and refund windows are configured;
- deployment manifests are canonical and codehash-bound;
- no dev signer, simulator key, or testnet artifact is used for production.

`script/ValidateEthereumWBTXReadiness.s.sol` encodes many of these checks.

## Reporting Security Issues

Please do not publish exploit details before maintainers have had time to
respond. Use the security contact listed in
[SECURITY.md](SECURITY.md).

## License And Third-Party Code

Project code is licensed under the MIT License. Vendored Solidity dependencies
are under `third_party/`: OpenZeppelin Contracts and forge-std. See
[THIRD_PARTY.md](THIRD_PARTY.md) for source commits and licenses.
