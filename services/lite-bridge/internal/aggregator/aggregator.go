package aggregator

import (
	"context"
	"encoding/hex"
	"fmt"
	"log"
	"sync"

	"github.com/evx/eth-wbtx-lite-bridge/internal/store"
	"github.com/evx/eth-wbtx-proof-producer/pkg/canonical"
	"github.com/evx/eth-wbtx-proof-producer/pkg/proof"
)

// Config configures one Aggregator instance.
type Config struct {
	Domain     proof.ProofDomain
	Threshold  int // minimum approving signatures required to publish a checkpoint
	Validators []Signer
}

// Aggregator ingests finalized canonical objects, builds canonical Merkle
// batches (pkg/proof.BuildBatch — the exact on-chain-leaf/root-parity
// logic, B-1/P0-12), collects validator quorum signatures, and serves
// proof lookups.
type Aggregator struct {
	cfg         Config
	pending     *store.Outbox
	checkpoints *CheckpointStore
	logger      *log.Logger

	mu         sync.Mutex
	committed  map[string]bool // object HashHex() -> already included in a published checkpoint
	nextHeight uint64
}

// New creates an Aggregator, rebuilding its committed-object set from every
// already-published checkpoint in checkpoints.
func New(cfg Config, pending *store.Outbox, checkpoints *CheckpointStore, logger *log.Logger) *Aggregator {
	if logger == nil {
		logger = log.Default()
	}
	a := &Aggregator{
		cfg:         cfg,
		pending:     pending,
		checkpoints: checkpoints,
		logger:      logger,
		committed:   map[string]bool{},
	}
	for _, rec := range checkpoints.All() {
		for _, obj := range rec.Objects {
			a.committed[obj.HashHex()] = true
		}
	}
	a.nextHeight = checkpoints.LatestHeight() + 1
	return a
}

// Ingest durably records obj (idempotent by object hash) as a candidate
// for the next checkpoint. A duplicate ingestion of an object ALREADY
// included in a past checkpoint is a harmless no-op (never re-batched).
func (a *Aggregator) Ingest(obj canonical.Object) (added bool, err error) {
	if err := obj.Validate(); err != nil {
		return false, fmt.Errorf("aggregator: ingest: invalid object: %w", err)
	}
	a.mu.Lock()
	if a.committed[obj.HashHex()] {
		a.mu.Unlock()
		return false, nil
	}
	a.mu.Unlock()
	return a.pending.Put(obj)
}

// pendingObjects returns every pending object not yet committed to a past
// checkpoint, in canonical (BlockHeight, HashHex) order.
func (a *Aggregator) pendingObjects() []canonical.Object {
	a.mu.Lock()
	defer a.mu.Unlock()
	all := a.pending.All()
	out := make([]canonical.Object, 0, len(all))
	for _, obj := range all {
		if !a.committed[obj.HashHex()] {
			out = append(out, obj)
		}
	}
	return out
}

// BuildAndSignNextCheckpoint builds a batch over every pending
// (not-yet-committed) object, requests signatures from every configured
// validator (sequentially, stopping once threshold approvals are
// collected), and — only if quorum is reached — durably publishes the
// checkpoint. Returns ok=false (not an error) if there are no pending
// objects, or if quorum was not reached (the batch is simply not
// published; pending objects remain pending for the next attempt).
func (a *Aggregator) BuildAndSignNextCheckpoint(ctx context.Context) (rec CheckpointRecord, ok bool, err error) {
	objects := a.pendingObjects()
	if len(objects) == 0 {
		return CheckpointRecord{}, false, nil
	}

	a.mu.Lock()
	height := a.nextHeight
	a.mu.Unlock()

	batch, err := proof.BuildBatch(height, objects, a.cfg.Domain)
	if err != nil {
		return CheckpointRecord{}, false, fmt.Errorf("aggregator: BuildBatch: %w", err)
	}
	rootHex := "0x" + hex.EncodeToString(batch.Root[:])

	var sigs []Signature
	for _, v := range a.cfg.Validators {
		approved, sig, err := v.RequestSignature(ctx, SignRequest{
			CheckpointHeight: height, Root: rootHex, ObjectCount: len(objects), Objects: objects,
		})
		if err != nil {
			a.logger.Printf("aggregator: validator %s sign request failed: %v", v.Address(), err)
			continue
		}
		if !approved {
			a.logger.Printf("aggregator: validator %s declined to sign checkpoint height=%d", v.Address(), height)
			continue
		}
		sigs = append(sigs, Signature{Validator: v.Address(), Signature: sig})
		if len(sigs) >= a.cfg.Threshold {
			break
		}
	}

	if len(sigs) < a.cfg.Threshold {
		a.logger.Printf("aggregator: checkpoint height=%d did not reach quorum (%d/%d); not publishing",
			height, len(sigs), a.cfg.Threshold)
		return CheckpointRecord{}, false, nil
	}

	rec = CheckpointRecord{CheckpointHeight: height, Root: rootHex, Objects: objects, Signatures: sigs}
	if err := a.checkpoints.Save(rec); err != nil {
		return CheckpointRecord{}, false, fmt.Errorf("aggregator: save checkpoint: %w", err)
	}

	a.mu.Lock()
	for _, obj := range objects {
		a.committed[obj.HashHex()] = true
	}
	a.nextHeight = height + 1
	a.mu.Unlock()

	a.logger.Printf("aggregator: published checkpoint height=%d root=%s objects=%d signatures=%d/%d",
		height, rootHex, len(objects), len(sigs), len(a.cfg.Validators))
	return rec, true, nil
}

