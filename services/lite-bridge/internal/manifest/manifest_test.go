package manifest

import (
	"strings"
	"testing"
)

func loadTestManifest(t *testing.T) *Manifest {
	t.Helper()
	m, err := Load("testdata/lite.toml")
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	return m
}

func TestLoadAndValidate(t *testing.T) {
	m := loadTestManifest(t)
	if err := m.Validate(); err != nil {
		t.Fatalf("Validate: %v", err)
	}
	if m.Chains.EthereumChainID != 31337 {
		t.Fatalf("EthereumChainID = %d, want 31337", m.Chains.EthereumChainID)
	}
	if m.Validators.Threshold != 4 || len(m.Validators.Addresses) != 5 {
		t.Fatalf("validators = %+v", m.Validators)
	}
}

func TestValidate_RejectsUnsafeQuorum(t *testing.T) {
	m := loadTestManifest(t)
	m.Validators.Threshold = 2 // 2-of-5 is below floor(2*5/3)+1=4
	if err := m.Validate(); err == nil {
		t.Fatalf("Validate: expected rejection of an unsafe 2-of-5 quorum")
	}
}

func TestValidate_RejectsThresholdAboveN(t *testing.T) {
	m := loadTestManifest(t)
	m.Validators.Threshold = 6
	if err := m.Validate(); err == nil {
		t.Fatalf("Validate: expected rejection of threshold > validator count")
	}
}

func TestValidate_RejectsMissingIdentityFields(t *testing.T) {
	cases := []func(*Manifest){
		func(m *Manifest) { m.Chains.EthereumChainID = 0 },
		func(m *Manifest) { m.Chains.BtxChainID = 0 },
		func(m *Manifest) { m.Bridge.BridgeID = "" },
		func(m *Manifest) { m.Bridge.Bridge = "" },
		func(m *Manifest) { m.Bridge.EVXVerifier = "" },
		func(m *Manifest) { m.Validators.ValidatorSetID = 0 },
		func(m *Manifest) { m.Validators.Addresses = nil },
		func(m *Manifest) { m.BTX.RPCURL = "" },
		func(m *Manifest) { m.BTX.VaultAddress = "" },
		func(m *Manifest) { m.Ethereum.RPCURL = "" },
		func(m *Manifest) { m.Limits.MaxCheckpointAgeSeconds = 0 },
	}
	for i, mutate := range cases {
		m := loadTestManifest(t)
		mutate(m)
		if err := m.Validate(); err == nil {
			t.Fatalf("case %d: expected Validate to reject the mutated manifest", i)
		}
	}
}

func TestValidate_RejectsEnabledSettlementWithoutContract(t *testing.T) {
	m := loadTestManifest(t)
	m.Settlement.Enabled = true
	m.Settlement.Contract = ""
	if err := m.Validate(); err == nil {
		t.Fatalf("Validate: expected rejection of settlement.enabled=true with no contract")
	}
}

func TestCodeHash_DeterministicAndSensitiveToIdentity(t *testing.T) {
	m1 := loadTestManifest(t)
	m2 := loadTestManifest(t)
	if m1.CodeHashHex() != m2.CodeHashHex() {
		t.Fatalf("CodeHash: two loads of the same manifest must hash identically")
	}
	if !strings.HasPrefix(m1.CodeHashHex(), "0x") || len(m1.CodeHashHex()) != 66 {
		t.Fatalf("CodeHashHex format = %q, want 0x + 64 hex chars", m1.CodeHashHex())
	}

	m3 := loadTestManifest(t)
	m3.Bridge.Bridge = "0x9999999999999999999999999999999999999999"
	if m3.CodeHashHex() == m1.CodeHashHex() {
		t.Fatalf("CodeHash: changing bridge.bridge must change the codehash")
	}

	m4 := loadTestManifest(t)
	m4.Validators.Threshold = 5
	m4.Validators.Addresses = append(m4.Validators.Addresses, "0x7777777777777777777777777777777777777777")
	if m4.CodeHashHex() == m1.CodeHashHex() {
		t.Fatalf("CodeHash: changing validator set must change the codehash")
	}
}

