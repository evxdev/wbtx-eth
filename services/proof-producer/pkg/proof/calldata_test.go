package proof

import (
	"encoding/hex"
	"testing"

	"github.com/evx/eth-wbtx-proof-producer/pkg/leaf"
)

// TestSelectors_CastVectors pins the function selectors this package
// computes against `cast sig` (foundry 1.7.1):
//
//	cast sig "mint((uint64,bytes32,uint32,address,uint64,uint64,uint256,bytes32),bytes)"  -> 0x2b3b98db
//	cast sig "fulfillRedeem(uint256,bytes32,uint32,uint64,bytes32,bytes)"                  -> 0x7d8916e3
//	cast sig "latestHeight()"                                                              -> 0xe405bbc3
//	cast sig "bridge()"                                                                    -> 0xe78cea92
//	cast sig "lightClient()"                                                               -> 0xb5700e68
//	cast sig "checkpointRoot(uint64)"                                                      -> 0x14a553db
func TestSelectors_CastVectors(t *testing.T) {
	cases := []struct {
		name string
		got  [4]byte
		want string
	}{
		{"mint", mintSelector, "2b3b98db"},
		{"fulfillRedeem", fulfillRedeemSelector, "7d8916e3"},
		{"latestHeight", latestHeightSelector, "e405bbc3"},
		{"verifier bridge", verifierBridgeSelector, "e78cea92"},
		{"lightClient", lightClientSelector, "b5700e68"},
		{"checkpointRoot", checkpointRootSelector, "14a553db"},
	}
	for _, c := range cases {
		if hex.EncodeToString(c.got[:]) != c.want {
			t.Errorf("%s selector = %x, want %s", c.name, c.got, c.want)
		}
	}
}

// TestEncodeMintCalldata_Layout builds the expected calldata independently
// (via the same abi primitives, but assembled by hand here rather than via
// EncodeMintCalldata) to pin the ARGUMENT ORDER/WIRING of EncodeMintCalldata
// — i.e. that it feeds MintParams's 8 fields, then the proof bytes, to
// EncodeCall in exactly the order EthereumWBTXBridge.mint expects.
func TestEncodeMintCalldata_Layout(t *testing.T) {
	p := MintParams{
		SourceChainID:      1001,
		SourceTxid:         hex32Bytes(t, repeatHexStr("11", 31)+"aa"),
		SourceVout:         3,
		To:                 hex20Bytes(t, repeatHexStr("00", 19)+"34"),
		AmountSat:          500000,
		Expiry:             1999999999,
		DestinationChainID: 31337,
		ProofMode:          leaf.Keccak256([]byte("EVX_LC_V1")),
	}
	checkpointHeight := uint64(7)
	merkleProof := [][32]byte{hex32Bytes(t, repeatHexStr("22", 31)+"bb")}

	got := EncodeMintCalldata(p, checkpointHeight, merkleProof)

	wantProof := leaf.EncodeTuple([]leaf.Arg{
		leaf.StaticUint64(p.SourceChainID),
		leaf.StaticBytes32(p.SourceTxid),
		leaf.StaticUint32(p.SourceVout),
		leaf.StaticAddress(p.To),
		leaf.StaticUint64(p.AmountSat),
		leaf.StaticUint64(p.Expiry),
		leaf.StaticUint64(p.DestinationChainID),
		leaf.StaticBytes32(p.ProofMode),
		leaf.StaticUint64(checkpointHeight),
		leaf.DynBytes32Array(merkleProof),
	})
	want := append([]byte{}, mintSelector[:]...)
	want = append(want, leaf.EncodeTuple([]leaf.Arg{
		leaf.StaticUint64(p.SourceChainID),
		leaf.StaticBytes32(p.SourceTxid),
		leaf.StaticUint32(p.SourceVout),
		leaf.StaticAddress(p.To),
		leaf.StaticUint64(p.AmountSat),
		leaf.StaticUint64(p.Expiry),
		leaf.StaticUint64(p.DestinationChainID),
		leaf.StaticBytes32(p.ProofMode),
		leaf.DynBytes(wantProof),
	})...)

	if hex.EncodeToString(got) != hex.EncodeToString(want) {
		t.Fatalf("EncodeMintCalldata mismatch:\n got=%x\nwant=%x", got, want)
	}
}

