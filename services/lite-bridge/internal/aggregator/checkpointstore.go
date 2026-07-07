// Package aggregator implements B6 (lite-aggregator): ARCHITECTURE.md B6,
// LITE-STANDALONE-BRIDGE-SPEC.md §7.9/§11.5/§12.4. It ingests finalized
// deposit/payout objects from B2/B5's watchers, builds canonical Merkle
// batches via the EXACT on-chain-leaf-parity pkg/proof.BuildBatch (B-1/
// P0-12: "Canonical root ONLY via pkg/proof.BuildBatch + pkg/leaf"),
// collects validator quorum signatures, and serves proof lookups.
package aggregator

import (
	"encoding/json"
	"fmt"
	"os"
	"sort"
	"sync"

	"github.com/evx/eth-wbtx-proof-producer/pkg/canonical"
)

// Signature is one validator's signature over a checkpoint.
type Signature struct {
	Validator string `json:"validator"`
	Signature string `json:"signature"`
}

// CheckpointRecord is one published checkpoint: the objects it commits to
// (in aggregator order -- the SAME order pkg/proof.BuildBatch was called
// with, so Root is always independently recomputable from Objects+Domain),
// its root, and the quorum signatures collected for it.
type CheckpointRecord struct {
	CheckpointHeight uint64             `json:"checkpointHeight"`
	Root             string             `json:"root"` // "0x"-prefixed hex
	Objects          []canonical.Object `json:"objects"`
	Signatures       []Signature        `json:"signatures"`
}

// CheckpointStore durably persists every published checkpoint ("Persist
// all batches and proofs for replay and audit" -- LITE-SPEC §7.9). Proofs
// themselves are NOT stored: they are cheap to recompute on demand via
// pkg/proof.BuildBatch(rec.CheckpointHeight, rec.Objects, domain), which
// also means a proof lookup can never drift from what BuildBatch would
// independently produce today.
type CheckpointStore struct {
	mu       sync.Mutex
	records  map[uint64]CheckpointRecord
	filePath string
}

// NewCheckpointStore creates a CheckpointStore backed by filePath (loaded
// if present).
func NewCheckpointStore(filePath string) (*CheckpointStore, error) {
	s := &CheckpointStore{records: make(map[uint64]CheckpointRecord), filePath: filePath}
	if err := s.load(); err != nil {
		return nil, fmt.Errorf("aggregator: CheckpointStore: load %s: %w", filePath, err)
	}
	return s, nil
}

// Save durably persists rec, keyed by CheckpointHeight. Refuses to
// overwrite an existing height with a DIFFERENT root (a checkpoint height
// is immutable once published — this is the aggregator-side mirror of
// B-2's anti-equivocation requirement).
func (s *CheckpointStore) Save(rec CheckpointRecord) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if existing, ok := s.records[rec.CheckpointHeight]; ok && existing.Root != rec.Root {
		return fmt.Errorf(
			"aggregator: CheckpointStore: refusing to overwrite checkpoint height=%d root=%s with a DIFFERENT root=%s",
			rec.CheckpointHeight, existing.Root, rec.Root,
		)
	}
	s.records[rec.CheckpointHeight] = rec
	return s.persist()
}

// Get returns the checkpoint at height, if published.
func (s *CheckpointStore) Get(height uint64) (CheckpointRecord, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	rec, ok := s.records[height]
	return rec, ok
}

// LatestHeight returns the highest published checkpoint height, or 0 if
// none has been published yet.
func (s *CheckpointStore) LatestHeight() uint64 {
	s.mu.Lock()
	defer s.mu.Unlock()
	var max uint64
	for h := range s.records {
		if h > max {
			max = h
		}
	}
	return max
}

// All returns every published checkpoint, sorted by height ascending.
func (s *CheckpointStore) All() []CheckpointRecord {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]CheckpointRecord, 0, len(s.records))
	for _, rec := range s.records {
		out = append(out, rec)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].CheckpointHeight < out[j].CheckpointHeight })
	return out
}

func (s *CheckpointStore) load() error {
	if s.filePath == "" {
		return nil
	}
	data, err := os.ReadFile(s.filePath)
	if os.IsNotExist(err) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("read file: %w", err)
	}
	if len(data) == 0 {
		return nil
	}
	var recs []CheckpointRecord
	if err := json.Unmarshal(data, &recs); err != nil {
		return fmt.Errorf("unmarshal: %w", err)
	}
	for _, rec := range recs {
		s.records[rec.CheckpointHeight] = rec
	}
	return nil
}

func (s *CheckpointStore) persist() error {
	if s.filePath == "" {
		return nil
	}
	recs := make([]CheckpointRecord, 0, len(s.records))
	for _, rec := range s.records {
		recs = append(recs, rec)
	}
	sort.Slice(recs, func(i, j int) bool { return recs[i].CheckpointHeight < recs[j].CheckpointHeight })
	data, err := json.MarshalIndent(recs, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal: %w", err)
	}
	return atomicWriteFile(s.filePath, data)
}
