// Package store provides the lite bridge's durable local state: a
// two-phase, crash-safe "released" ledger (B4 lite-btx-releaser's
// no-double-pay guard) and a durable canonical-object outbox + scan cursor
// (B2 lite-btx-watcher, B3 lite-redeem-watcher, B5 lite-payout-watcher).
//
// released.go is PORTED (not cross-imported — services/bridge-relayer's
// internal packages are not importable outside that module) from
// services/bridge-relayer/internal/settled/store.go, generalized from
// "withdrawal" (EVX-native withdrawal, keyed by WithdrawalID) to "redeem"
// (Ethereum-native RedeemRequested, keyed by redeemId): same two-phase
// intent-before-broadcast / finalize-after-broadcast write discipline, same
// atomic temp-write+fsync+rename+parent-fsync durability, same "a nonce
// present in the ledger in ANY state is NEVER re-broadcast without explicit
// reconciliation" invariant (THREAT-MODEL-PREIMPL.md P0-14 / B-7).
package store

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
)

// ReleaseStatus is the lifecycle state of a released-ledger entry.
type ReleaseStatus string

const (
	// ReleaseInFlight: an intent was durably recorded BEFORE the BTX
	// broadcast. A payout for this redeemId MAY have fired; the txid is
	// not yet known. Requires reconciliation on restart, never a blind
	// re-broadcast.
	ReleaseInFlight ReleaseStatus = "in_flight"
	// ReleaseSettled: the broadcast succeeded and the txid is recorded.
	// This redeemId is paid; it must never be released again.
	ReleaseSettled ReleaseStatus = "settled"
)

// ReleaseEntry records one BTX redeem-payout release intent and (once
// broadcast) its settlement.
type ReleaseEntry struct {
	// RedeemIDHex is the full on-chain redeemId (bytes32 or uint256,
	// lower-case hex with 0x prefix) — the ledger key. Keying by the FULL
	// identifier (not a truncated nonce) makes a collision
	// cryptographically impossible, mirroring the bridge-relayer
	// CYCLE-126 fix this package is ported from.
	RedeemIDHex string `json:"redeemIdHex"`
	// BTXTxID is the txid of the broadcast BTX release transaction. Set
	// BEFORE broadcast (deterministically computed from SignedRawHex via
	// decoderawtransaction), not after -- see internal/releaser: this is
	// what lets a restart rebroadcast the IDENTICAL signed bytes (same
	// txid, safe/idempotent) instead of needing to scan wallet history to
	// reconcile.
	BTXTxID string `json:"btxTxId"`
	// SignedRawHex is the fully signed raw BTX transaction hex, persisted
	// BEFORE broadcast so a crash between "signed" and "broadcast
	// confirmed" can safely rebroadcast the EXACT same bytes on restart
	// (idempotent: btxd either accepts it once, or reports it already
	// known -- either way no double-pay, since it is the same tx).
	SignedRawHex string `json:"signedRawHex,omitempty"`
	// AmountSatoshis echoes the released amount.
	AmountSatoshis uint64 `json:"amountSatoshis"`
	// DestinationScriptPubKey is the raw BTX P2MR script paid (0x52 0x20
	// <root>), preserved per LITE-SPEC §20 ("RedeemRequested currently
	// emits bytes btxDestination... the redeem watcher must preserve this
	// raw script").
	DestinationScriptPubKey string `json:"destinationScriptPubKey"`
	// EthBlockNumber is the Ethereum block the RedeemRequested event was
	// observed in.
	EthBlockNumber uint64 `json:"ethBlockNumber"`
	// Status is the lifecycle state. Empty/missing is treated as
	// ReleaseSettled for backward compatibility with ledgers written
	// before this field existed.
	Status ReleaseStatus `json:"status,omitempty"`
}

func (e ReleaseEntry) normalizedStatus() ReleaseStatus {
	if e.Status == "" {
		return ReleaseSettled
	}
	return e.Status
}

// ReleaseStore is a thread-safe, crash-safe, persistent no-double-pay
// ledger for B4 (lite-btx-releaser).
type ReleaseStore struct {
	mu       sync.RWMutex
	entries  map[string]ReleaseEntry // normalized redeemId hex -> entry
	filePath string
}

func normReleaseKey(redeemIDHex string) string {
	return strings.ToLower(strings.TrimPrefix(strings.TrimPrefix(redeemIDHex, "0x"), "0X"))
}

// NewReleaseStore creates a ReleaseStore backed by filePath (loaded if it
// exists; created on first write otherwise). An empty filePath selects
// in-memory-only mode (tests).
func NewReleaseStore(filePath string) (*ReleaseStore, error) {
	s := &ReleaseStore{entries: make(map[string]ReleaseEntry), filePath: filePath}
	if err := s.load(); err != nil {
		return nil, fmt.Errorf("store: ReleaseStore: load %s: %w", filePath, err)
	}
	return s, nil
}

