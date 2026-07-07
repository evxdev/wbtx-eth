// Package producer implements the durable EVX_LC proof-producer engine
// (Wave-C R2): for each BTX/EVX source object (a deposit to mint, or an
// already-executed payout fulfilling a pending redeem) it builds the
// Merkle-inclusion proof against a checkpoint's committed root, broadcasts
// the corresponding EthereumWBTXBridge call, and durably advances a cursor
// ONLY once the broadcast tx is confirmed mined — so a crash at any point
// between "build proof" and "cursor advanced" is safely resumable without
// ever double-submitting (deliver-then-commit).
package proof

import (
	"context"
	"fmt"
	"log"

	"github.com/evx/eth-wbtx-proof-producer/internal/rpcclient"
	"github.com/evx/eth-wbtx-proof-producer/pkg/canonical"
)

// TargetConfig configures where/how the engine broadcasts one Kind of
// source object.
type TargetConfig struct {
	BridgeAddress      string
	ProofMode          [32]byte
	Expiry             uint64
	DestinationChainID uint64 // deposit-only (MintParams.destinationChainId)
}

// Engine is the durable proof-producer loop. Feed/RPC are interfaces so
// engine_test.go can inject fully in-memory fakes (no live chain, per the
// Wave-C spec).
type Engine struct {
	Feed             canonical.Feed
	RPC              rpcclient.Client
	Cursor           *CursorStore
	Batch            Batch
	MinConfirmations uint64
	From             string
	Mint             TargetConfig
	Redeem           TargetConfig
	Logger           *log.Logger
}

func (e *Engine) logf(format string, args ...interface{}) {
	if e.Logger != nil {
		e.Logger.Printf(format, args...)
	}
}

// ProcessNext advances the engine by (at most) one source object:
//
//  1. reorg check against the last committed height;
//  2. fetch the next unprocessed object (fail closed on a malformed one —
//     the cursor is NOT advanced and no broadcast happens);
//  3. require MinConfirmations before treating it as final;
//  4. deliver-then-commit: record pending -> broadcast -> record tx hash ->
//     poll receipt -> commit (advance cursor) only on a mined (status==1)
//     receipt. A previously pending/mined record for the SAME object hash is
//     reattached instead of rebroadcast.
//
// It returns processed=true iff the cursor advanced (one object fully
// committed). processed=false with err==nil means "no progress available
// right now" (nothing to do, still immature, or still awaiting a receipt) —
// safe to call again later. processed=false with err!=nil means a real
// failure (malformed object, broadcast/RPC error, or a mined-but-reverted
// tx) that a human/retry policy should look at.
func (e *Engine) ProcessNext(ctx context.Context) (processed bool, err error) {
	state, err := e.Cursor.Load()
	if err != nil {
		return false, err
	}

	if state.LastProcessedSourceHeight > 0 {
		state, err = e.reorgCheck(state)
		if err != nil {
			return false, err
		}
	}

	tip, err := e.Feed.Tip()
	if err != nil {
		return false, fmt.Errorf("producer: feed tip: %w", err)
	}

	obj, ok, err := e.Feed.Next(state.LastProcessedSourceHeight, state.LastProcessedSourceObjectHash)
	if err != nil {
		return false, fmt.Errorf("producer: feed next: %w", err)
	}
	if !ok {
		return false, nil
	}

	// Fail-closed on a malformed source object: never broadcast, never
	// advance the cursor. (R11-service decimals validation lives in
	// canonical.Object.Validate — an AmountWbtxHint disagreeing with
	// amountSat*1e10 is rejected here too.)
	if err := obj.Validate(); err != nil {
		return false, fmt.Errorf("producer: malformed source object at height %d: %w", obj.BlockHeight, err)
	}

	if obj.BlockHeight > tip {
		return false, fmt.Errorf("producer: source object at height %d exceeds feed tip %d", obj.BlockHeight, tip)
	}
	confirmations := tip - obj.BlockHeight
	key := obj.HashHex()
	rec, exists := state.Submissions[key]
	if exists && rec.Status == StatusPending && rec.EthTxHash == "" {
		return false, fmt.Errorf(
			"producer: pending submission %s has no tx hash; refusing to rebroadcast because prior process may have crashed after RPC accepted the transaction",
			key,
		)
	}
	needsSubmit := !exists || rec.Status == StatusFailed

	// The maturity gate only applies to a NOT-YET-submitted object: once a tx
	// has been broadcast for it, later confirmation-depth wobble must not
	// block reattaching/polling the already-inflight submission.
	if needsSubmit && confirmations < e.MinConfirmations {
		e.logf("producer: source object height=%d immature (confirmations=%d < min=%d); not processed",
			obj.BlockHeight, confirmations, e.MinConfirmations)
		return false, nil
	}

	txHash := rec.EthTxHash
	if needsSubmit {
		to, data, err := e.buildCalldata(obj)
		if err != nil {
			return false, fmt.Errorf("producer: build calldata for %s: %w", key, err)
		}

		// Deliver-then-commit step 1: record pending BEFORE broadcasting, so
		// a crash between "about to broadcast" and "broadcast returned" is
		// visible on restart (though since nothing was actually sent in that
		// window, a restart's rebuild+rebroadcast is still correct; the
		// record here exists for the crash-AFTER-broadcast window below).
		state.Submissions[key] = SubmissionRecord{Status: StatusPending}
		if err := e.Cursor.Save(state); err != nil {
			return false, err
		}

		sent, err := e.RPC.SendTransaction(ctx, e.From, to, data)
		if err != nil {
			state.Submissions[key] = SubmissionRecord{Status: StatusFailed}
			_ = e.Cursor.Save(state)
			return false, fmt.Errorf("producer: broadcast %s: %w", key, err)
		}
		txHash = sent
		state.Submissions[key] = SubmissionRecord{EthTxHash: txHash, Status: StatusPending}
		if err := e.Cursor.Save(state); err != nil {
			return false, err
		}
		e.logf("producer: broadcast src=%s tx=%s", key, txHash)
	} else {
		e.logf("producer: reattaching src=%s tx=%s status=%s (no rebroadcast)", key, txHash, rec.Status)
	}

	status, found, err := e.RPC.TransactionReceipt(ctx, txHash)
	if err != nil {
		return false, fmt.Errorf("producer: receipt %s: %w", txHash, err)
	}
	if !found {
		e.logf("producer: tx=%s not yet mined", txHash)
		return false, nil
	}
	if status != 1 {
		state.Submissions[key] = SubmissionRecord{EthTxHash: txHash, Status: StatusFailed}
		_ = e.Cursor.Save(state)
		return false, fmt.Errorf("producer: tx=%s mined with failure status=%d", txHash, status)
	}

	state.Submissions[key] = SubmissionRecord{EthTxHash: txHash, Status: StatusMined}
	hash, err := e.Feed.BlockHashAt(obj.BlockHeight)
	if err != nil {
		return false, fmt.Errorf("producer: block hash at %d: %w", obj.BlockHeight, err)
	}
	state.LastProcessedSourceHeight = obj.BlockHeight
	state.LastProcessedSourceHash = hash
	state.LastProcessedSourceObjectHash = key
	state.ProcessedHeights[obj.BlockHeight] = hash
	if err := e.Cursor.Save(state); err != nil {
		return false, err
	}
	e.logf("producer: cursor advanced height=%d hash=%s tx=%s", obj.BlockHeight, hash, txHash)
	return true, nil
}

