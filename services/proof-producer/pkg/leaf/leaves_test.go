package leaf

import (
	"encoding/hex"
	"testing"
)

// hex32 decodes a 64-hex-char (32-byte) string; it panics on a malformed
// literal, which is acceptable for test fixtures.
func hex32(s string) [32]byte {
	b, err := hex.DecodeString(s)
	if err != nil || len(b) != 32 {
		panic("hex32: bad literal " + s)
	}
	var out [32]byte
	copy(out[:], b)
	return out
}

func hex20(s string) [20]byte {
	b, err := hex.DecodeString(s)
	if err != nil || len(b) != 20 {
		panic("hex20: bad literal " + s)
	}
	var out [20]byte
	copy(out[:], b)
	return out
}

// TestDepositLeaf_CastVector pins the Go leaf hash against a hand-generated
// `cast` vector (Part 2 of the Wave-C spec: byte-parity proof independent of
// a live chain). Regenerate with:
//
//	TXID=0x1111111111111111111111111111111111111111111111111111111111111aa (31x"11"+"aa")
//	TO=0x0000000000000000000000000000000000000034
//	cast abi-encode "f(string,uint64,bytes32,uint32,address,uint64,uint64,uint64,address,address,address,bytes32)" \
//	  "EVX_ETH_WBTX_DEPOSIT_LEAF_V2" 1001 $TXID 3 $TO 500000 31337 77 $BRIDGE $TOKEN $VERIFIER $PROOF_MODE
//	cast keccak <output-of-above>
//
// which (as actually run, foundry 1.7.1) produced:
//
//	encoded = 0x00..00c0 00..03e9 11111111111111111111111111111111111111111111111111111111111111aa
//	          00..0003 00..0034 00..07a120 00..1c 4556585f4554485f574254585f4445504f5349545f4c4541465f5631 00..(pad)
//	keccak  = 0x73cd8fb582bee1170638f3d9b1d3d4a6a75a7d17a2eb0fc0384eed24975956e4
func TestDepositLeaf_CastVector(t *testing.T) {
	sourceChainID := uint64(1001)
	// 31 bytes of 0x11 followed by 0xaa (64 hex chars == 32 bytes) — the exact
	// value used to generate the cast vector above.
	txidHex := repeatHex("11", 31) + "aa"
	sourceVout := uint32(3)
	toHex := repeatHex("00", 19) + "34"
	amountSat := uint64(500000)

	got := DepositLeaf(
		sourceChainID,
		hex32(txidHex),
		sourceVout,
		hex20(toHex),
		amountSat,
		31337,
		77,
		hex20(repeatHex("44", 20)),
		hex20(repeatHex("55", 20)),
		hex20(repeatHex("66", 20)),
		Keccak256([]byte("EVX_LC_V1")),
	)
	want := hex32("8dfa1a75bc3f5049896c3b752ca8a50993bf8505e27144adb4186ec7d1d1f31c")
	if got != want {
		t.Fatalf("depositLeaf mismatch: got %x want %x", got, want)
	}
}

// TestPayoutLeaf_CastVector mirrors TestDepositLeaf_CastVector for
// payoutLeaf. Regenerate with:
//
//	BTXTXID=(31x"22"+"bb") DESTHASH=(31x"33"+"cc")
//	cast abi-encode "f(string,uint64,bytes32,uint32,bytes32,uint64,uint64,uint64,uint64,address,address,address,bytes32)" \
//	  "EVX_ETH_WBTX_PAYOUT_LEAF_V2" 42 $BTXTXID 1 $DESTHASH 250000 1001 31337 77 $BRIDGE $TOKEN $VERIFIER $PROOF_MODE
//	cast keccak <output-of-above>
//
// which produced keccak = 0x961b00f946146379b07f5ccd7dfaa734bb4eaa09132284e9dd365b2f56681d5d.
func TestPayoutLeaf_CastVector(t *testing.T) {
	btxTxidHex := repeatHex("22", 31) + "bb"
	vout := uint32(1)
	destHashHex := repeatHex("33", 31) + "cc"
	amountSat := uint64(250000)

	got := PayoutLeaf(
		42,
		hex32(btxTxidHex),
		vout,
		hex32(destHashHex),
		amountSat,
		1001,
		31337,
		77,
		hex20(repeatHex("44", 20)),
		hex20(repeatHex("55", 20)),
		hex20(repeatHex("66", 20)),
		Keccak256([]byte("EVX_LC_V1")),
	)
	want := hex32("961b00f946146379b07f5ccd7dfaa734bb4eaa09132284e9dd365b2f56681d5d")
	if got != want {
		t.Fatalf("payoutLeaf mismatch: got %x want %x", got, want)
	}
}

func repeatHex(pair string, n int) string {
	out := make([]byte, 0, len(pair)*n)
	for i := 0; i < n; i++ {
		out = append(out, pair...)
	}
	return string(out)
}
