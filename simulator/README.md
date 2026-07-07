# Ethereum wBTX Simulator

This simulator is scoped to `wbtx-eth`. It is not an EVX full-stack
simulator and does not run BTX regtest, EVX consensus, or op-geth precompiles.

Default engine: local Anvil. Optional compatibility engines: Docker Anvil and
geth dev mode.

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

Defaults:

| Field | Value |
| --- | --- |
| RPC | `http://127.0.0.1:21645` |
| Anvil chain id | `31337` |
| Geth dev chain id | client default |
| Deployment output | `simulator/.out/<engine>/addresses.json` |

## Simulator Safety

The default `smoke` command uses local dev keys and the phase-1 committee
verifier. It must never be treated as a production deployment. Production
readiness is enforced by `ValidateEthereumWBTXReadiness.s.sol` with
`ETH_WBTX_PRODUCTION=true`.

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
