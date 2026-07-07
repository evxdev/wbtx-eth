package leaf

import "testing"

// TestTree_TwoLeaf_SortedPair pins BuildTree's 2-leaf root against the same
// deposit/payout leaf pair TestDepositLeaf_CastVector / TestPayoutLeaf_CastVector
// pin, combined with the sorted-pair rule
// (Hashes.commutativeKeccak256(depositLeaf, payoutLeaf) on the Solidity side —
// see SmokeEthereumWBTX.s.sol._runEvxLcLeg). Regenerated with:
//
//	A=73cd8fb582bee1170638f3d9b1d3d4a6a75a7d17a2eb0fc0384eed24975956e4 (deposit)
//	B=6f214bd3d8fd868af51187f3e5ca9383a1b10c2e6253852a1005aed66150c63b (payout)
//	cast keccak 0x${B}${A}   # B < A, so B is the min and comes first
//
// which produced 0x2e6bd33be2ce3e4ddda697126ea3261743d7433204c699db6b567d5ca459d999.
func TestTree_TwoLeaf_SortedPair(t *testing.T) {
	deposit := hex32("73cd8fb582bee1170638f3d9b1d3d4a6a75a7d17a2eb0fc0384eed24975956e4")
	payout := hex32("6f214bd3d8fd868af51187f3e5ca9383a1b10c2e6253852a1005aed66150c63b")

	tree := BuildTree([][32]byte{deposit, payout})
	want := hex32("2e6bd33be2ce3e4ddda697126ea3261743d7433204c699db6b567d5ca459d999")
	if got := tree.Root(); got != want {
		t.Fatalf("root mismatch: got %x want %x", got, want)
	}

	depositProof := tree.Proof(0)
	if len(depositProof) != 1 || depositProof[0] != payout {
		t.Fatalf("deposit proof = %x, want [payout]", depositProof)
	}
	if !VerifyProof(depositProof, tree.Root(), deposit) {
		t.Fatalf("deposit proof failed to verify against root")
	}

	payoutProof := tree.Proof(1)
	if len(payoutProof) != 1 || payoutProof[0] != deposit {
		t.Fatalf("payout proof = %x, want [deposit]", payoutProof)
	}
	if !VerifyProof(payoutProof, tree.Root(), payout) {
		t.Fatalf("payout proof failed to verify against root")
	}
}

// TestTree_SingleLeaf covers the degenerate 1-leaf case: root == the leaf,
// empty proof, self-verifying.
func TestTree_SingleLeaf(t *testing.T) {
	l := hex32(repeatHex("11", 32))
	tree := BuildTree([][32]byte{l})
	if tree.Root() != l {
		t.Fatalf("single-leaf root = %x, want %x", tree.Root(), l)
	}
	proof := tree.Proof(0)
	if len(proof) != 0 {
		t.Fatalf("single-leaf proof = %x, want empty", proof)
	}
	if !VerifyProof(proof, tree.Root(), l) {
		t.Fatalf("single-leaf proof failed to verify")
	}
}

// TestTree_OddPromotion covers a 3-leaf tree where the last leaf at the leaf
// level has no sibling and is promoted unchanged.
func TestTree_OddPromotion(t *testing.T) {
	a := Keccak256([]byte("a"))
	b := Keccak256([]byte("b"))
	c := Keccak256([]byte("c"))
	tree := BuildTree([][32]byte{a, b, c})
	for i, leaf := range [][32]byte{a, b, c} {
		proof := tree.Proof(i)
		if !VerifyProof(proof, tree.Root(), leaf) {
			t.Fatalf("leaf %d proof failed to verify (proof=%x root=%x)", i, proof, tree.Root())
		}
	}
}
