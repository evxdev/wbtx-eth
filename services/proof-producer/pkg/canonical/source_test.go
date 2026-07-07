package canonical

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"math/big"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestObject_Validate(t *testing.T) {
	deposit := Object{
		Kind:          KindDeposit,
		BlockHeight:   1,
		BlockHash:     "0xblock",
		Txid:          "0xtxid",
		AmountSat:     100,
		SourceChainID: 1001,
		Recipient:     "0xrecipient",
	}
	if err := deposit.Validate(); err != nil {
		t.Fatalf("expected valid deposit, got %v", err)
	}

	cases := []struct {
		name string
		mut  func(o Object) Object
	}{
		{"unknown kind", func(o Object) Object { o.Kind = "bogus"; return o }},
		{"empty txid", func(o Object) Object { o.Txid = ""; return o }},
		{"empty blockHash", func(o Object) Object { o.BlockHash = ""; return o }},
		{"zero amount", func(o Object) Object { o.AmountSat = 0; return o }},
		{"deposit missing recipient", func(o Object) Object { o.Recipient = ""; return o }},
		{"deposit missing sourceChainId", func(o Object) Object { o.SourceChainID = 0; return o }},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			if err := c.mut(deposit).Validate(); err == nil {
				t.Fatalf("expected Validate to reject: %s", c.name)
			}
		})
	}

	payout := Object{
		Kind:            KindPayout,
		BlockHeight:     1,
		BlockHash:       "0xblock",
		Txid:            "0xtxid",
		AmountSat:       100,
		RedeemID:        7,
		DestinationHash: "0xdest",
	}
	if err := payout.Validate(); err != nil {
		t.Fatalf("expected valid payout, got %v", err)
	}
	if err := (func() Object { p := payout; p.DestinationHash = ""; return p }()).Validate(); err == nil {
		t.Fatal("expected Validate to reject payout missing destinationHash")
	}
	if err := (func() Object { p := payout; p.RedeemID = 0; return p }()).Validate(); err == nil {
		t.Fatal("expected Validate to reject payout missing redeemId")
	}
}

func TestPayoutDestinationScriptPubKey_DerivesHashAndRejectsNonP2MR(t *testing.T) {
	script := "0x5220" + strings.Repeat("11", 32)
	raw, err := hex.DecodeString(strings.TrimPrefix(script, "0x"))
	if err != nil {
		t.Fatalf("decode script: %v", err)
	}
	h := sha256.Sum256(raw)
	want := "0x" + hex.EncodeToString(h[:])

	got, err := DestinationHashFromScriptPubKey(script)
	if err != nil {
		t.Fatalf("DestinationHashFromScriptPubKey: %v", err)
	}
	if got != want {
		t.Fatalf("DestinationHashFromScriptPubKey = %s, want %s", got, want)
	}

	payout := Object{
		Kind:                    KindPayout,
		BlockHeight:             1,
		BlockHash:               "0xblock",
		Txid:                    "0xtxid",
		AmountSat:               100,
		RedeemID:                7,
		DestinationScriptPubKey: script,
		DestinationHash:         want,
	}
	if err := payout.Validate(); err != nil {
		t.Fatalf("expected P2MR payout to validate, got %v", err)
	}
	gotFromObject, err := payout.ResolvedDestinationHash()
	if err != nil {
		t.Fatalf("DestinationHash: %v", err)
	}
	if gotFromObject != want {
		t.Fatalf("DestinationHash = %s, want %s", gotFromObject, want)
	}

	mismatch := payout
	mismatch.DestinationHash = "0x" + strings.Repeat("22", 32)
	if err := mismatch.Validate(); err == nil {
		t.Fatal("expected mismatch between destinationScriptPubKey and destinationHash to fail closed")
	}

	for _, bad := range []struct {
		name   string
		script string
	}{
		{"legacy p2pkh", "0x76a914" + strings.Repeat("11", 20) + "88ac"},
		{"p2wpkh", "0x0014" + strings.Repeat("11", 20)},
		{"p2tr", "0x5120" + strings.Repeat("11", 32)},
		{"zero p2mr root", "0x5220" + strings.Repeat("00", 32)},
	} {
		t.Run(bad.name, func(t *testing.T) {
			invalid := payout
			invalid.DestinationScriptPubKey = bad.script
			invalid.DestinationHash = ""
			if err := invalid.Validate(); err == nil {
				t.Fatalf("expected %s to fail validation", bad.name)
			}
		})
	}
}

func TestObject_Hash_DeterministicAndDistinguishing(t *testing.T) {
	a := Object{Kind: KindDeposit, BlockHeight: 1, BlockHash: "0xa", Txid: "0xtx1", AmountSat: 100, SourceChainID: 1, Recipient: "0xr"}
	b := a
	if a.Hash() != b.Hash() {
		t.Fatal("expected identical objects to hash identically")
	}
	b.Txid = "0xtx2"
	if a.Hash() == b.Hash() {
		t.Fatal("expected objects differing in Txid to hash differently")
	}

	// Field-boundary ambiguity check: concatenating "ab"+"c" must not collide
	// with "a"+"bc" — regression guard for the length-prefixed encoding.
	c1 := Object{Kind: KindDeposit, BlockHeight: 1, BlockHash: "ab", Txid: "c", AmountSat: 1, SourceChainID: 1, Recipient: "x"}
	c2 := Object{Kind: KindDeposit, BlockHeight: 1, BlockHash: "a", Txid: "bc", AmountSat: 1, SourceChainID: 1, Recipient: "x"}
	if c1.Hash() == c2.Hash() {
		t.Fatal("expected field-boundary-distinct objects to hash differently")
	}
}

