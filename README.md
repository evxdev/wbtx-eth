# wbtx-eth

Ethereum wBTX contracts, lite validator services, proof producer, deployment
scripts, simulator, and test harnesses.

This repository is the public audit surface for the Ethereum WBTX wrapper. It
was split from `evx/wrappers/ethereum` at EVX `main` commit
`94050a096ac45f8ceb53d665d8315437a00bf4a2`.

## Contents

- `contracts/` - Ethereum WBTX token, bridge, settlement contract, reserve
  gates, proof verifiers, and interfaces.
- `test/` - Foundry unit, adversarial, invariant, deployment-readiness, and
  settlement tests.
- `script/` - Foundry deployment, configuration, readiness, and smoke scripts.
- `services/lite-bridge/` - lite validator, aggregator, watcher, emitter,
  reserve reporter/reconciler, settlement API, and settlement indexer services.
- `services/proof-producer/` - durable checkpoint/proof planning and broadcast
  service.
- `simulator/` - local Anvil/geth simulator and smoke-test harnesses.
- `tools/` - monitor, ops, and token-list utilities.
- `manifests/` - canonical manifest schema and examples.

## Quick Checks

```bash
FOUNDRY_CONFIG=foundry.toml forge test --root . --offline
simulator/bin/eth-wbtx-sim test
(
  cd services/proof-producer
  go test ./...
)
(
  cd services/lite-bridge
  go test ./...
)
```

Local live smoke:

```bash
simulator/bin/eth-wbtx-sim up
simulator/bin/eth-wbtx-sim deploy
simulator/bin/eth-wbtx-sim smoke
```

The simulator uses well-known local development keys by default. Do not treat
simulator deployments, manifests, keys, or addresses as production material.

## Third-Party Code

The Foundry dependencies needed for standalone compilation are vendored under
`third_party/`: OpenZeppelin Contracts and forge-std. See `THIRD_PARTY.md` for
source commits and licenses.
