// Package settlementindexer implements B11 (settlement-indexer): watches
// WBTXSettlement's lifecycle events (AgreementCreated/Funded/Filled/
// Cancelled/Refunded -- the MERGED v1 contract, upfront-funded + EIP-2612
// permit modes only; BTX-origin was removed for v1 as an S-14 theft
// vector, so this indexer never needs to reason about a "Created but not
// yet Funded" BTX-origin window) and maintains queryable agreement state.
//
// Purely a read path: this package never calls the contract, only
// observes its events and serves status lookups.
package settlementindexer

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"sync"
)

// Status mirrors IWBTXSettlement.AgreementStatus's reachable-in-v1 values
// (the "Created" ordinal is reserved for v2 BTX-origin and is never
// observed standalone in v1 -- AgreementCreated and AgreementFunded/Filled
// are always emitted in the SAME transaction for both v1 funding modes,
// so an agreement is never durably left in "created" between polls; the
// indexer still models it for a mid-batch/same-poll ordering edge case).
type Status string

const (
	StatusCreated   Status = "created"
	StatusFunded    Status = "funded"
	StatusFilled    Status = "filled"
	StatusCancelled Status = "cancelled"
	StatusRefunded  Status = "refunded"
)

// Agreement is the indexer's view of one settlement agreement's lifecycle.
type Agreement struct {
	AgreementID           string `json:"agreementId"`
	Maker                 string `json:"maker"`
	WbtxRecipient         string `json:"wbtxRecipient"`
	Counterparty          string `json:"counterparty"`
	CounterAsset          string `json:"counterAsset"`
	CounterAssetRecipient string `json:"counterAssetRecipient"`
	WbtxAmount            string `json:"wbtxAmount"`    // decimal string (uint256)
	CounterAmount         string `json:"counterAmount"` // decimal string (uint256)
	Expiry                uint64 `json:"expiry"`
	Salt                  uint64 `json:"salt"`
	MetadataHash          string `json:"metadataHash"`
	Status                Status `json:"status"`
	Filler                string `json:"filler,omitempty"`
	CancelledBy           string `json:"cancelledBy,omitempty"`
	RefundedTo            string `json:"refundedTo,omitempty"`
	RefundedWbtxAmount    string `json:"refundedWbtxAmount,omitempty"`
	CreatedAtBlock        uint64 `json:"createdAtBlock"`
	LastUpdatedAtBlock    uint64 `json:"lastUpdatedAtBlock"`
}

// Store durably persists the indexer's agreement map, keyed by
// agreementId (lower-case hex, "0x"-prefixed).
type Store struct {
	mu         sync.RWMutex
	agreements map[string]Agreement
	filePath   string
}

// NewStore creates (or loads) a Store backed by filePath.
func NewStore(filePath string) (*Store, error) {
	s := &Store{agreements: make(map[string]Agreement), filePath: filePath}
	if err := s.load(); err != nil {
		return nil, fmt.Errorf("settlementindexer: Store: load %s: %w", filePath, err)
	}
	return s, nil
}

// Get returns the agreement for id, if known.
func (s *Store) Get(agreementID string) (Agreement, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	a, ok := s.agreements[agreementID]
	return a, ok
}

// Upsert applies fn to the current record for agreementID (zero value if
// unknown) and persists the result. fn returning ok=false is a no-op (used
// to reject an out-of-order/duplicate event applied twice).
func (s *Store) Upsert(agreementID string, fn func(Agreement) (Agreement, bool)) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	cur := s.agreements[agreementID]
	next, ok := fn(cur)
	if !ok {
		return nil
	}
	s.agreements[agreementID] = next
	return s.persist()
}

// All returns every agreement, sorted by AgreementID.
func (s *Store) All() []Agreement {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]Agreement, 0, len(s.agreements))
	for _, a := range s.agreements {
		out = append(out, a)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].AgreementID < out[j].AgreementID })
	return out
}

func (s *Store) load() error {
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
	var list []Agreement
	if err := json.Unmarshal(data, &list); err != nil {
		return fmt.Errorf("unmarshal: %w", err)
	}
	for _, a := range list {
		s.agreements[a.AgreementID] = a
	}
	return nil
}

func (s *Store) persist() error {
	if s.filePath == "" {
		return nil
	}
	list := make([]Agreement, 0, len(s.agreements))
	for _, a := range s.agreements {
		list = append(list, a)
	}
	sort.Slice(list, func(i, j int) bool { return list[i].AgreementID < list[j].AgreementID })
	data, err := json.MarshalIndent(list, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal: %w", err)
	}
	return atomicWriteFile(s.filePath, data)
}

func atomicWriteFile(path string, data []byte) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o750); err != nil {
		return fmt.Errorf("mkdir %q: %w", filepath.Dir(path), err)
	}
	tmp := path + ".tmp"
	f, err := os.OpenFile(tmp, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o640)
	if err != nil {
		return fmt.Errorf("open temp %q: %w", tmp, err)
	}
	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		return fmt.Errorf("write temp %q: %w", tmp, err)
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return fmt.Errorf("fsync temp %q: %w", tmp, err)
	}
	if err := f.Close(); err != nil {
		return fmt.Errorf("close temp %q: %w", tmp, err)
	}
	if err := os.Rename(tmp, path); err != nil {
		return fmt.Errorf("rename %q: %w", path, err)
	}
	if dir, derr := os.Open(filepath.Dir(path)); derr == nil {
		_ = dir.Sync()
		_ = dir.Close()
	}
	return nil
}
