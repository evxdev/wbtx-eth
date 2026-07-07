package store

import (
	"path/filepath"
	"testing"

	"github.com/evx/eth-wbtx-proof-producer/pkg/canonical"
)

func depositObj(height uint64, txidTag string) canonical.Object {
	return canonical.Object{
		Kind:          canonical.KindDeposit,
		BlockHeight:   height,
		BlockHash:     "0xblock" + txidTag,
		Txid:          "0x" + txidTag + "00000000000000000000000000000000000000000000000000000000",
		Vout:          0,
		AmountSat:     100_000_000,
		SourceChainID: 1,
		Recipient:     "0x1111111111111111111111111111111111111111",
	}
}

func TestOutbox_PutIsIdempotent(t *testing.T) {
	dir := t.TempDir()
	o, err := NewOutbox(filepath.Join(dir, "outbox.json"))
	if err != nil {
		t.Fatalf("NewOutbox: %v", err)
	}
	obj := depositObj(100, "aa")
	added, err := o.Put(obj)
	if err != nil || !added {
		t.Fatalf("Put(1st): added=%v err=%v", added, err)
	}
	added, err = o.Put(obj)
	if err != nil || added {
		t.Fatalf("Put(2nd, same object): added=%v err=%v, want added=false", added, err)
	}
	if len(o.All()) != 1 {
		t.Fatalf("All: got %d objects, want 1", len(o.All()))
	}
}

func TestOutbox_AllIsSortedByHeightThenHash(t *testing.T) {
	dir := t.TempDir()
	o, _ := NewOutbox(filepath.Join(dir, "outbox.json"))
	o3 := depositObj(300, "cc")
	o1 := depositObj(100, "aa")
	o2 := depositObj(200, "bb")
	for _, obj := range []canonical.Object{o3, o1, o2} {
		if _, err := o.Put(obj); err != nil {
			t.Fatalf("Put: %v", err)
		}
	}
	all := o.All()
	if len(all) != 3 || all[0].BlockHeight != 100 || all[1].BlockHeight != 200 || all[2].BlockHeight != 300 {
		t.Fatalf("All: not sorted by height: %+v", all)
	}
}

func TestOutbox_PersistsAcrossReload(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "outbox.json")
	o1, _ := NewOutbox(path)
	obj := depositObj(100, "aa")
	if _, err := o1.Put(obj); err != nil {
		t.Fatalf("Put: %v", err)
	}

	o2, err := NewOutbox(path)
	if err != nil {
		t.Fatalf("reload NewOutbox: %v", err)
	}
	if !o2.Has(obj.HashHex()) {
		t.Fatalf("reload: expected object to survive a restart")
	}
}

func TestOutbox_Remove(t *testing.T) {
	dir := t.TempDir()
	o, _ := NewOutbox(filepath.Join(dir, "outbox.json"))
	obj := depositObj(100, "aa")
	if _, err := o.Put(obj); err != nil {
		t.Fatalf("Put: %v", err)
	}
	if err := o.Remove(obj.HashHex()); err != nil {
		t.Fatalf("Remove: %v", err)
	}
	if o.Has(obj.HashHex()) {
		t.Fatalf("Remove: object still present")
	}
}

func TestScanCursor_LoadMissingIsZeroValue(t *testing.T) {
	dir := t.TempDir()
	cs := NewCursorStore(filepath.Join(dir, "does-not-exist.json"))
	c, err := cs.Load()
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	if c.LastHeight != 0 || c.LastHash != "" {
		t.Fatalf("Load: expected zero-value cursor, got %+v", c)
	}
}

func TestScanCursor_SaveAndLoad(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "cursor.json")
	cs := NewCursorStore(path)
	want := ScanCursor{LastHeight: 12345, LastHash: "0xabc"}
	if err := cs.Save(want); err != nil {
		t.Fatalf("Save: %v", err)
	}
	cs2 := NewCursorStore(path)
	got, err := cs2.Load()
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	if got != want {
		t.Fatalf("Load = %+v, want %+v", got, want)
	}
}
