// Package manifest loads and validates the lite bridge's single deployment
// manifest (LITE-STANDALONE-BRIDGE-SPEC.md §15): the source of truth every
// daemon (watcher, releaser, validator, aggregator, emitter, reporter) reads
// at startup, and refuses to start against if it does not match the
// manifest's own codehash pin (THREAT-MODEL-PREIMPL.md P0-15: "Manifest
// pins unique bridgeId/validatorSetId/chainIds/addresses; every service
// refuses to start on manifest/codehash mismatch").
package manifest

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"strings"

	"github.com/BurntSushi/toml"
)

// Chains pins the two chain identities the bridge proofs bind into every
// leaf.
type Chains struct {
	EthereumChainID uint64 `toml:"ethereum_chain_id"`
	BtxChainID      uint64 `toml:"btx_chain_id"`
}

// Bridge pins the deployed contract addresses and the proof mode this
// manifest's off-chain services operate against.
type Bridge struct {
	BridgeID         string `toml:"bridge_id"`
	Token            string `toml:"token"`
	Bridge           string `toml:"bridge"`
	OutpointRegistry string `toml:"outpoint_registry"`
	EVXVerifier      string `toml:"evx_verifier"`
	LightClient      string `toml:"light_client"`
	ReserveGate      string `toml:"reserve_gate"`
	ProofMode        string `toml:"proof_mode"`
}

// Settlement is the optional WBTXSettlement companion-contract block. It is
// additive: Enabled=false (the default) means no lite-bridge service reads
// the rest of this block, matching ARCHITECTURE.md's B11/B12 scope note
// that settlement indexing is a separate, deferred lane in this build.
type Settlement struct {
	Enabled              bool     `toml:"enabled"`
	Contract             string   `toml:"contract"`
	AllowedCounterAssets []string `toml:"allowed_counter_assets"`
}

// BTX configures the BTX-chain RPC endpoint and confirmation policy.
type BTX struct {
	RPCURL       string `toml:"rpc_url"`
	RPCUser      string `toml:"rpc_user"`
	RPCPassword  string `toml:"rpc_password"`
	VaultAddress string `toml:"vault_address"`
	WalletName   string `toml:"wallet_name"`
	// HRP is the bech32/bech32m human-readable prefix BTX addresses use
	// (internal/btxscript) -- "bcrt"/"tb"/"bc" for a Bitcoin-Core-compatible
	// regtest/testnet/mainnet BTX deployment. Defaults to "bcrt" if empty
	// (local/regtest pilot).
	HRP                    string `toml:"hrp"`
	MinConfirmations       uint64 `toml:"min_confirmations"`
	PayoutMinConfirmations uint64 `toml:"payout_min_confirmations"`
}

// Ethereum configures the Ethereum RPC endpoint and confirmation policy.
type Ethereum struct {
	RPCURL           string `toml:"rpc_url"`
	MinConfirmations uint64 `toml:"min_confirmations"`
}

// Validators pins the standalone bridge validator set identity and quorum
// threshold (LITE-SPEC §14.1: recommended floor(2N/3)+1, never 1-of-N or
// 2-of-N outside local development — enforced by Validate below).
type Validators struct {
	ValidatorSetID uint64   `toml:"validator_set_id"`
	Threshold      uint64   `toml:"threshold"`
	Addresses      []string `toml:"addresses"`
}

// Limits pins the pilot's operational caps (LITE-SPEC §14.5).
type Limits struct {
	PerMintCapSat           uint64 `toml:"per_mint_cap_sat"`
	DailyMintCapSat         uint64 `toml:"daily_mint_cap_sat"`
	RedeemDustSat           uint64 `toml:"redeem_dust_sat"`
	RefundDelaySeconds      uint64 `toml:"refund_delay_seconds"`
	MaxCheckpointAgeSeconds uint64 `toml:"max_checkpoint_age_seconds"`
}

// Ops configures shared operational surface (metrics/logging) every daemon
// exposes identically (LITE-SPEC §7.13, ARCHITECTURE.md "every daemon:
// structured JSON logs, /healthz, /metrics").
type Ops struct {
	MetricsAddr string `toml:"metrics_addr"`
	LogFormat   string `toml:"log_format"`
}

// Manifest is the full deployment manifest, LITE-STANDALONE-BRIDGE-SPEC.md
// §15's TOML shape.
type Manifest struct {
	Chains     Chains     `toml:"chains"`
	Bridge     Bridge     `toml:"bridge"`
	Settlement Settlement `toml:"settlement"`
	BTX        BTX        `toml:"btx"`
	Ethereum   Ethereum   `toml:"ethereum"`
	Validators Validators `toml:"validators"`
	Limits     Limits     `toml:"limits"`
	Ops        Ops        `toml:"ops"`
}

