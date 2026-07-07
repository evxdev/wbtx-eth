package btxscript

import (
	"encoding/hex"
	"strings"
	"testing"
)

// TestEncodeDecodeSegwitAddress_RoundTrip is the correctness anchor for the
// bech32/bech32m implementation: DecodeSegwitAddress independently
// recomputes and verifies the checksum (using bech32 for witness v0,
// bech32m for v1+, per BIP-350), so a round-trip that (a) decodes without
// a checksum error and (b) recovers the EXACT hrp/version/program proves
// the shared polymod/convertBits machinery is self-consistent for both
// encodings this package uses (v0 for completeness, v2 for BTX P2MR).
func TestEncodeDecodeSegwitAddress_RoundTrip(t *testing.T) {
	cases := []struct {
		name    string
		hrp     string
		version byte
		program []byte
	}{
		{"witness v0 / 20-byte program", "bc", 0, mustHex(strings.Repeat("cd", 20))},
		{"witness v0 / 32-byte program", "tb", 0, mustHex(strings.Repeat("ab", 32))},
		{"witness v2 / 32-byte program (BTX P2MR)", "bcrt", 2, mustHex("0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20")},
		{"witness v16 boundary", "bc", 16, mustHex("aabb")},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			addr, err := EncodeSegwitAddress(c.hrp, c.version, c.program)
			if err != nil {
				t.Fatalf("EncodeSegwitAddress: %v", err)
			}
			gotHRP, gotVersion, gotProgram, err := DecodeSegwitAddress(addr)
			if err != nil {
				t.Fatalf("DecodeSegwitAddress(%q): %v", addr, err)
			}
			if gotHRP != c.hrp || gotVersion != c.version || hex.EncodeToString(gotProgram) != hex.EncodeToString(c.program) {
				t.Fatalf("round-trip mismatch: got hrp=%s version=%d program=%x, want hrp=%s version=%d program=%x",
					gotHRP, gotVersion, gotProgram, c.hrp, c.version, c.program)
			}
		})
	}
}

// TestDecodeSegwitAddress_RejectsTamperedChecksum proves the checksum is
// actually being verified (not merely present): flipping one character
// must invalidate a previously-valid address.
func TestDecodeSegwitAddress_RejectsTamperedChecksum(t *testing.T) {
	addr, err := EncodeSegwitAddress("bcrt", 2, mustHex("0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20"))
	if err != nil {
		t.Fatalf("EncodeSegwitAddress: %v", err)
	}
	tampered := []byte(addr)
	last := tampered[len(tampered)-1]
	replacement := byte('q')
	if last == replacement {
		replacement = 'p'
	}
	tampered[len(tampered)-1] = replacement
	if _, _, _, err := DecodeSegwitAddress(string(tampered)); err == nil {
		t.Fatalf("DecodeSegwitAddress: expected a tampered checksum to be rejected")
	}
}

func mustHex(s string) []byte {
	b, err := hex.DecodeString(s)
	if err != nil {
		panic(err)
	}
	return b
}

func TestP2MRAddress_ValidScript(t *testing.T) {
	script := make([]byte, 34)
	script[0] = 0x52
	script[1] = 0x20
	for i := 2; i < 34; i++ {
		script[i] = byte(i)
	}
	addr, err := P2MRAddress("bcrt", script)
	if err != nil {
		t.Fatalf("P2MRAddress: %v", err)
	}
	if !strings.HasPrefix(addr, "bcrt1") {
		t.Fatalf("P2MRAddress = %q, want bcrt1... prefix", addr)
	}
	// Deterministic: encoding the same script twice gives the same address.
	addr2, err := P2MRAddress("bcrt", script)
	if err != nil || addr2 != addr {
		t.Fatalf("P2MRAddress not deterministic: %q vs %q (err=%v)", addr, addr2, err)
	}
}

func TestP2MRAddress_RejectsWrongShape(t *testing.T) {
	cases := map[string][]byte{
		"wrong length": {0x52, 0x20, 0x01},
		"wrong prefix": append([]byte{0x00, 0x20}, make([]byte, 32)...),
		"zero root":    append([]byte{0x52, 0x20}, make([]byte, 32)...),
	}
	for name, script := range cases {
		if _, err := P2MRAddress("bcrt", script); err == nil {
			t.Fatalf("%s: expected rejection", name)
		}
	}
}

func TestP2MRAddress_DifferentRootsDifferentAddresses(t *testing.T) {
	s1 := append([]byte{0x52, 0x20}, make([]byte, 32)...)
	s1[33] = 0x01
	s2 := append([]byte{0x52, 0x20}, make([]byte, 32)...)
	s2[33] = 0x02
	a1, err := P2MRAddress("bcrt", s1)
	if err != nil {
		t.Fatalf("P2MRAddress s1: %v", err)
	}
	a2, err := P2MRAddress("bcrt", s2)
	if err != nil {
		t.Fatalf("P2MRAddress s2: %v", err)
	}
	if a1 == a2 {
		t.Fatalf("different P2MR roots must not encode to the same address")
	}
}
