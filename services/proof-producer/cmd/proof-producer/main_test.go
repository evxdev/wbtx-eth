package main

import (
	"encoding/hex"
	"strings"
	"testing"
)

func TestDecodeUint64ReturnRejectsHighBytes(t *testing.T) {
	ret := make([]byte, 32)
	ret[23] = 1
	ret[31] = 7
	if _, err := decodeUint64Return(ret); err == nil {
		t.Fatal("expected high-byte uint256 return to overflow uint64")
	}
}

func TestDecodeUint64ReturnAcceptsUint64(t *testing.T) {
	ret := make([]byte, 32)
	ret[24] = 0x12
	ret[31] = 0x34
	got, err := decodeUint64Return(ret)
	if err != nil {
		t.Fatalf("decodeUint64Return: %v", err)
	}
	want := uint64(0x1200000000000034)
	if got != want {
		t.Fatalf("decodeUint64Return = %#x, want %#x", got, want)
	}
}

func TestDecodeBytes32Return(t *testing.T) {
	wantHex := strings.Repeat("ab", 32)
	ret, err := hex.DecodeString(wantHex)
	if err != nil {
		t.Fatalf("decode fixture: %v", err)
	}
	got, err := decodeBytes32Return(ret)
	if err != nil {
		t.Fatalf("decodeBytes32Return: %v", err)
	}
	if hex.EncodeToString(got[:]) != wantHex {
		t.Fatalf("decodeBytes32Return = %x, want %s", got, wantHex)
	}
}

func TestDecodeAddressReturnRejectsHighBytes(t *testing.T) {
	ret := make([]byte, 32)
	ret[11] = 1
	ret[31] = 0x34
	if _, err := decodeAddressReturn(ret); err == nil {
		t.Fatal("expected address return with nonzero high bytes to fail")
	}
}