func TestEncodeFulfillRedeemCalldata_Layout(t *testing.T) {
	redeemID := uint64(42)
	btxTxid := hex32Bytes(t, repeatHexStr("22", 31)+"bb")
	vout := uint32(1)
	expiry := uint64(1999999999)
	proofMode := leaf.Keccak256([]byte("EVX_LC_V1"))
	checkpointHeight := uint64(9)
	merkleProof := [][32]byte{hex32Bytes(t, repeatHexStr("33", 31)+"cc")}

	got := EncodeFulfillRedeemCalldata(redeemID, btxTxid, vout, expiry, proofMode, checkpointHeight, merkleProof)

	wantProof := leaf.EncodeTuple([]leaf.Arg{
		leaf.StaticUint64(redeemID),
		leaf.StaticBytes32(btxTxid),
		leaf.StaticUint32(vout),
		leaf.StaticUint64(expiry),
		leaf.StaticUint64(checkpointHeight),
		leaf.DynBytes32Array(merkleProof),
	})
	want := append([]byte{}, fulfillRedeemSelector[:]...)
	want = append(want, leaf.EncodeTuple([]leaf.Arg{
		leaf.StaticUint64(redeemID),
		leaf.StaticBytes32(btxTxid),
		leaf.StaticUint32(vout),
		leaf.StaticUint64(expiry),
		leaf.StaticBytes32(proofMode),
		leaf.DynBytes(wantProof),
	})...)

	if hex.EncodeToString(got) != hex.EncodeToString(want) {
		t.Fatalf("EncodeFulfillRedeemCalldata mismatch:\n got=%x\nwant=%x", got, want)
	}
}

func TestParseHexHelpers(t *testing.T) {
	if _, err := parseBytes32("0xzz"); err == nil {
		t.Fatal("expected error for invalid hex")
	}
	if _, err := parseBytes32("0x1234"); err == nil {
		t.Fatal("expected error for wrong-length bytes32")
	}
	if _, err := parseAddress("0x1234"); err == nil {
		t.Fatal("expected error for wrong-length address")
	}
	b32, err := parseBytes32("0x" + repeatHexStr("ab", 32))
	if err != nil || hex.EncodeToString(b32[:]) != repeatHexStr("ab", 32) {
		t.Fatalf("parseBytes32 roundtrip failed: %x, err=%v", b32, err)
	}
	addr, err := parseAddress(repeatHexStr("cd", 20)) // no 0x prefix
	if err != nil || hex.EncodeToString(addr[:]) != repeatHexStr("cd", 20) {
		t.Fatalf("parseAddress roundtrip failed: %x, err=%v", addr, err)
	}
}

// -- test helpers shared with engine_test.go / batch_test.go --

func hex32Bytes(t *testing.T, s string) [32]byte {
	t.Helper()
	b, err := hex.DecodeString(s)
	if err != nil || len(b) != 32 {
		t.Fatalf("hex32Bytes(%q): %v", s, err)
	}
	var out [32]byte
	copy(out[:], b)
	return out
}

func hex20Bytes(t *testing.T, s string) [20]byte {
	t.Helper()
	b, err := hex.DecodeString(s)
	if err != nil || len(b) != 20 {
		t.Fatalf("hex20Bytes(%q): %v", s, err)
	}
	var out [20]byte
	copy(out[:], b)
	return out
}

func repeatHexStr(pair string, n int) string {
	out := make([]byte, 0, len(pair)*n)
	for i := 0; i < n; i++ {
		out = append(out, pair...)
	}
	return string(out)
}
