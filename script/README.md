# Scripts

Foundry scripts for deploying, configuring, validating, and smoke-testing WBTX
contracts. Scripts read configuration from environment variables and should be
run with explicit RPC URLs and keys only in the shell environment, never from
checked-in files.

## Available Scripts

| File | Purpose |
| --- | --- |
| `DeployEthereumWBTX.s.sol` | Deploy WBTX token, bridge, outpoint registry, reserve gate, committee verifier, EVX light client, and EVX verifier. |
| `ConfigureEthereumWBTX.s.sol` | Configure roles, limits, reserve reporter set, reserve state, verifier modes, and readiness-sensitive controls after deployment. |
| `ValidateEthereumWBTXReadiness.s.sol` | Fail-closed checks for production or pilot readiness. |
| `SmokeEthereumWBTX.s.sol` | End-to-end bridge smoke: committee mint, redeem request, redeem fulfillment, EVX light-client mint, and EVX light-client fulfillment. |
| `ProduceEVXCheckpoint.s.sol` | Produce signed EVX checkpoint data for proof-lane tests. |
| `SimulatorAdminExecutor.s.sol` | Deploy a simple admin executor for simulator/handoff rehearsal flows. |
| `DeployWBTXSettlement.s.sol` | Deploy the WBTX settlement contract and optional development counter-assets. |
| `ConfigureWBTXSettlement.s.sol` | Configure settlement pausing, rescuer, and allowed counter-assets. |
| `SmokeWBTXSettlement.s.sol` | Exercise settlement create/fill/cancel/refund behavior. |
| `FundTestnetFaucet.s.sol` | Public-testnet helper that mints a bounded amount of WBTX to a faucet account after a reset. |

## Local Deploy And Smoke

The simulator wraps the common local flow:

```sh
simulator/bin/eth-wbtx-sim up
simulator/bin/eth-wbtx-sim deploy
simulator/bin/eth-wbtx-sim smoke
```

To run scripts directly:

```sh
FOUNDRY_CONFIG=foundry.toml forge script script/DeployEthereumWBTX.s.sol:DeployEthereumWBTX \
  --root . \
  --rpc-url http://127.0.0.1:21645 \
  --broadcast
```

Use explicit environment variables for chain-specific values. Keep secrets in
your shell, a local untracked secret manager, or CI secret store; do not commit
them.

## Readiness Checks

Mainnet readiness must fail if:

- Admin is an EOA.
- Timelock delay is zero.
- Token minter/burner is not exactly the bridge.
- Verifier is mock/dev.
- Reserve gate is unset or stale.
- Global or window mint cap is unlimited.
- Guardian queue is disabled for large mints.
- Dev signer env vars are used.
- Deployment artifact marks itself as testnet.

Run readiness checks against a candidate deployment:

```sh
FOUNDRY_CONFIG=foundry.toml ETH_WBTX_PRODUCTION=true forge script \
  script/ValidateEthereumWBTXReadiness.s.sol:ValidateEthereumWBTXReadiness \
  --root . \
  --rpc-url <rpc-url>
```

## Faucet Funding Helper

`FundTestnetFaucet.s.sol` is for resettable public testnets and local/dev Anvil
chains. It uses the same committee proof path as the bridge smoke tests and
refuses amounts above the bridge immediate mint threshold when guardian queueing
would apply.

Example:

```sh
FOUNDRY_CONFIG=foundry.toml \
ETH_WBTX_TOKEN=<token> \
ETH_WBTX_BRIDGE=<bridge> \
ETH_WBTX_TESTNET_FAUCET=<faucet-address> \
ETH_WBTX_TESTNET_FAUCET_MINT_SAT=10000000 \
forge script script/FundTestnetFaucet.s.sol:FundTestnetFaucet \
  --root . \
  --rpc-url <rpc-url> \
  --broadcast \
  --slow
```

Do not use this helper for mainnet custody or production supply operations.
