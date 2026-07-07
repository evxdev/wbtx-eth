package store

import (
	"path/filepath"
	"testing"
)

func TestReleaseStore_IntentThenFinalize(t *testing.T) {
	dir := t.TempDir()
	s, err := NewReleaseStore(filepath.Join(dir, "released.json"))
	if err != nil {
		t.Fatalf("NewReleaseStore: %v", err)
	}
	redeemID := "0xaaaa000000000000000000000000000000000000000000000000000000001"

	if s.IsKnown(redeemID) {
		t.Fatalf("IsKnown: expected false before any write")
	}
	if err := s.MarkIntent(ReleaseEntry{RedeemIDHex: redeemID, AmountSatoshis: 100}); err != nil {
		t.Fatalf("MarkIntent: %v", err)
	}
	if !s.IsKnown(redeemID) {
		t.Fatalf("IsKnown: expected true after MarkIntent")
	}
	if _, ok := s.IsSettled(redeemID); ok {
		t.Fatalf("IsSettled: expected false while only in-flight")
	}
	entry, ok := s.IsInFlight(redeemID)
	if !ok || entry.AmountSatoshis != 100 {
		t.Fatalf("IsInFlight: got entry=%+v ok=%v", entry, ok)
	}

	if err := s.Finalize(ReleaseEntry{RedeemIDHex: redeemID, BTXTxID: "0xtxid", AmountSatoshis: 100}); err != nil {
		t.Fatalf("Finalize: %v", err)
	}
	settled, ok := s.IsSettled(redeemID)
	if !ok || settled.BTXTxID != "0xtxid" {
		t.Fatalf("IsSettled after Finalize: got %+v ok=%v", settled, ok)
	}
	if _, ok := s.IsInFlight(redeemID); ok {
		t.Fatalf("IsInFlight: expected false once settled")
	}
}

func TestReleaseStore_FinalizeIsIdempotent(t *testing.T) {
	dir := t.TempDir()
	s, _ := NewReleaseStore(filepath.Join(dir, "released.json"))
	redeemID := "0xbbbb"
	if err := s.Finalize(ReleaseEntry{RedeemIDHex: redeemID, BTXTxID: "0xfirst"}); err != nil {
		t.Fatalf("Finalize 1: %v", err)
	}
	if err := s.Finalize(ReleaseEntry{RedeemIDHex: redeemID, BTXTxID: "0xsecond"}); err != nil {
		t.Fatalf("Finalize 2: %v", err)
	}
	entry, _ := s.IsSettled(redeemID)
	if entry.BTXTxID != "0xfirst" {
		t.Fatalf("Finalize must keep the FIRST txid (double-pay guard), got %q", entry.BTXTxID)
	}
}

func TestReleaseStore_ClearIntentNeverClearsSettled(t *testing.T) {
	dir := t.TempDir()
	s, _ := NewReleaseStore(filepath.Join(dir, "released.json"))
	redeemID := "0xcccc"
	if err := s.Finalize(ReleaseEntry{RedeemIDHex: redeemID, BTXTxID: "0xtx"}); err != nil {
		t.Fatalf("Finalize: %v", err)
	}
	if err := s.ClearIntent(redeemID); err != nil {
		t.Fatalf("ClearIntent: %v", err)
	}
	if _, ok := s.IsSettled(redeemID); !ok {
		t.Fatalf("ClearIntent must NEVER clear a settled entry (double-pay guard)")
	}
}

func TestReleaseStore_PersistsAcrossReload(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "released.json")
	s1, _ := NewReleaseStore(path)
	redeemID := "0xdddd"
	if err := s1.MarkIntent(ReleaseEntry{RedeemIDHex: redeemID, AmountSatoshis: 55}); err != nil {
		t.Fatalf("MarkIntent: %v", err)
	}

	s2, err := NewReleaseStore(path)
	if err != nil {
		t.Fatalf("reload NewReleaseStore: %v", err)
	}
	if _, ok := s2.IsInFlight(redeemID); !ok {
		t.Fatalf("reload: expected in-flight entry to survive a restart")
	}
}

func TestReleaseStore_MarkIntentDoesNotDowngradeSettled(t *testing.T) {
	dir := t.TempDir()
	s, _ := NewReleaseStore(filepath.Join(dir, "released.json"))
	redeemID := "0xeeee"
	if err := s.Finalize(ReleaseEntry{RedeemIDHex: redeemID, BTXTxID: "0xtx"}); err != nil {
		t.Fatalf("Finalize: %v", err)
	}
	if err := s.MarkIntent(ReleaseEntry{RedeemIDHex: redeemID}); err != nil {
		t.Fatalf("MarkIntent: %v", err)
	}
	if _, ok := s.IsSettled(redeemID); !ok {
		t.Fatalf("MarkIntent must not downgrade an already-settled entry")
	}
}