func TestSatToWei(t *testing.T) {
	got := SatToWei(3)
	want := big.NewInt(30_000_000_000)
	if got.Cmp(want) != 0 {
		t.Fatalf("SatToWei(3) = %s, want %s", got, want)
	}
}

func TestFileSourceFeed(t *testing.T) {
	objs := []Object{
		{Kind: KindDeposit, BlockHeight: 200, BlockHash: "0xh200", Txid: "0xtxB", AmountSat: 2, SourceChainID: 1, Recipient: "0xr"},
		{Kind: KindDeposit, BlockHeight: 100, BlockHash: "0xh100", Txid: "0xtxA", AmountSat: 1, SourceChainID: 1, Recipient: "0xr"},
	}
	feed := NewFileSourceFeed(objs)

	tip, err := feed.Tip()
	if err != nil || tip != 200 {
		t.Fatalf("Tip() = %d, %v; want 200, nil", tip, err)
	}

	// Next() must return objects in ascending height order regardless of
	// input order.
	first, ok, err := feed.Next(0, "")
	if err != nil || !ok || first.BlockHeight != 100 {
		t.Fatalf("Next(0) = %+v, %v, %v; want height=100", first, ok, err)
	}
	second, ok, err := feed.Next(first.BlockHeight, first.HashHex())
	if err != nil || !ok || second.BlockHeight != 200 {
		t.Fatalf("Next(100) = %+v, %v, %v; want height=200", second, ok, err)
	}
	_, ok, err = feed.Next(second.BlockHeight, second.HashHex())
	if err != nil || ok {
		t.Fatalf("Next(200) = ok=%v err=%v; want ok=false", ok, err)
	}

	hash, err := feed.BlockHashAt(100)
	if err != nil || hash != "0xh100" {
		t.Fatalf("BlockHashAt(100) = %q, %v; want 0xh100", hash, err)
	}
	if _, err := feed.BlockHashAt(999); err == nil {
		t.Fatal("expected error for unknown height")
	}
}

func TestFileSourceFeed_NextProcessesMultipleObjectsAtSameHeight(t *testing.T) {
	a := Object{Kind: KindDeposit, BlockHeight: 100, BlockHash: "0xh100", Txid: "0x" + "11", AmountSat: 1, SourceChainID: 1, Recipient: "0xr"}
	b := Object{Kind: KindDeposit, BlockHeight: 100, BlockHash: "0xh100", Txid: "0x" + "22", AmountSat: 2, SourceChainID: 1, Recipient: "0xr"}
	c := Object{Kind: KindDeposit, BlockHeight: 101, BlockHash: "0xh101", Txid: "0x" + "33", AmountSat: 3, SourceChainID: 1, Recipient: "0xr"}
	feed := NewFileSourceFeed([]Object{c, b, a})

	first, ok, err := feed.Next(0, "")
	if err != nil || !ok || first.BlockHeight != 100 {
		t.Fatalf("first Next = %+v ok=%v err=%v; want height 100", first, ok, err)
	}
	second, ok, err := feed.Next(first.BlockHeight, first.HashHex())
	if err != nil || !ok || second.BlockHeight != 100 {
		t.Fatalf("second Next = %+v ok=%v err=%v; want second object at height 100", second, ok, err)
	}
	if second.HashHex() == first.HashHex() {
		t.Fatal("second object repeated first object")
	}
	third, ok, err := feed.Next(second.BlockHeight, second.HashHex())
	if err != nil || !ok || third.BlockHeight != 101 {
		t.Fatalf("third Next = %+v ok=%v err=%v; want height 101", third, ok, err)
	}
}

func TestLoadFileSourceFeed(t *testing.T) {
	objs := []Object{
		{Kind: KindDeposit, BlockHeight: 1, BlockHash: "0xh1", Txid: "0xtx", AmountSat: 5, SourceChainID: 1, Recipient: "0xr"},
	}
	b, err := json.Marshal(objs)
	if err != nil {
		t.Fatalf("marshal: %v", err)
	}
	path := filepath.Join(t.TempDir(), "fixture.json")
	if err := os.WriteFile(path, b, 0o644); err != nil {
		t.Fatalf("write fixture: %v", err)
	}

	feed, err := LoadFileSourceFeed(path)
	if err != nil {
		t.Fatalf("LoadFileSourceFeed: %v", err)
	}
	obj, ok, err := feed.Next(0, "")
	if err != nil || !ok || obj.Txid != "0xtx" {
		t.Fatalf("Next(0) = %+v, %v, %v", obj, ok, err)
	}

	if _, err := LoadFileSourceFeed(filepath.Join(t.TempDir(), "missing.json")); err == nil {
		t.Fatal("expected error for a missing fixture file")
	}
}
