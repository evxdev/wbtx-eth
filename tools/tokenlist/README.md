# tools/tokenlist — canonical manifest -> token list (ETH-WBTX-R9)

`gen-tokenlist.sh` turns one canonical deployment manifest (see
`../../manifests/canonical-manifest.schema.json`) into a
[Uniswap Token List](https://tokenlists.org/)-shaped JSON document.

## Refusal gate

The generator refuses (nonzero exit, no output written) unless the manifest
says all of:

- `productionWired == true` — the deployment fully completed its production
  post-deploy wiring (role grants, limits, verifier + reserve gate class,
  reporter set — see `script/DeployEthereumWBTX.s.sol` /
  `script/ConfigureEthereumWBTX.s.sol`).
- `doNotIntegrate == false` — nobody has hand-flagged this manifest as
  not-for-integration (examples, rehearsals, deployments pending further
  review).
- `tokenListReady == true` — operators have completed post-deploy review and
  explicitly approved token-list distribution.

Any other condition (file missing, invalid JSON, missing `chainId`/`token`,
raw `DeployEthereumWBTX.s.sol` deployment artifact instead of a canonical
manifest, `jq` unavailable) is also a refusal.
`manifests/example-mainnet.manifest.json` is deliberately
`productionWired: false, doNotIntegrate: true, tokenListReady: false` so it
always refuses — it is a schema/fixture example, not a real deployment
declaration.

## Usage

```sh
./gen-tokenlist.sh <manifest.json> [output.json]
```

With no `[output.json]`, the token list is printed to stdout. On refusal the
script exits nonzero and prints the reason to stderr; no file is written.

## Output shape

A standard Uniswap-style token list: `name`, `timestamp`, `version`, `tags`,
`keywords`, and one `tokens[]` entry per manifest (18 decimals, symbol
`wBTX`, name `Wrapped BTX`, the manifest's `chainId`/`token` address). Each
token entry carries an `extensions.integratorNote`:

> 1 sat = 1e10 wei (EthereumWBTX is 18-decimal, BTX is 8-decimal satoshis);
> issuance pause (`EthereumWBTX.pauseIssuance`) does not freeze existing
> transfers, it only blocks new bridge mints.

Integrators MUST read this note before assuming `pauseIssuance()` is
equivalent to a full transfer freeze. It is not. Mint pausing blocks new bridge
issuance; it does not freeze existing ERC-20 transfers.

## Testing

`gen-tokenlist_test.sh` runs `gen-tokenlist.sh` offline against the fixtures
in `samples/` and asserts:

- a fully production-wired manifest (`samples/production-ready.manifest.json`)
  succeeds and emits a token list with the expected chainId/address/decimals;
- `productionWired: false` (`samples/not-wired.manifest.json`) refuses;
- `doNotIntegrate: true` (`samples/do-not-integrate.manifest.json`) refuses
  even when `productionWired: true`;
- `tokenListReady: false` (`samples/not-tokenlist-ready.manifest.json`)
  refuses even when `productionWired: true` and `doNotIntegrate: false`;
- raw deploy artifacts (`samples/deployment-artifact.json`) refuse because
  they are not canonical manifests;
- the checked-in `../../manifests/example-mainnet.manifest.json` refuses.

Run it directly: `./gen-tokenlist_test.sh`.
