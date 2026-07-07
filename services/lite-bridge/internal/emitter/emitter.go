// Package emitter implements B8 (lite-checkpoint-emitter): ARCHITECTURE.md
// B8, LITE-STANDALONE-BRIDGE-SPEC.md §7.10/§11.6. It reads signed
// checkpoints the aggregator (B6) has published, submits them to
// EVXValidatorLightClient.submitCheckpoint, and durably advances its
// cursor ONLY after Ethereum confirms the submission (B-10: submit-then-
// commit, so a crash between broadcast and confirmation is safely
// resumable without a double submit -- reattaching a pending tx hash
// rather than rebroadcasting, the same discipline pkg/proof.Engine uses).
package emitter

import (
	"context"
	"encoding/hex"
	"fmt"
	"log"
	"strings"

	"github.com/evx/eth-wbtx-lite-bridge/internal/ethrpc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/store"
	"github.com/evx/eth-wbtx-proof-producer/pkg/feed"
	"github.com/evx/eth-wbtx-proof-producer/pkg/leaf"
)

var latestHeightSelector = leaf.Selector("latestHeight()")

// Config configures one Emitter instance.
type Config struct {
	LightClientAddress string
	From               string // unlocked sender address (dev/simulator posture, matching proof-producer's rpcclient)
}

// Emitter submits aggregator-published checkpoints to the light client.
type Emitter struct {
	eth       ethrpc.Client
	aggClient *feed.AggregatorClient
	cfg       Config
	cursor    *store.CursorStore // LastHeight = last checkpoint height submit-then-committed
	// pendingTx reattaches a pending submission WITHIN one process
	// lifetime (no rebroadcast while polling for its receipt). It is
	// deliberately in-memory, not persisted: the real crash-safety net is
	// on-chain, not client-side -- EVXValidatorLightClient.submitCheckpoint
	// itself rejects height<=latestHeight (StaleCheckpoint), so a restart
	// that re-derives and resubmits the identical calldata for an
	// already-accepted height simply reverts harmlessly (wasted gas, never
	// a double effect); the cursor only advances after OUR OWN receipt
	// confirms status==1, so a crash before that always safely retries.
	pendingTx map[uint64]string
	logger    *log.Logger
}

// New creates an Emitter.
func New(eth ethrpc.Client, aggClient *feed.AggregatorClient, cfg Config, cursor *store.CursorStore, logger *log.Logger) *Emitter {
	if logger == nil {
		logger = log.Default()
	}
	return &Emitter{eth: eth, aggClient: aggClient, cfg: cfg, cursor: cursor, pendingTx: map[uint64]string{}, logger: logger}
}