// TestCodeHash_SensitiveToVaultAddress is X-3 (wBTX two-product reserve
// reconciliation): btx.vault_address was PREVIOUSLY EXCLUDED from the
// codehash, so silently repointing scantxoutset at a different (e.g. NATIVE
// custody) script produced no detectable identity change -- every daemon
// would happily start against the tampered manifest. This proves the fix.
func TestCodeHash_SensitiveToVaultAddress(t *testing.T) {
	m1 := loadTestManifest(t)
	m2 := loadTestManifest(t)
	m2.BTX.VaultAddress = "bcrt1qSomeOtherVaultAddressEntirely"
	if m1.CodeHashHex() == m2.CodeHashHex() {
		t.Fatalf("CodeHash: changing btx.vault_address must change the codehash (X-3 manifest fix)")
	}

	// A daemon pinned to m1's codehash must refuse to start against m2.
	if err := m2.VerifyCodeHash(m1.CodeHashHex()); err == nil {
		t.Fatalf("VerifyCodeHash: expected refusal to start with a repointed vault address")
	}
}

// TestCodeHash_VaultAddressIsCaseInsensitive: bech32/bech32m addresses are
// case-insensitive (BIP-173/BIP-350); rotating case alone must not change
// the codehash (mirrors the existing hex-address normalization behavior).
func TestCodeHash_VaultAddressIsCaseInsensitive(t *testing.T) {
	m1 := loadTestManifest(t)
	m2 := loadTestManifest(t)
	m2.BTX.VaultAddress = strings.ToUpper(m1.BTX.VaultAddress)
	if m1.CodeHashHex() != m2.CodeHashHex() {
		t.Fatalf("CodeHash: vault address case must not affect the codehash")
	}
}

func TestCodeHash_InsensitiveToOperationalFields(t *testing.T) {
	m1 := loadTestManifest(t)
	m2 := loadTestManifest(t)
	m2.Ethereum.RPCURL = "https://some-other-rpc.example.com"
	m2.BTX.RPCURL = "http://a-different-btxd:18443"
	m2.Ops.MetricsAddr = "0.0.0.0:9999"
	if m1.CodeHashHex() != m2.CodeHashHex() {
		t.Fatalf("CodeHash: rotating operational-only fields must NOT change the codehash")
	}
}

func TestVerifyCodeHash(t *testing.T) {
	m := loadTestManifest(t)
	good := m.CodeHashHex()
	if err := m.VerifyCodeHash(good); err != nil {
		t.Fatalf("VerifyCodeHash(matching): %v", err)
	}
	// case/prefix-insensitive comparison.
	if err := m.VerifyCodeHash(strings.ToUpper(strings.TrimPrefix(good, "0x"))); err != nil {
		t.Fatalf("VerifyCodeHash(matching, bare upper-hex): %v", err)
	}
	if err := m.VerifyCodeHash("0xdeadbeef"); err == nil {
		t.Fatalf("VerifyCodeHash: expected mismatch rejection")
	}
}

func TestLoadAndVerify(t *testing.T) {
	m := loadTestManifest(t)
	good := m.CodeHashHex()
	if _, err := LoadAndVerify("testdata/lite.toml", good); err != nil {
		t.Fatalf("LoadAndVerify(good): %v", err)
	}
	if _, err := LoadAndVerify("testdata/lite.toml", "0xdeadbeef"); err == nil {
		t.Fatalf("LoadAndVerify: expected refusal to start on codehash mismatch")
	}
	if _, err := LoadAndVerify("testdata/does-not-exist.toml", good); err == nil {
		t.Fatalf("LoadAndVerify: expected error for a missing manifest file")
	}
}