// ProofResponse is LITE-SPEC §12.4's /v1/proofs/{deposit,payout} response
// shape.
type ProofResponse struct {
	CheckpointHeight uint64   `json:"checkpointHeight"`
	Root             string   `json:"root"`
	Leaf             string   `json:"leaf"`
	Proof            []string `json:"proof"`
	ProofMode        string   `json:"proofMode"`
}

// FindDepositProof looks up the inclusion proof for a deposit identified
// by (sourceChainId, txid, vout), searching every published checkpoint.
// ok=false means no checkpoint yet contains a matching, confirmed deposit
// object (LITE-SPEC §12.4 semantics: absence is not an error).
func (a *Aggregator) FindDepositProof(sourceChainID uint64, txid string, vout uint32) (ProofResponse, bool, error) {
	return a.findProof(func(o canonical.Object) bool {
		return o.Kind == canonical.KindDeposit && o.SourceChainID == sourceChainID &&
			hexEqual(o.Txid, txid) && o.Vout == vout
	})
}

// FindPayoutProof looks up the inclusion proof for a payout identified by
// redeemId.
func (a *Aggregator) FindPayoutProof(redeemID uint64) (ProofResponse, bool, error) {
	return a.findProof(func(o canonical.Object) bool {
		return o.Kind == canonical.KindPayout && o.RedeemID == redeemID
	})
}

func (a *Aggregator) findProof(match func(canonical.Object) bool) (ProofResponse, bool, error) {
	for _, rec := range a.checkpoints.All() {
		for _, obj := range rec.Objects {
			if !match(obj) {
				continue
			}
			batch, err := proof.BuildBatch(rec.CheckpointHeight, rec.Objects, a.cfg.Domain)
			if err != nil {
				return ProofResponse{}, false, fmt.Errorf("aggregator: rebuild batch for checkpoint %d: %w", rec.CheckpointHeight, err)
			}
			leaf, err := proof.LeafFor(obj, a.cfg.Domain)
			if err != nil {
				return ProofResponse{}, false, fmt.Errorf("aggregator: leaf for object: %w", err)
			}
			mp, ok := batch.ProofFor(obj)
			if !ok {
				return ProofResponse{}, false, fmt.Errorf("aggregator: object matched checkpoint %d but has no proof (inconsistent state)", rec.CheckpointHeight)
			}
			proofHex := make([]string, len(mp))
			for i, p := range mp {
				proofHex[i] = "0x" + hex.EncodeToString(p[:])
			}
			return ProofResponse{
				CheckpointHeight: rec.CheckpointHeight,
				Root:             rec.Root,
				Leaf:             "0x" + hex.EncodeToString(leaf[:]),
				Proof:            proofHex,
				ProofMode:        "0x" + hex.EncodeToString(a.cfg.Domain.ProofMode[:]),
			}, true, nil
		}
	}
	return ProofResponse{}, false, nil
}

// Checkpoint returns the published checkpoint at height, if any.
func (a *Aggregator) Checkpoint(height uint64) (CheckpointRecord, bool) {
	return a.checkpoints.Get(height)
}

func hexEqual(a, b string) bool {
	na := trimHexPrefix(a)
	nb := trimHexPrefix(b)
	return len(na) == len(nb) && equalFold(na, nb)
}

func trimHexPrefix(s string) string {
	if len(s) >= 2 && (s[0:2] == "0x" || s[0:2] == "0X") {
		return s[2:]
	}
	return s
}

func equalFold(a, b string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		ca, cb := a[i], b[i]
		if ca >= 'A' && ca <= 'Z' {
			ca += 'a' - 'A'
		}
		if cb >= 'A' && cb <= 'Z' {
			cb += 'a' - 'A'
		}
		if ca != cb {
			return false
		}
	}
	return true
}
