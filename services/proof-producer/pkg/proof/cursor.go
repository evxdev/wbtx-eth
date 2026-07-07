package proof

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
)

// SubmissionStatus tracks one source-object's Ethereum-side submission
// lifecycle, so a restart between broadcast and receipt-confirmation can
// reattach instead of double-submitting.
type SubmissionStatus string

const (
	StatusPending SubmissionStatus = "pending"
	StatusMined   SubmissionStatus = "mined"
	StatusFailed  SubmissionStatus = "failed"
)

// SubmissionRecord is the durable, per-source-object idempotency record.
type SubmissionRecord struct {
	EthTxHash string           `json:"ethTxHash"`
	Status    SubmissionStatus `json:"status"`
}

// CursorState is the engine's full durable state: the last source height/hash
// the engine has fully committed (mined + advanced past), a bounded history
// of previously-committed heights (used to find the last-matching ancestor on
// a reorg), and the idempotent submission ledger keyed by source-object hash
// (hex-encoded, since JSON object keys must be strings).
type CursorState struct {
	LastProcessedSourceHeight     uint64                      `json:"lastProcessedSourceHeight"`
	LastProcessedSourceHash       string                      `json:"lastProcessedSourceHash"`
	LastProcessedSourceObjectHash string                      `json:"lastProcessedSourceObjectHash"`
	ProcessedHeights              map[uint64]string           `json:"processedHeights"`
	Submissions                   map[string]SubmissionRecord `json:"submissions"`
}

func newCursorState() CursorState {
	return CursorState{
		ProcessedHeights: map[uint64]string{},
		Submissions:      map[string]SubmissionRecord{},
	}
}

// CursorStore persists CursorState to a single JSON file via atomic
// temp-file + fsync + rename (+ parent-dir fsync), so a crash mid-write never
// leaves a torn/partial cursor and the durable bytes survive a power loss
// before the rename becomes visible (mirrors
// services/btx-deposit-prover/internal/watcher.FileCursor's durability
// contract).
type CursorStore struct {
	path string
}

// NewCursorStore returns a CursorStore backed by path (created on first Save;
// Load on a nonexistent path returns a fresh empty state, not an error — the
// first run of a producer against a fresh cursor file is expected).
func NewCursorStore(path string) *CursorStore { return &CursorStore{path: path} }

// Load reads the persisted state, or a fresh empty CursorState if no cursor
// file exists yet.
func (c *CursorStore) Load() (CursorState, error) {
	b, err := os.ReadFile(c.path)
	if errors.Is(err, os.ErrNotExist) {
		return newCursorState(), nil
	}
	if err != nil {
		return CursorState{}, fmt.Errorf("producer: read cursor %q: %w", c.path, err)
	}
	var s CursorState
	if err := json.Unmarshal(b, &s); err != nil {
		return CursorState{}, fmt.Errorf("producer: parse cursor %q: %w", c.path, err)
	}
	if s.ProcessedHeights == nil {
		s.ProcessedHeights = map[uint64]string{}
	}
	if s.Submissions == nil {
		s.Submissions = map[string]SubmissionRecord{}
	}
	return s, nil
}

// Save durably persists s.
func (c *CursorStore) Save(s CursorState) error {
	if err := os.MkdirAll(filepath.Dir(c.path), 0o750); err != nil {
		return fmt.Errorf("producer: mkdir cursor dir %q: %w", filepath.Dir(c.path), err)
	}
	b, err := json.MarshalIndent(s, "", "  ")
	if err != nil {
		return fmt.Errorf("producer: marshal cursor: %w", err)
	}
	tmp := c.path + ".tmp"
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o640)
	if err != nil {
		return fmt.Errorf("producer: open cursor tmp %q: %w", tmp, err)
	}
	if _, err := f.Write(b); err != nil {
		f.Close()
		return fmt.Errorf("producer: write cursor tmp %q: %w", tmp, err)
	}
	if err := f.Sync(); err != nil {
		f.Close()
		return fmt.Errorf("producer: fsync cursor tmp %q: %w", tmp, err)
	}
	if err := f.Close(); err != nil {
		return fmt.Errorf("producer: close cursor tmp %q: %w", tmp, err)
	}
	if err := os.Rename(tmp, c.path); err != nil {
		return fmt.Errorf("producer: rename cursor %q: %w", c.path, err)
	}
	if dir, derr := os.Open(filepath.Dir(c.path)); derr == nil {
		_ = dir.Sync()
		_ = dir.Close()
	}
	return nil
}
