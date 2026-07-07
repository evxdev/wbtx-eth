// Package payoutwatcher implements B5 (lite-payout-watcher):
// ARCHITECTURE.md B5, LITE-STANDALONE-BRIDGE-SPEC.md §7.7/§11's confirming
// leg: once B4 (lite-btx-releaser) has broadcast a BTX payout, this watcher
// waits BTX confirmation depth, verifies the on-chain transaction actually
// paid the EXACT expected P2MR destination script and satoshi amount, and
// emits a canonical payout object for validator checkpointing.
package payoutwatcher

import (
	"context"
	"fmt"
	"log"
	"strings"

	"github.com/evx/eth-wbtx-lite-bridge/internal/btxrpc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/store"
	"github.com/evx/eth-wbtx-proof-producer/pkg/canonical"
)

// Config configures one Watcher instance.
type Config struct {
	// SourceChainID is the BTX chain id (canonical.Object.SourceChainID is
	// deposit-only in the shared schema; payout objects instead bind
	// RedeemID + destination — SourceChainID here is retained only for
	// symmetry/logging, not encoded into the payout leaf).
	MinConfirmations uint64
}

// Watcher confirms BTX payouts released by B4 and emits canonical payout
// objects.
type Watcher struct {
	rpc    *btxrpc.Client
	cfg    Config
	jobs   *store.RedeemJobStore
	rel    *store.ReleaseStore
	outbox *store.Outbox
	logger *log.Logger
}

// New creates a Watcher.
func New(rpc *btxrpc.Client, cfg Config, jobs *store.RedeemJobStore, rel *store.ReleaseStore, outbox *store.Outbox, logger *log.Logger) *Watcher {
	if logger == nil {
		logger = log.Default()
	}
	return &Watcher{rpc: rpc, cfg: cfg, jobs: jobs, rel: rel, outbox: outbox, logger: logger}
}

func redeemIDHex(redeemID uint64) string {
	return fmt.Sprintf("%016x", redeemID)
}

// PollOnce checks every settled (broadcast) release for BTX confirmation,
// verifies the paid output against the job's expected script/amount, and
// emits exactly one canonical payout object per redeemId once confirmed.
// Returns the count of newly emitted objects.
func (w *Watcher) PollOnce(ctx context.Context) (emitted int, err error) {
	for _, job := range w.jobs.All() {
		key := redeemIDHex(job.RedeemID)
		entry, ok := w.rel.IsSettled(key)
		if !ok || entry.BTXTxID == "" {
			continue // not yet released, or still in-flight
		}

		rawTx, err := w.rpc.GetRawTransaction(ctx, entry.BTXTxID)
		if err != nil {
			w.logger.Printf("payoutwatcher: redeemId=%d txid=%s not yet visible: %v", job.RedeemID, entry.BTXTxID, err)
			continue
		}
		if uint64(rawTx.Confirmations) < w.cfg.MinConfirmations {
			continue
		}

		vout, matched := findMatchingOutput(rawTx, job.DestinationScriptPubKey, job.AmountSat)
		if !matched {
			// This should be structurally impossible given B4 builds the
			// tx itself, but LITE-SPEC §7.7 explicitly requires verifying
			// the on-chain output before ever emitting a payout object —
			// never trust "we think we know what we broadcast".
			w.logger.Printf(
				"payoutwatcher: redeemId=%d txid=%s: NO output matches expected script=%s amountSat=%d; refusing to emit",
				job.RedeemID, entry.BTXTxID, job.DestinationScriptPubKey, job.AmountSat,
			)
			continue
		}

		blockHeight := rawTx.BlockHeight
		blockHash := rawTx.BlockHash
		if blockHeight == 0 && blockHash != "" {
			hdr, err := w.rpc.GetBlockHeader(ctx, blockHash)
			if err != nil {
				w.logger.Printf("payoutwatcher: redeemId=%d: getblockheader(%s): %v", job.RedeemID, blockHash, err)
				continue
			}
			blockHeight = hdr.Height
		}
		if blockHash == "" {
			w.logger.Printf("payoutwatcher: redeemId=%d txid=%s: no blockhash available yet", job.RedeemID, entry.BTXTxID)
			continue
		}

		obj := canonical.Object{
			Kind:                    canonical.KindPayout,
			BlockHeight:             blockHeight,
			BlockHash:               blockHash,
			Txid:                    normalizeTxid(entry.BTXTxID),
			Vout:                    vout,
			AmountSat:               job.AmountSat,
			RedeemID:                job.RedeemID,
			DestinationScriptPubKey: job.DestinationScriptPubKey,
			DestinationHash:         job.DestinationHash,
		}
		if err := obj.Validate(); err != nil {
			w.logger.Printf("payoutwatcher: redeemId=%d: built object fails validation: %v", job.RedeemID, err)
			continue
		}
		added, err := w.outbox.Put(obj)
		if err != nil {
			return emitted, fmt.Errorf("payoutwatcher: outbox.Put: %w", err)
		}
		if added {
			emitted++
			w.logger.Printf("payoutwatcher: emitted payout redeemId=%d txid=%s vout=%d amountSat=%d",
				job.RedeemID, obj.Txid, obj.Vout, obj.AmountSat)
		}
	}
	return emitted, nil
}

// findMatchingOutput returns the vout index whose scriptPubKey hex matches
// expectedScriptHex ("0x"-prefixed) AND whose value (converted to
// satoshis) equals expectedAmountSat.
func findMatchingOutput(tx *btxrpc.RawTransaction, expectedScriptHex string, expectedAmountSat uint64) (vout uint32, ok bool) {
	want := strings.ToLower(strings.TrimPrefix(expectedScriptHex, "0x"))
	for _, v := range tx.Vout {
		got := strings.ToLower(v.ScriptPubKey.Hex)
		if got != want {
			continue
		}
		amountSat := btcFloatToSatoshis(v.Value)
		if amountSat != expectedAmountSat {
			continue
		}
		return v.N, true
	}
	return 0, false
}

// btcFloatToSatoshis converts getrawtransaction's float64 BTC value field
// to satoshis with round-to-nearest. TxVout.Value is a float64 (unlike
// scantxoutset's Amount, which this module reads as a JSON-number string
// via btxrpc.BTCToSatoshis) because getrawtransaction's vout entries carry
// a plain JSON number; rounding is safe here because it is used only for
// an EQUALITY check against an already-known integer satoshi amount, not
// as an authoritative source of a value we act on unconditionally.
func btcFloatToSatoshis(btc float64) uint64 {
	if btc < 0 {
		return 0
	}
	return uint64(btc*100_000_000 + 0.5)
}

func normalizeTxid(txid string) string {
	if strings.HasPrefix(txid, "0x") || strings.HasPrefix(txid, "0X") {
		return txid
	}
	return "0x" + txid
}
