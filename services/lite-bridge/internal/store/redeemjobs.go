package store

import (
	"encoding/json"
	"fmt"
	"os"
	"sort"
	"sync"
)

// RedeemJob is one pending BTX payout job created by B3 (lite-redeem-
// watcher) from an Ethereum RedeemRequested event, and consumed by B4
// (lite-btx-releaser).
//
// DestinationScriptPubKey preserves the RAW BTX P2MR script from the
// event's `bytes btxDestination` field verbatim (LITE-SPEC §20: "the
// bridge stores the destination hash for proof verification but the BTX
// release worker needs the actual script to build the payout
// transaction") -- DestinationHash alone (what the contract stores) is
// NOT enough to build a payout transaction.
type RedeemJob struct {
	RedeemID                uint64 `json:"redeemId"`
	From                    string `json:"from"`
	AmountSat               uint64 `json:"amountSat"`
	AmountWbtxDecimal       string `json:"amountWbtxDecimal"`
	DestinationScriptPubKey string `json:"destinationScriptPubKey"`
	DestinationHash         string `json:"destinationHash"`
	EthBlockNumber          uint64 `json:"ethBlockNumber"`
	EthTxHash               string `json:"ethTxHash"`
	EthLogIndex             uint64 `json:"ethLogIndex"`
}

// RedeemJobStore is a durable, idempotent, one-job-per-redeemId store.
// PORTED durability discipline (atomic temp-write+fsync+rename+parent-
// fsync) shared with Outbox/ReleaseStore in this package.
type RedeemJobStore struct {
	mu       sync.Mutex
	jobs     map[uint64]RedeemJob
	filePath string
}

// NewRedeemJobStore creates a RedeemJobStore backed by filePath (loaded if
// present).
func NewRedeemJobStore(filePath string) (*RedeemJobStore, error) {
	s := &RedeemJobStore{jobs: make(map[uint64]RedeemJob), filePath: filePath}
	if err := s.load(); err != nil {
		return nil, fmt.Errorf("store: RedeemJobStore: load %s: %w", filePath, err)
	}
	return s, nil
}

// Put durably records job if no job for this RedeemID already exists.
// Returns added=false (a no-op) if a job for this redeemId is already
// known -- LITE-SPEC §7.5's "never create two active payout jobs for the
// same redeem ID".
func (s *RedeemJobStore) Put(job RedeemJob) (added bool, err error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, exists := s.jobs[job.RedeemID]; exists {
		return false, nil
	}
	s.jobs[job.RedeemID] = job
	if err := s.persist(); err != nil {
		return false, err
	}
	return true, nil
}

// Get returns the job for redeemId, if any.
func (s *RedeemJobStore) Get(redeemID uint64) (RedeemJob, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	j, ok := s.jobs[redeemID]
	return j, ok
}

// All returns every job, sorted by RedeemID.
func (s *RedeemJobStore) All() []RedeemJob {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]RedeemJob, 0, len(s.jobs))
	for _, j := range s.jobs {
		out = append(out, j)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].RedeemID < out[j].RedeemID })
	return out
}

func (s *RedeemJobStore) load() error {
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
	var jobs []RedeemJob
	if err := json.Unmarshal(data, &jobs); err != nil {
		return fmt.Errorf("unmarshal: %w", err)
	}
	for _, j := range jobs {
		s.jobs[j.RedeemID] = j
	}
	return nil
}

func (s *RedeemJobStore) persist() error {
	if s.filePath == "" {
		return nil
	}
	jobs := make([]RedeemJob, 0, len(s.jobs))
	for _, j := range s.jobs {
		jobs = append(jobs, j)
	}
	sort.Slice(jobs, func(i, j int) bool { return jobs[i].RedeemID < jobs[j].RedeemID })
	data, err := json.MarshalIndent(jobs, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal: %w", err)
	}
	return atomicWriteFile(s.filePath, data)
}