// reorgCheck compares the feed's CURRENT hash at the last-committed height
// against what was recorded there. On a mismatch it rewinds through
// state.ProcessedHeights (newest first) until it finds a height whose
// recorded hash still matches the feed's current view (or reaches height 0),
// so the next ProcessNext call reprocesses every source object from the
// first divergent height onward.
func (e *Engine) reorgCheck(state CursorState) (CursorState, error) {
	curHash, err := e.Feed.BlockHashAt(state.LastProcessedSourceHeight)
	if err != nil {
		return state, fmt.Errorf("producer: reorg check: block hash at %d: %w", state.LastProcessedSourceHeight, err)
	}
	if curHash == state.LastProcessedSourceHash {
		return state, nil
	}
	e.logf("producer: reorg detected at height=%d: had hash=%s now=%s; rewinding",
		state.LastProcessedSourceHeight, state.LastProcessedSourceHash, curHash)

	h := state.LastProcessedSourceHeight
	for h > 0 {
		stored, known := state.ProcessedHeights[h]
		if !known {
			// No durable record to validate at this height (e.g. it was
			// never itself a commit point) — nothing to compare, so it
			// cannot be trusted as a safe ancestor either; keep rewinding.
			// (We deliberately do NOT query the feed here: an unrecorded
			// height may not even resolve on a Feed that only tracks
			// heights it has actually seen objects at, e.g. FileSourceFeed.)
			h--
			continue
		}
		cur, err := e.Feed.BlockHashAt(h)
		if err != nil {
			return state, fmt.Errorf("producer: reorg rewind: block hash at %d: %w", h, err)
		}
		if stored == cur {
			break
		}
		delete(state.ProcessedHeights, h)
		h--
	}
	state.LastProcessedSourceHeight = h
	if h == 0 {
		state.LastProcessedSourceHash = ""
	} else {
		state.LastProcessedSourceHash = state.ProcessedHeights[h]
	}
	state.LastProcessedSourceObjectHash = ""
	if err := e.Cursor.Save(state); err != nil {
		return state, err
	}
	e.logf("producer: reorg rewound cursor to height=%d hash=%s", state.LastProcessedSourceHeight, state.LastProcessedSourceHash)
	return state, nil
}

// buildCalldata builds the (to, calldata) pair for one source object using
// this engine's Batch (the object's precomputed Merkle proof) and per-Kind
// TargetConfig.
func (e *Engine) buildCalldata(o canonical.Object) (to string, data []byte, err error) {
	proof, ok := e.Batch.ProofFor(o)
	if !ok {
		return "", nil, fmt.Errorf("no Merkle proof for source object (not in this engine's batch)")
	}
	txid, err := parseBytes32(o.Txid)
	if err != nil {
		return "", nil, fmt.Errorf("txid: %w", err)
	}
	switch o.Kind {
	case canonical.KindDeposit:
		toAddr, err := parseAddress(o.Recipient)
		if err != nil {
			return "", nil, fmt.Errorf("recipient: %w", err)
		}
		p := MintParams{
			SourceChainID:      o.SourceChainID,
			SourceTxid:         txid,
			SourceVout:         o.Vout,
			To:                 toAddr,
			AmountSat:          o.AmountSat,
			Expiry:             e.Mint.Expiry,
			DestinationChainID: e.Mint.DestinationChainID,
			ProofMode:          e.Mint.ProofMode,
		}
		return e.Mint.BridgeAddress, EncodeMintCalldata(p, e.Batch.CheckpointHeight, proof), nil
	case canonical.KindPayout:
		return e.Redeem.BridgeAddress, EncodeFulfillRedeemCalldata(
			o.RedeemID, txid, o.Vout, e.Redeem.Expiry, e.Redeem.ProofMode, e.Batch.CheckpointHeight, proof,
		), nil
	default:
		return "", nil, fmt.Errorf("unknown source kind %q", o.Kind)
	}
}
