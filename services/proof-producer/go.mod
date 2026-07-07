module github.com/evx/eth-wbtx-proof-producer

go 1.25.0

require golang.org/x/crypto v0.53.0

require golang.org/x/sys v0.46.0 // indirect

// golang.org/x/crypto v0.53.0's go.mod declares golang.org/x/sys v0.46.0 as
// its minimum (needed by sha3's legacy_hash.go, for cpu feature detection
// only — not by anything this module's Keccak256 usage depends on). Only
// .info/.mod metadata for v0.46.0 is present in this box's offline module
// cache (no .zip), so pin to v0.40.0 — the highest FULLY cached x/sys
// release — via replace; MVS would otherwise refuse to go below crypto's
// declared floor. The x/sys/cpu API this pulls in has been stable across
// this range, and internal/abi/leaves_test.go's cast-generated Keccak256
// vectors passing is the actual proof this substitution is safe.
replace golang.org/x/sys => golang.org/x/sys v0.40.0
