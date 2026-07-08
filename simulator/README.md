# Ethereum wBTX Simulator

The simulator is the fastest way to run the WBTX contracts locally. It starts a
local EVM chain, deploys the wrapper contracts, and runs smoke flows through the
same bridge proof paths used by tests.

This is scoped to `wbtx-eth`. It is not a full BTX node, EVX consensus node, or
production operator stack.

Default engine: local Anvil. Optional compatibility engines: Docker Anvil and
geth dev mode.

## Quick Start

```sh
simulator/bin/eth-wbtx-sim test
simulator/bin/eth-wbtx-sim up
simulator/bin/eth-wbtx-sim deploy
simulator/bin/eth-wbtx-sim smoke
simulator/bin/eth-wbtx-sim down
```

## Commands

```bash
simulator/bin/eth-wbtx-sim test
simulator/bin/eth-wbtx-sim up
simulator/bin/eth-wbtx-sim deploy
simulator/bin/eth-wbtx-sim health
simulator/bin/eth-wbtx-sim smoke
simulator/bin/eth-wbtx-sim smoke-production-proof
simulator/bin/eth-wbtx-sim smoke-production-handoff
simulator/bin/eth-wbtx-sim down

ETHWBTX_DOCKER=1 simulator/bin/eth-wbtx-sim up
ETHWBTX_ENGINE=geth ETHWBTX_DOCKER=1 simulator/bin/eth-wbtx-sim up
ETHWBTX_ENGINE=geth ETHWBTX_DOCKER=1 simulator/bin/eth-wbtx-sim funded-sender
```

Command summary:

| Command | Purpose |
| --- | --- |
| `test` | Run offline contract/service simulator checks. |
| `up` | Start the configured local chain engine. |
| `deploy` | Deploy WBTX contracts to the local chain. |
| `health` | Check the local chain and deployment output. |
| `smoke` | Run bridge mint/redeem smoke against the local deployment. |
| `smoke-production-proof` | Exercise the EVX light-client proof lane with the proof producer. |
| `smoke-production-handoff` | Exercise production-shaped handoff and reserve-gate flow in a local rehearsal. |
| `down` | Stop simulator services. |

Defaults:

| Field | Value |
| --- | --- |
| RPC | `http://127.0.0.1:21645` |
| Anvil chain id | `31337` |
| Geth dev chain id | client default |
| Deployment output | `simulator/.out/<engine>/addresses.json` |

## Simulator Safety

The simulator uses public development keys and resettable local chains by
default. Never treat simulator deployments, keys, addresses, or manifests as
production material.

Production readiness is enforced by `ValidateEthereumWBTXReadiness.s.sol` with
`ETH_WBTX_PRODUCTION=true`, plus independent operator review.

`smoke-production-proof` exercises the EVX validator-light-client proof lane via
the durable Go proof-producer. `smoke-production-handoff` adds the production
handoff shape on top: a contract admin executor configures an admin-not-deployer
deployment, a `QuorumReserveGate` is finalized by two independent reporters and
gates a live EVX_LC mint, a redeem is refunded after timeout over JSON-RPC, and
the monitor/ops tooling is run against the live deployment's observed state.

For `ETHWBTX_ENGINE=geth`, `deploy` uses `ETHWBTX_PRIVATE_KEY` when supplied.
If no key is supplied, it asks the Geth dev node for its funded unlocked account
and broadcasts with Foundry's `--unlocked --sender <account>` path. This keeps
the geth lane usable without assuming the Anvil dev key is funded on geth.

## Troubleshooting

- If `anvil` is missing, install Foundry and run `foundryup`.
- If Docker engines fail, confirm Docker is running and the current user can run
  Docker commands.
- If a smoke command cannot find a deployment, run `deploy` again.
- If local state gets confusing, run `down`, remove `simulator/.out/`, then run
  `up` and `deploy` again.
