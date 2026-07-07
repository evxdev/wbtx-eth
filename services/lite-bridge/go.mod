module github.com/evx/eth-wbtx-lite-bridge

go 1.25.0

require (
	github.com/BurntSushi/toml v1.4.0
	github.com/decred/dcrd/dcrec/secp256k1/v4 v4.0.1
	github.com/evx/eth-wbtx-proof-producer v0.0.0-00010101000000-000000000000
)

require (
	golang.org/x/crypto v0.53.0 // indirect
	golang.org/x/sys v0.46.0 // indirect
)

replace github.com/evx/eth-wbtx-proof-producer => ../proof-producer

// Same offline module-cache constraint as proof-producer/go.mod: only
// .info/.mod metadata for golang.org/x/sys v0.46.0 is cached (no .zip) on
// this box, so pin to the highest FULLY cached release via replace.
replace golang.org/x/sys => golang.org/x/sys v0.40.0