// Load parses a TOML manifest file. It does NOT validate — call Validate
// separately (every caller MUST validate before using a Manifest; Load
// alone is not enough to trust the result, matching the "refuse to start"
// posture every daemon needs).
func Load(path string) (*Manifest, error) {
	var m Manifest
	if _, err := toml.DecodeFile(path, &m); err != nil {
		return nil, fmt.Errorf("manifest: decode %q: %w", path, err)
	}
	return &m, nil
}

// Validate fail-closes on any manifest that is missing an identity field a
// P0 mitigation depends on, or that configures an unsafe validator quorum.
func (m *Manifest) Validate() error {
	if m.Chains.EthereumChainID == 0 {
		return fmt.Errorf("manifest: chains.ethereum_chain_id is required")
	}
	if m.Chains.BtxChainID == 0 {
		return fmt.Errorf("manifest: chains.btx_chain_id is required")
	}
	for name, v := range map[string]string{
		"bridge.bridge_id":         m.Bridge.BridgeID,
		"bridge.token":             m.Bridge.Token,
		"bridge.bridge":            m.Bridge.Bridge,
		"bridge.outpoint_registry": m.Bridge.OutpointRegistry,
		"bridge.evx_verifier":      m.Bridge.EVXVerifier,
		"bridge.light_client":      m.Bridge.LightClient,
		"bridge.reserve_gate":      m.Bridge.ReserveGate,
		"bridge.proof_mode":        m.Bridge.ProofMode,
	} {
		if strings.TrimSpace(v) == "" {
			return fmt.Errorf("manifest: %s is required", name)
		}
	}
	if m.Validators.ValidatorSetID == 0 {
		return fmt.Errorf("manifest: validators.validator_set_id is required")
	}
	if len(m.Validators.Addresses) == 0 {
		return fmt.Errorf("manifest: validators.addresses must be non-empty")
	}
	n := uint64(len(m.Validators.Addresses))
	minQuorum := n*2/3 + 1
	if m.Validators.Threshold < minQuorum {
		return fmt.Errorf(
			"manifest: validators.threshold=%d is below the floor(2N/3)+1=%d safe quorum for N=%d validators (LITE-SPEC §14.1)",
			m.Validators.Threshold, minQuorum, n,
		)
	}
	if m.Validators.Threshold > n {
		return fmt.Errorf("manifest: validators.threshold=%d exceeds validator count=%d", m.Validators.Threshold, n)
	}
	if m.BTX.RPCURL == "" {
		return fmt.Errorf("manifest: btx.rpc_url is required")
	}
	if m.BTX.VaultAddress == "" {
		return fmt.Errorf("manifest: btx.vault_address is required")
	}
	if m.Ethereum.RPCURL == "" {
		return fmt.Errorf("manifest: ethereum.rpc_url is required")
	}
	if m.Settlement.Enabled && strings.TrimSpace(m.Settlement.Contract) == "" {
		return fmt.Errorf("manifest: settlement.enabled=true requires settlement.contract")
	}
	if m.Limits.MaxCheckpointAgeSeconds == 0 {
		return fmt.Errorf("manifest: limits.max_checkpoint_age_seconds is required (0 would never expire a stale checkpoint)")
	}
	return nil
}