// IsSettled returns (entry, true) only if redeemId is FULLY settled
// (broadcast succeeded, txid recorded).
func (s *ReleaseStore) IsSettled(redeemIDHex string) (ReleaseEntry, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	e, ok := s.entries[normReleaseKey(redeemIDHex)]
	if !ok || e.normalizedStatus() != ReleaseSettled {
		return ReleaseEntry{}, false
	}
	return e, true
}

// IsInFlight returns (entry, true) if an intent was durably recorded for
// redeemId but not yet finalized (no txid yet) — the crash window where a
// broadcast MAY have fired and reconciliation (not a blind re-broadcast) is
// required.
func (s *ReleaseStore) IsInFlight(redeemIDHex string) (ReleaseEntry, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	e, ok := s.entries[normReleaseKey(redeemIDHex)]
	if !ok || e.normalizedStatus() != ReleaseInFlight {
		return ReleaseEntry{}, false
	}
	return e, true
}

// IsKnown reports whether redeemId is present in ANY state.
func (s *ReleaseStore) IsKnown(redeemIDHex string) bool {
	s.mu.RLock()
	defer s.mu.RUnlock()
	_, ok := s.entries[normReleaseKey(redeemIDHex)]
	return ok
}

// MarkIntent durably records a release INTENT (ReleaseInFlight) BEFORE the
// BTX broadcast. A no-op if redeemId is already known (an existing settled
// entry is never downgraded).
//
// Unlike the settled-ledger design this package generalizes from (where
// the txid is only known AFTER broadcast), internal/releaser computes the
// deterministic txid (via decoderawtransaction on the already-fully-signed
// hex) BEFORE broadcasting and passes it here so a crash between
// MarkIntent and the broadcast call can rebroadcast the IDENTICAL signed
// bytes on restart — MarkIntent therefore preserves entry.BTXTxID/
// SignedRawHex as given, rather than forcing them empty.
func (s *ReleaseStore) MarkIntent(entry ReleaseEntry) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	k := normReleaseKey(entry.RedeemIDHex)
	if _, exists := s.entries[k]; exists {
		return nil
	}
	entry.Status = ReleaseInFlight
	s.entries[k] = entry
	return s.persist()
}

// Finalize records a successful broadcast (ReleaseSettled + txid). A no-op
// if already settled (the first txid wins — idempotent).
func (s *ReleaseStore) Finalize(entry ReleaseEntry) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	k := normReleaseKey(entry.RedeemIDHex)
	if existing, exists := s.entries[k]; exists && existing.normalizedStatus() == ReleaseSettled {
		return nil
	}
	entry.Status = ReleaseSettled
	s.entries[k] = entry
	return s.persist()
}

// ClearIntent removes an in-flight intent after reconciliation proves no
// on-chain release fired, so the normal release path may re-attempt it. It
// refuses to clear a fully-settled entry (the double-pay guard).
func (s *ReleaseStore) ClearIntent(redeemIDHex string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	k := normReleaseKey(redeemIDHex)
	e, ok := s.entries[k]
	if !ok {
		return nil
	}
	if e.normalizedStatus() == ReleaseSettled {
		return nil
	}
	delete(s.entries, k)
	return s.persist()
}

// All returns a snapshot of every entry.
func (s *ReleaseStore) All() []ReleaseEntry {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]ReleaseEntry, 0, len(s.entries))
	for _, e := range s.entries {
		out = append(out, e)
	}
	return out
}

func (s *ReleaseStore) load() error {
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
	var entries []ReleaseEntry
	if err := json.Unmarshal(data, &entries); err != nil {
		return fmt.Errorf("unmarshal: %w", err)
	}
	for _, e := range entries {
		s.entries[normReleaseKey(e.RedeemIDHex)] = e
	}
	return nil
}

// persist writes the in-memory map to disk atomically and durably
// (temp-write -> fsync -> rename -> fsync(parent dir)) — see
// services/bridge-relayer/internal/settled/store.go's persist for the full
// power-loss-durability rationale this is ported from. Must be called with
// s.mu held.
func (s *ReleaseStore) persist() error {
	if s.filePath == "" {
		return nil
	}
	entries := make([]ReleaseEntry, 0, len(s.entries))
	for _, e := range s.entries {
		entries = append(entries, e)
	}
	data, err := json.MarshalIndent(entries, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal: %w", err)
	}
	return atomicWriteFile(s.filePath, data)
}

// atomicWriteFile is the shared durable-write primitive (temp file ->
// fsync -> rename -> fsync(parent dir)) used by both ReleaseStore and
// Outbox/Cursor in this package.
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
	if err := fsyncDir(path); err != nil {
		return fmt.Errorf("fsync dir: %w", err)
	}
	return nil
}

func fsyncDir(path string) error {
	dir := filepath.Dir(path)
	d, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer d.Close() //nolint:errcheck
	if err := d.Sync(); err != nil {
		if errors.Is(err, syscall.EINVAL) || errors.Is(err, syscall.ENOTSUP) {
			return nil
		}
		return err
	}
	return nil
}
