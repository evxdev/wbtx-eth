package feed

import (
	"context"
	"fmt"

	"github.com/evx/eth-wbtx-proof-producer/pkg/canonical"
)

// LiveFeed implements canonical.Feed over exactly ONE aggregator-published
// checkpoint at a time (the same object-list shape canonical.FileSourceFeed
// already exercises against pkg/proof.Engine, whose reorg/durability tests
// this package therefore inherits unmodified). Advance polls the aggregator
// for the next not-yet-seen checkpoint and, once found, atomically swaps in
// that checkpoint's full object list — never partially, so a daemon that
// crashes mid-checkpoint always resumes against the SAME object set (and
// the SAME root) it started draining, per Engine's deliver-then-commit
// cursor contract.
//
// A LiveFeed is deliberately single-checkpoint-scoped rather than an
// unbounded multi-checkpoint stream: pkg/proof.Batch (built once per
// checkpoint via pkg/proof.BuildBatch) bakes in one root/height for every
// leaf's proof, so the daemon loop (cmd/proof-producer's `daemon`
// subcommand) rebuilds a fresh pkg/proof.Batch + pkg/proof.Engine each time
// Advance reports a new checkpoint, and fully drains it (every object
// mined) before advancing again. Engine itself is completely unchanged.
type LiveFeed struct {
	client *AggregatorClient

	// nextHeight is the next checkpoint height Advance will try to fetch.
	nextHeight uint64

	haveCurrent bool
	current     CheckpointRecord

	// accumulated is the FULL canonical-object history across every
	// checkpoint this LiveFeed has ever advanced through (not just the
	// active one). Engine.reorgCheck/rewind can walk the cursor back past
	// a checkpoint boundary (e.g. after a genuine BTX reorg), so
	// Tip/BlockHashAt/Next must stay answerable for every height the
	// engine has EVER durably recorded, not merely the current
	// checkpoint's objects — a fresh single-checkpoint feed would make
	// BlockHashAt fail for any height the LiveFeed has since moved past.
	accumulated []canonical.Object
	inner       *canonical.FileSourceFeed
}

// NewLiveFeed creates a LiveFeed that will fetch checkpoints starting at
// startHeight (typically the last checkpoint height a durable
// daemon-level cursor recorded, plus one — see cmd/proof-producer's
// `daemon` subcommand).
func NewLiveFeed(client *AggregatorClient, startHeight uint64) *LiveFeed {
	return &LiveFeed{client: client, nextHeight: startHeight}
}

// Advance polls the aggregator for the checkpoint at this LiveFeed's
// pending height. If published, it becomes the feed's active checkpoint
// (advanced=true) and the pending height moves to height+1. If not yet
// published, advanced=false, err=nil — the caller should back off and
// retry later; this is NOT an error condition.
func (f *LiveFeed) Advance(ctx context.Context) (advanced bool, err error) {
	rec, ok, err := f.client.FetchCheckpoint(ctx, f.nextHeight)
	if err != nil {
		return false, fmt.Errorf("feed: fetch checkpoint %d: %w", f.nextHeight, err)
	}
	if !ok {
		return false, nil
	}
	if len(rec.Objects) == 0 {
		return false, fmt.Errorf("feed: checkpoint %d published with zero objects", rec.CheckpointHeight)
	}
	f.current = rec
	f.accumulated = append(f.accumulated, rec.Objects...)
	f.inner = canonical.NewFileSourceFeed(f.accumulated)
	f.haveCurrent = true
	f.nextHeight = rec.CheckpointHeight + 1
	return true, nil
}

// Current returns the active checkpoint record, if any (ok=false before
// the first successful Advance).
func (f *LiveFeed) Current() (CheckpointRecord, bool) {
	return f.current, f.haveCurrent
}

// Tip implements canonical.Feed by delegating to the active checkpoint's
// object set (the aggregator only ever publishes objects its validators
// have already independently confirmed final — see
// THREAT-MODEL-PREIMPL.md P0-13 — so every object in an active checkpoint
// is, by construction, at least as mature as the checkpoint itself; the
// live daemon is expected to run with --min-confirmations 0
// --allow-zero-confirmations, since re-imposing a confirmation-depth gate
// here would be redundant with the validator quorum's own finality check).
func (f *LiveFeed) Tip() (uint64, error) {
	if !f.haveCurrent {
		return 0, fmt.Errorf("feed: no checkpoint loaded yet; call Advance first")
	}
	return f.inner.Tip()
}

// BlockHashAt implements canonical.Feed.
func (f *LiveFeed) BlockHashAt(h uint64) (string, error) {
	if !f.haveCurrent {
		return "", fmt.Errorf("feed: no checkpoint loaded yet; call Advance first")
	}
	return f.inner.BlockHashAt(h)
}

// Next implements canonical.Feed.
func (f *LiveFeed) Next(afterHeight uint64, afterObjectHash string) (canonical.Object, bool, error) {
	if !f.haveCurrent {
		return canonical.Object{}, false, nil
	}
	return f.inner.Next(afterHeight, afterObjectHash)
}

// Drained reports whether every object in the active checkpoint has a
// StatusMined submission record in state — i.e., the engine has nothing
// left to do against the current checkpoint and the daemon may call
// Advance for the next one. Mirrors cmd/proof-producer's existing
// planDrained helper (single-plan `run` mode) so the daemon loop and the
// one-shot CLI agree on what "fully drained" means.
func (f *LiveFeed) Drained(mined func(objectHashHex string) bool) bool {
	if !f.haveCurrent {
		return false
	}
	for _, obj := range f.current.Objects {
		if !mined(obj.HashHex()) {
			return false
		}
	}
	return true
}
