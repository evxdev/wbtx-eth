package store

import (
	"encoding/json"
	"fmt"
	"os"
	"sort"
	"sync"

	"github.com/evx/eth-wbtx-proof-producer/pkg/canonical"
)

// Outbox is a durable, idempotent, append-mostly store of canonical
// deposit/payout objects a watcher (B2/B3/B5) has emitted. PORTED from the
// same durability discipline services/btx-indexer uses for its deposit
// outbox (atomic file persistence, dedup by object identity), generalized
// here to canonical.Object (proof-producer's pkg/canonical, the exact
// on-chain leaf/root-parity type — see ARCHITECTURE.md B0/B1) so a watcher's
// outbox contents can be handed DIRECTLY to pkg/proof.BuildBatch or POSTed
// to the aggregator's ingestion sink (LITE-SPEC §12.1/§12.2) without any
// conversion.
//
// Idempotency: Put dedupes by canonical.Object.Hash() — the SAME
// idempotency key pkg/proof.Engine's cursor already dedupes submissions by
// — so an object re-observed (e.g. re-scanned across a reorg-and-reconverge,
// or a watcher restart re-processing the same source range) is recognized
// as the same logical event and never double-emitted.
type Outbox struct {
	mu       sync.Mutex
	objects  map[string]canonical.Object // HashHex() -> object
	filePath string
}

// NewOutbox creates an Outbox backed by filePath (loaded if present).
func NewOutbox(filePath string) (*Outbox, error) {
	o := &Outbox{objects: make(map[string]canonical.Object), filePath: filePath}
	if err := o.load(); err != nil {
		return nil, fmt.Errorf("store: Outbox: load %s: %w", filePath, err)
	}
	return o, nil
}

// Put durably records obj if not already present (by Hash). Returns
// added=false if obj was already known (idempotent no-op) — the caller
// (a watcher) uses this to decide whether it must also notify a downstream
// sink (e.g. POST to the aggregator) or whether that already happened on a
// prior run.
func (o *Outbox) Put(obj canonical.Object) (added bool, err error) {
	o.mu.Lock()
	defer o.mu.Unlock()
	key := obj.HashHex()
	if _, exists := o.objects[key]; exists {
		return false, nil
	}
	o.objects[key] = obj
	if err := o.persist(); err != nil {
		return false, err
	}
	return true, nil
}

// Has reports whether an object with this exact hash has already been
// emitted.
func (o *Outbox) Has(objectHashHex string) bool {
	o.mu.Lock()
	defer o.mu.Unlock()
	_, ok := o.objects[objectHashHex]
	return ok
}

// All returns every object, sorted by (BlockHeight, HashHex) — the same
// deterministic total order canonical.NewFileSourceFeed and
// pkg/proof.BuildBatch require.
func (o *Outbox) All() []canonical.Object {
	o.mu.Lock()
	defer o.mu.Unlock()
	out := make([]canonical.Object, 0, len(o.objects))
	for _, obj := range o.objects {
		out = append(out, obj)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].BlockHeight != out[j].BlockHeight {
			return out[i].BlockHeight < out[j].BlockHeight
		}
		return out[i].HashHex() < out[j].HashHex()
	})
	return out
}

// Remove deletes obj (by hash) from the outbox — used once a downstream
// consumer (e.g. the aggregator) has durably accepted it, per LITE-SPEC's
// admonition that "chain cursors advance only after output is durably
// recorded" (here: recorded on the CONSUMING side, not merely emitted).
// Removing is optional; watchers that prefer an unbounded audit trail may
// simply never call it (an Outbox is safe to grow — Put is idempotent and
// this file is not on the hot broadcast path).
func (o *Outbox) Remove(objectHashHex string) error {
	o.mu.Lock()
	defer o.mu.Unlock()
	if _, ok := o.objects[objectHashHex]; !ok {
		return nil
	}
	delete(o.objects, objectHashHex)
	return o.persist()
}

func (o *Outbox) load() error {
	if o.filePath == "" {
		return nil
	}
	data, err := os.ReadFile(o.filePath)
	if os.IsNotExist(err) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("read file: %w", err)
	}
	if len(data) == 0 {
		return nil
	}
	var objs []canonical.Object
	if err := json.Unmarshal(data, &objs); err != nil {
		return fmt.Errorf("unmarshal: %w", err)
	}
	for _, obj := range objs {
		o.objects[obj.HashHex()] = obj
	}
	return nil
}

func (o *Outbox) persist() error {
	if o.filePath == "" {
		return nil
	}
	objs := make([]canonical.Object, 0, len(o.objects))
	for _, obj := range o.objects {
		objs = append(objs, obj)
	}
	sort.Slice(objs, func(i, j int) bool {
		if objs[i].BlockHeight != objs[j].BlockHeight {
			return objs[i].BlockHeight < objs[j].BlockHeight
		}
		return objs[i].HashHex() < objs[j].HashHex()
	})
	data, err := json.MarshalIndent(objs, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal: %w", err)
	}
	return atomicWriteFile(o.filePath, data)
}

// ScanCursor is the durable "how far has this watcher scanned" record for a
// SOURCE chain (BTX for B2, Ethereum for B3, BTX again for B5). It is
// deliberately simpler than pkg/proof's engine cursor (no per-object
// submission ledger — that concern belongs to Outbox/ReleaseStore): just
// the last fully-processed height and the hash observed there at the time,
// so a watcher can detect a reorg (the hash at that height no longer
// matches) exactly like pkg/proof.Engine.reorgCheck does.
type ScanCursor struct {
	LastHeight uint64 `json:"lastHeight"`
	LastHash   string `json:"lastHash"`
}

// CursorStore persists a single ScanCursor to filePath, atomically.
type CursorStore struct {
	mu       sync.Mutex
	filePath string
}

// NewCursorStore returns a CursorStore backed by filePath.
func NewCursorStore(filePath string) *CursorStore { return &CursorStore{filePath: filePath} }

// Load reads the persisted cursor, or a zero-value ScanCursor if no cursor
// file exists yet (a watcher's first run).
func (c *CursorStore) Load() (ScanCursor, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	data, err := os.ReadFile(c.filePath)
	if os.IsNotExist(err) {
		return ScanCursor{}, nil
	}
	if err != nil {
		return ScanCursor{}, fmt.Errorf("store: CursorStore: read %q: %w", c.filePath, err)
	}
	var s ScanCursor
	if err := json.Unmarshal(data, &s); err != nil {
		return ScanCursor{}, fmt.Errorf("store: CursorStore: parse %q: %w", c.filePath, err)
	}
	return s, nil
}

// Save durably persists s.
func (c *CursorStore) Save(s ScanCursor) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	data, err := json.MarshalIndent(s, "", "  ")
	if err != nil {
		return fmt.Errorf("store: CursorStore: marshal: %w", err)
	}
	return atomicWriteFile(c.filePath, data)
}
