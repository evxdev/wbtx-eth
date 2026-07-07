# Future Ethereum wBTX Scripts

Planned scripts:

| File | Purpose |
| --- | --- |
| `DeployEthereumWBTX.s.sol` | Deploy token, verifier, reserve gate, bridge, and roles. |
| `ValidateEthereumWBTXReadiness.s.sol` | Fail-closed mainnet readiness checks. |
| `ConfigureEthereumWBTX.s.sol` | Cap, guardian, verifier, reserve, and role updates. |
| `ExportTokenList.mjs` | Token-list metadata with chain-specific addresses. |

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

