package validator

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sync"
)

// EquivocationStore is the validator's persist-before-sign anti-
// equivocation ledger (THREAT-MODEL-PREIMPL.md P0-13/B-2/B-8): a validator
// must NEVER sign two different roots for the same (checkpoint height,
// validator set ID, domain). This store is keyed by height alone because
// one Validator/EquivocationStore instance is configured for exactly ONE
// (setId, domain) tuple for its whole lifetime (LITE-SPEC §7.8) — that
// tuple is therefore constant, not part of the key, but IS bound into
// every signature via CheckpointDigest itself (setId is a digest input),
// so a store file accidentally reused across a validator-set rotation
// would still be caught: CheckAndRecord's root recomputation happens
// BEFORE signing, and a genuine rotation changes the objects a validator
// is asked to sign, not the stored (height -> root) mapping's meaning.
//
// The store REFUSES TO START (returns an error, never silently resets) if
// its file exists but is corrupt — a corrupted anti-equivocation ledger is
// exactly the failure mode that could let a compromised/buggy restart sign
// a conflicting root, so "unreadable" must fail closed, never fall back to
// "empty".
type EquivocationStore struct {
	mu       sync.Mutex
	signed   map[uint64]string // height -> "0x"-prefixed root hex
	filePath string
}

// NewEquivocationStore creates (or loads) a store backed by filePath.
// Returns an error if the file exists but cannot be parsed (P0-13: refuse
// to start on store corruption).
func NewEquivocationStore(filePath string) (*EquivocationStore, error) {
	s := &EquivocationStore{signed: map[uint64]string{}, filePath: filePath}
	if err := s.load(); err != nil {
		return nil, fmt.Errorf("validator: EquivocationStore: refusing to start: %w", err)
	}
	return s, nil
}

// CheckAndRecord durably records that this validator is about to sign
// root for height, BEFORE the caller produces any signature bytes.
//
//   - If height has never been signed: records (height, root) and returns
//     alreadySigned=false — the caller should proceed to sign.
//   - If height was already signed with the SAME root: returns
//     alreadySigned=true, err=nil — idempotent (a repeated sign request for
//     a root already committed to is safe; deterministic ECDSA (RFC 6979)
//     makes re-signing produce the IDENTICAL signature bytes anyway).
//   - If height was already signed with a DIFFERENT root: returns an error
//     and does NOT overwrite the record — this is the equivocation
//     guard; the caller MUST NOT sign.
func (s *EquivocationStore) CheckAndRecord(height uint64, rootHex string) (alreadySigned bool, err error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	existing, ok := s.signed[height]
	if ok {
		if existing == rootHex {
			return true, nil
		}
		return false, fmt.Errorf(
			"validator: EQUIVOCATION REFUSED: height=%d already signed root=%s, refusing to sign DIFFERENT root=%s",
			height, existing, rootHex,
		)
	}
	s.signed[height] = rootHex
	if err := s.persist(); err != nil {
		delete(s.signed, height) // don't leave an unpersisted in-memory record
		return false, fmt.Errorf("validator: persist equivocation record: %w", err)
	}
	return false, nil
}

func (s *EquivocationStore) load() error {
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
	var m map[string]string
	if err := json.Unmarshal(data, &m); err != nil {
		return fmt.Errorf("CORRUPT anti-equivocation store %q: %w", s.filePath, err)
	}
	for k, v := range m {
		var height uint64
		if _, err := fmt.Sscanf(k, "%d", &height); err != nil {
			return fmt.Errorf("CORRUPT anti-equivocation store %q: bad height key %q", s.filePath, k)
		}
		s.signed[height] = v
	}
	return nil
}

func (s *EquivocationStore) persist() error {
	if s.filePath == "" {
		return nil
	}
	m := make(map[string]string, len(s.signed))
	for h, root := range s.signed {
		m[fmt.Sprintf("%d", h)] = root
	}
	data, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal: %w", err)
	}
	if err := os.MkdirAll(filepath.Dir(s.filePath), 0o750); err != nil {
		return fmt.Errorf("mkdir: %w", err)
	}
	tmp := s.filePath + ".tmp"
	f, err := os.OpenFile(tmp, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o640)
	if err != nil {
		return fmt.Errorf("open temp: %w", err)
	}
	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		return fmt.Errorf("write temp: %w", err)
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return fmt.Errorf("fsync temp: %w", err)
	}
	if err := f.Close(); err != nil {
		return fmt.Errorf("close temp: %w", err)
	}
	if err := os.Rename(tmp, s.filePath); err != nil {
		return fmt.Errorf("rename: %w", err)
	}
	if dir, derr := os.Open(filepath.Dir(s.filePath)); derr == nil {
		_ = dir.Sync()
		_ = dir.Close()
	}
	return nil
}
