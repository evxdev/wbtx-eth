package proof

import (
	"strings"
	"testing"

	"github.com/evx/eth-wbtx-proof-producer/pkg/canonical"
	"github.com/evx/eth-wbtx-proof-producer/pkg/leaf"
)

func depositObject(t *testing.T, height uint64, blockHash string, sat uint64) canonical.Object {
	t.Helper()
	return canonical.Object{
		Kind:          canonical.KindDeposit,
		BlockHeight:   height,
		BlockHash:     blockHash,
		Txid:          "0x" + repeatHexStr("11", 31) + "aa",
		Vout:          3,
		AmountSat:     sat,
		SourceChainID: 1001,
		Recipient:     "0x" + repeatHexStr("00", 19) + "34",
	}
}

func payoutObject(t *testing.T, height uint64, blockHash string, sat uint64) canonical.Object {
	t.Helper()
	return canonical.Object{
		Kind:            canonical.KindPayout,
		BlockHeight:     height,
		BlockHash:       blockHash,
		Txid:            "0x" + repeatHexStr("22", 31) + "bb",
		Vout:            1,
		AmountSat:       sat,
		RedeemID:        42,
		DestinationHash: "0x" + repeatHexStr("33", 31) + "cc",
	}
}

func testProofDomain(t *testing.T) ProofDomain {
	t.Helper()
	return ProofDomain{
		BtxChainID:         1001,
		DestinationChainID: 31337,
		BridgeID:           77,
		BridgeAddress:      hex20Bytes(t, repeatHexStr("44", 20)),
		TokenAddress:       hex20Bytes(t, repeatHexStr("55", 20)),
		VerifierAddress:    hex20Bytes(t, repeatHexStr("66", 20)),
		ProofMode:          leaf.Keccak256([]byte("EVX_LC_V1")),
	}
}

// TestBuildBatch_MatchesAbiLeaves cross-checks LeafFor/BuildBatch against the
// SAME cast-generated vectors pkg/leaf pins (leaves_test.go /
// merkle_test.go) so the producer package's object->leaf plumbing is proven
// against the identical on-chain-verified values, not just internally
// self-consistent.
func TestBuildBatch_MatchesAbiLeaves(t *testing.T) {
	deposit := depositObject(t, 100, "0xblockA", 500000)
	payout := payoutObject(t, 101, "0xblockB", 250000)
	domain := testProofDomain(t)

	wantDepositLeaf := hex32Bytes(t, "8dfa1a75bc3f5049896c3b752ca8a50993bf8505e27144adb4186ec7d1d1f31c")
	wantPayoutLeaf := hex32Bytes(t, "961b00f946146379b07f5ccd7dfaa734bb4eaa09132284e9dd365b2f56681d5d")
	wantRoot := hex32Bytes(t, "62987e1c8de50f60a4869149f99d134a7ff667cfe034447ac2a5795c82aa74d0")

	depositLeaf, err := LeafFor(deposit, domain)
	if err != nil {
		t.Fatalf("LeafFor(deposit): %v", err)
	}
	if depositLeaf != wantDepositLeaf {
		t.Fatalf("deposit leaf = %x, want %x", depositLeaf, wantDepositLeaf)
	}
	payoutLeaf, err := LeafFor(payout, domain)
	if err != nil {
		t.Fatalf("LeafFor(payout): %v", err)
	}
	if payoutLeaf != wantPayoutLeaf {
		t.Fatalf("payout leaf = %x, want %x", payoutLeaf, wantPayoutLeaf)
	}

	batch, err := BuildBatch(5, []canonical.Object{deposit, payout}, domain)
	if err != nil {
		t.Fatalf("BuildBatch: %v", err)
	}
	if batch.Root != wantRoot {
		t.Fatalf("batch root = %x, want %x", batch.Root, wantRoot)
	}

	depositProof, ok := batch.ProofFor(deposit)
	if !ok || len(depositProof) != 1 || depositProof[0] != payoutLeaf {
		t.Fatalf("deposit proof = %x ok=%v, want [payoutLeaf]", depositProof, ok)
	}
	if !leaf.VerifyProof(depositProof, batch.Root, depositLeaf) {
		t.Fatal("deposit proof does not verify against batch root")
	}

	payoutProof, ok := batch.ProofFor(payout)
	if !ok || len(payoutProof) != 1 || payoutProof[0] != depositLeaf {
		t.Fatalf("payout proof = %x ok=%v, want [depositLeaf]", payoutProof, ok)
	}
	if !leaf.VerifyProof(payoutProof, batch.Root, payoutLeaf) {
		t.Fatal("payout proof does not verify against batch root")
	}
}

func TestLeafFor_PayoutDerivesDestinationHashFromScriptPubKey(t *testing.T) {
	script := "0x5220" + strings.Repeat("11", 32)
	hash, err := canonical.DestinationHashFromScriptPubKey(script)
	if err != nil {
		t.Fatalf("DestinationHashFromScriptPubKey: %v", err)
	}

	explicit := payoutObject(t, 101, "0xblockB", 250000)
	explicit.DestinationHash = hash
	derived := explicit
	derived.DestinationHash = ""
	derived.DestinationScriptPubKey = script

	domain := testProofDomain(t)
	explicitLeaf, err := LeafFor(explicit, domain)
	if err != nil {
		t.Fatalf("LeafFor(explicit): %v", err)
	}
	derivedLeaf, err := LeafFor(derived, domain)
	if err != nil {
		t.Fatalf("LeafFor(derived): %v", err)
	}
	if derivedLeaf != explicitLeaf {
		t.Fatalf("derived payout leaf = %x, want explicit hash leaf %x", derivedLeaf, explicitLeaf)
	}

	mismatch := derived
	mismatch.DestinationHash = "0x" + repeatHexStr("22", 32)
	if _, err := LeafFor(mismatch, domain); err == nil {
		t.Fatal("expected LeafFor to reject destinationHash not derived from destinationScriptPubKey")
	}
}

// TestBuildBatch_RejectsMalformedObject asserts BuildBatch fails closed (no
// root/proofs produced) when one object in the batch is malformed.
func TestBuildBatch_RejectsMalformedObject(t *testing.T) {
	bad := depositObject(t, 100, "0xblockA", 0) // amountSat == 0
	if _, err := BuildBatch(5, []canonical.Object{bad}, testProofDomain(t)); err == nil {
		t.Fatal("expected BuildBatch to reject a malformed object")
	}
}

func TestBuildBatch_RejectsDepositSourceChainMismatch(t *testing.T) {
	deposit := depositObject(t, 100, "0xblockA", 500000)
	deposit.SourceChainID = 9999
	if _, err := BuildBatch(5, []canonical.Object{deposit}, testProofDomain(t)); err == nil {
		t.Fatal("expected BuildBatch to reject deposit sourceChainId mismatch")
	}
}

// TestBuildBatch_ProofFor_UnknownObject asserts ProofFor reports ok=false for
// an object that was never part of the batch.
func TestBuildBatch_ProofFor_UnknownObject(t *testing.T) {
	deposit := depositObject(t, 100, "0xblockA", 500000)
	batch, err := BuildBatch(5, []canonical.Object{deposit}, testProofDomain(t))
	if err != nil {
		t.Fatalf("BuildBatch: %v", err)
	}
	other := depositObject(t, 200, "0xblockC", 999)
	if _, ok := batch.ProofFor(other); ok {
		t.Fatal("expected ProofFor to report ok=false for an object outside the batch")
	}
}