// CodeHash returns a stable sha256 digest over the manifest's
// identity-critical fields: chain IDs, bridge/verifier/token/light-client
// addresses, bridgeId, proof mode, and validator set ID/threshold/
// addresses. It deliberately excludes operational-only fields (RPC URLs,
// metrics address, log format) so rotating an RPC endpoint does not require
// republishing a new pinned codehash to every operator, while any change to
// the bridge's TRUST identity does.
//
// Every daemon (see cmd/*/main.go across this module) takes a
// --manifest-codehash flag and calls VerifyCodeHash before doing anything
// else — an operator who deploys a new bridge/verifier/validator-set
// config must explicitly re-pin every daemon's expected codehash, so a
// stale or tampered manifest can never be silently accepted (P0-15).
func (m *Manifest) CodeHash() [32]byte {
	// A plain JSON encoding of a canonical, explicitly-constructed struct
	// (field order fixed by the struct definition, not map iteration) gives
	// a deterministic byte layout without needing a bespoke encoder.
	type identity struct {
		EthereumChainID  uint64
		BtxChainID       uint64
		BridgeID         string
		Token            string
		Bridge           string
		OutpointRegistry string
		EVXVerifier      string
		LightClient      string
		ReserveGate      string
		ProofMode        string
		ValidatorSetID   uint64
		Threshold        uint64
		ValidatorAddrs   []string
		// VaultAddress (X-3, wBTX two-product reserve reconciliation): the BTX
		// custody vault reservereporter.Reporter scans via scantxoutset. This
		// was PREVIOUSLY EXCLUDED from the codehash, so a compromised or
		// mis-edited manifest could repoint scantxoutset at ANY script
		// (including a NATIVE-side custody script) with no detectable change
		// to the pinned identity -- every daemon would happily start against
		// it. Pinning it here means changing the vault address changes the
		// codehash, so every daemon (manifest.LoadAndVerify) refuses to start
		// against a manifest whose vault was silently repointed.
		VaultAddress string
	}
	addrs := append([]string(nil), m.Validators.Addresses...)
	id := identity{
		EthereumChainID:  m.Chains.EthereumChainID,
		BtxChainID:       m.Chains.BtxChainID,
		BridgeID:         normalizeHex(m.Bridge.BridgeID),
		Token:            normalizeHex(m.Bridge.Token),
		Bridge:           normalizeHex(m.Bridge.Bridge),
		OutpointRegistry: normalizeHex(m.Bridge.OutpointRegistry),
		EVXVerifier:      normalizeHex(m.Bridge.EVXVerifier),
		LightClient:      normalizeHex(m.Bridge.LightClient),
		ReserveGate:      normalizeHex(m.Bridge.ReserveGate),
		ProofMode:        normalizeHex(m.Bridge.ProofMode),
		ValidatorSetID:   m.Validators.ValidatorSetID,
		Threshold:        m.Validators.Threshold,
		ValidatorAddrs:   normalizeHexSlice(addrs),
		VaultAddress:     normalizeAddr(m.BTX.VaultAddress),
	}
	b, err := json.Marshal(id)
	if err != nil {
		// json.Marshal on a struct of strings/uint64/[]string cannot fail.
		panic(fmt.Sprintf("manifest: unreachable json.Marshal error: %v", err))
	}
	return sha256.Sum256(b)
}

// CodeHashHex returns CodeHash as a lowercase "0x"-prefixed hex string.
func (m *Manifest) CodeHashHex() string {
	h := m.CodeHash()
	return "0x" + hex.EncodeToString(h[:])
}

// VerifyCodeHash returns an error (fail-closed) if this manifest's computed
// CodeHash does not equal expectedHex (a "0x"-prefixed or bare hex string).
// Every daemon MUST call this before starting any watcher/RPC/signing loop.
func (m *Manifest) VerifyCodeHash(expectedHex string) error {
	expectedHex = normalizeHex(expectedHex)
	got := normalizeHex(m.CodeHashHex())
	if !strings.EqualFold(got, expectedHex) {
		return fmt.Errorf(
			"manifest: codehash mismatch: manifest computes %s but caller expected %s — refusing to start (P0-15)",
			got, expectedHex,
		)
	}
	return nil
}

// LoadAndVerify loads path, validates it, and verifies its codehash against
// expectedCodeHashHex in one call — the standard startup sequence every
// lite-bridge daemon should use.
func LoadAndVerify(path string, expectedCodeHashHex string) (*Manifest, error) {
	m, err := Load(path)
	if err != nil {
		return nil, err
	}
	if err := m.Validate(); err != nil {
		return nil, err
	}
	if err := m.VerifyCodeHash(expectedCodeHashHex); err != nil {
		return nil, err
	}
	return m, nil
}

func normalizeHex(s string) string {
	s = strings.TrimSpace(s)
	s = strings.TrimPrefix(s, "0x")
	s = strings.TrimPrefix(s, "0X")
	return strings.ToLower(s)
}

// normalizeAddr canonicalizes a BTX bech32/bech32m address for the codehash:
// trims whitespace and lowercases it (bech32/bech32m are explicitly
// case-insensitive per BIP-173/BIP-350, with lowercase the canonical
// encoding), so rotating between an all-lowercase and mixed-case encoding of
// the SAME address never spuriously changes the codehash. Unlike
// normalizeHex, it does NOT strip a "0x" prefix -- BTX addresses are not hex.
func normalizeAddr(s string) string {
	return strings.ToLower(strings.TrimSpace(s))
}

func normalizeHexSlice(ss []string) []string {
	out := make([]string, len(ss))
	for i, s := range ss {
		out[i] = normalizeHex(s)
	}
	return out
}