// ProcessNext advances at most one checkpoint: fetches the next
// not-yet-submitted checkpoint from the aggregator, verifies it is
// strictly greater than the light client's on-chain latestHeight()
// (monotonic — a stale/rolled-back checkpoint can never be submitted),
// submits it, and advances the durable cursor ONLY once the submission
// transaction is confirmed mined. Returns submitted=true iff a checkpoint
// was newly confirmed this call.
func (e *Emitter) ProcessNext(ctx context.Context) (submitted bool, err error) {
	cursorState, err := e.cursor.Load()
	if err != nil {
		return false, fmt.Errorf("emitter: load cursor: %w", err)
	}
	nextHeight := cursorState.LastHeight + 1

	rec, ok, err := e.aggClient.FetchCheckpoint(ctx, nextHeight)
	if err != nil {
		return false, fmt.Errorf("emitter: fetch checkpoint %d: %w", nextHeight, err)
	}
	if !ok {
		return false, nil
	}
	if len(rec.Signatures) == 0 {
		return false, fmt.Errorf("emitter: checkpoint %d has zero signatures; refusing to submit", nextHeight)
	}

	latest, err := e.latestHeightOnChain(ctx)
	if err != nil {
		return false, fmt.Errorf("emitter: read latestHeight(): %w", err)
	}
	if rec.CheckpointHeight <= latest {
		// The checkpoint is already confirmed on-chain -- almost certainly
		// this process (or a prior instance) mined the submission but
		// crashed before cursor.Save (B-10's resumability boundary), so the
		// cursor is stale relative to chain state. Treat this as idempotent
		// success rather than a permanent error: erroring here would wedge
		// the emitter forever, since submitCheckpoint itself rejects
		// height<=latestHeight (StaleCheckpoint) so this height can never
		// be (re)submitted, and ProcessNext would keep re-fetching the same
		// already-settled record on every call. Advance the cursor past it
		// and move on -- no resubmission happens on this path.
		delete(e.pendingTx, rec.CheckpointHeight)
		if err := e.cursor.Save(store.ScanCursor{LastHeight: rec.CheckpointHeight}); err != nil {
			return false, fmt.Errorf("emitter: save cursor for already-confirmed checkpoint %d: %w", rec.CheckpointHeight, err)
		}
		e.logger.Printf("emitter: checkpoint height=%d already confirmed on-chain (latestHeight=%d); advancing cursor without resubmitting", rec.CheckpointHeight, latest)
		return true, nil
	}

	root, err := decodeHexRoot(rec.Root)
	if err != nil {
		return false, fmt.Errorf("emitter: decode checkpoint root: %w", err)
	}
	sigBytes := make([][]byte, len(rec.Signatures))
	for i, s := range rec.Signatures {
		b, err := hex.DecodeString(strings.TrimPrefix(s.Signature, "0x"))
		if err != nil {
			return false, fmt.Errorf("emitter: decode signature %d: %w", i, err)
		}
		sigBytes[i] = b
	}
	calldata := EncodeSubmitCheckpointCalldata(rec.CheckpointHeight, root, sigBytes)

	txHash, pending := e.pendingTx[rec.CheckpointHeight]
	if !pending {
		txHash, err = e.eth.SendTransaction(ctx, e.cfg.From, e.cfg.LightClientAddress, calldata)
		if err != nil {
			return false, fmt.Errorf("emitter: submit checkpoint %d: %w", rec.CheckpointHeight, err)
		}
		e.pendingTx[rec.CheckpointHeight] = txHash
		e.logger.Printf("emitter: submitted checkpoint height=%d tx=%s", rec.CheckpointHeight, txHash)
	}

	status, found, err := e.eth.TransactionReceipt(ctx, txHash)
	if err != nil {
		return false, fmt.Errorf("emitter: receipt %s: %w", txHash, err)
	}
	if !found {
		return false, nil // still pending; caller retries later
	}
	if status != 1 {
		delete(e.pendingTx, rec.CheckpointHeight)
		return false, fmt.Errorf("emitter: checkpoint %d submission tx=%s mined with failure status", rec.CheckpointHeight, txHash)
	}

	delete(e.pendingTx, rec.CheckpointHeight)
	if err := e.cursor.Save(store.ScanCursor{LastHeight: rec.CheckpointHeight}); err != nil {
		return false, fmt.Errorf("emitter: save cursor: %w", err)
	}
	e.logger.Printf("emitter: checkpoint height=%d confirmed tx=%s", rec.CheckpointHeight, txHash)
	return true, nil
}

func (e *Emitter) latestHeightOnChain(ctx context.Context) (uint64, error) {
	ret, err := e.eth.Call(ctx, e.cfg.LightClientAddress, leaf.EncodeCall(latestHeightSelector, nil))
	if err != nil {
		return 0, err
	}
	if len(ret) < 32 {
		return 0, fmt.Errorf("return data too short: %d bytes", len(ret))
	}
	word := ret[len(ret)-32:]
	for _, b := range word[:24] {
		if b != 0 {
			return 0, fmt.Errorf("latestHeight() overflows uint64")
		}
	}
	var v uint64
	for _, b := range word[24:32] {
		v = v<<8 | uint64(b)
	}
	return v, nil
}

func decodeHexRoot(s string) ([32]byte, error) {
	var out [32]byte
	s = strings.TrimPrefix(s, "0x")
	b, err := hex.DecodeString(s)
	if err != nil {
		return out, err
	}
	if len(b) != 32 {
		return out, fmt.Errorf("expected 32 bytes, got %d", len(b))
	}
	copy(out[:], b)
	return out, nil
}
