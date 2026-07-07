// Package depositwatcher implements B2 (lite-btx-watcher): observes the BTX
// bridge vault, parses the canonical deposit memo, waits confirmations, and
// emits exactly one canonical.Object per confirmed source outpoint into a
// durable store.Outbox.
//
// Algorithm mirrors services/btx-indexer/internal/depositsource.RPCSource
// (scantxoutset -> filter by height/confirmations -> getrawtransaction ->
// parse memo), PORTED and adapted to emit proof-producer's canonical.Object
// (the exact on-chain leaf/root-parity type — see ARCHITECTURE.md B0/B1)
// instead of btxindexer.BridgeAction, and to use this module's own
// store.Outbox/store.CursorStore for durability instead of btx-indexer's.
//
// Reorg safety: like RPCSource, a UTXO is only ever emitted once its
// confirmation depth reaches MinConfirmations; the reported/persisted
// cursor height is capped at (tip - MinConfirmations + 1) so a still-
// immature deposit is never skipped past — a reorg that unconfirms a UTXO
// before it reaches that depth simply makes it disappear from
// scantxoutset's next result, so it is NEVER emitted (LITE-SPEC §17.3
// "Reorg before confirmation does not mint").
package depositwatcher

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
	// VaultAddress is the BTX bridge vault address to scan.
	VaultAddress string
	// SourceChainID is the BTX chain id embedded in every emitted
	// canonical.Object (proof-producer's ProofDomain.BtxChainID must match
	// this — see pkg/proof.LeafFor).
	SourceChainID uint64
	// DestinationChainID is the ONLY Ethereum destination chain id this
	// watcher accepts memos for; a memo naming any other chain is rejected
	// (LITE-SPEC §7.3: "reject deposits with malformed memo, wrong chain
	// ID").
	DestinationChainID uint64
	// MinConfirmations is the BTX confirmation depth required before a
	// deposit is treated as final and emitted.
	MinConfirmations uint64
	// DustSat rejects any deposit at or below this satoshi amount.
	DustSat uint64
}

// Watcher polls a btxd RPC for confirmed, valid deposits to a vault address.
type Watcher struct {
	rpc    *btxrpc.Client
	cfg    Config
	outbox *store.Outbox
	cursor *store.CursorStore
	logger *log.Logger
}

// New creates a Watcher.
func New(rpc *btxrpc.Client, cfg Config, outbox *store.Outbox, cursor *store.CursorStore, logger *log.Logger) *Watcher {
	if logger == nil {
		logger = log.Default()
	}
	return &Watcher{rpc: rpc, cfg: cfg, outbox: outbox, cursor: cursor, logger: logger}
}

// PollOnce scans the vault once, emitting any newly-confirmed valid
// deposit into the outbox and advancing the durable scan cursor. Returns
// the count of NEWLY emitted objects this call (0 is normal — "nothing new
// yet" is not an error).
func (w *Watcher) PollOnce(ctx context.Context) (emitted int, err error) {
	cursorState, err := w.cursor.Load()
	if err != nil {
		return 0, fmt.Errorf("depositwatcher: load cursor: %w", err)
	}
	fromHeight := cursorState.LastHeight

	tipHeight, err := w.rpc.GetBlockCount(ctx)
	if err != nil {
		return 0, fmt.Errorf("depositwatcher: getblockcount: %w", err)
	}

	// matureHorizon mirrors depositsource.RPCSource: never report/persist a
	// cursor height past the maturity horizon, so an immature deposit is
	// re-scanned (and correctly picked up) once it matures rather than
	// being silently skipped.
	matureHorizon := fromHeight
	if tipHeight >= w.cfg.MinConfirmations {
		h := tipHeight - w.cfg.MinConfirmations + 1
		if h > matureHorizon {
			matureHorizon = h
		}
	}

	descriptor := fmt.Sprintf("addr(%s)", w.cfg.VaultAddress)
	scan, err := w.rpc.ScanTxOutSet(ctx, descriptor)
	if err != nil {
		return 0, fmt.Errorf("depositwatcher: scantxoutset: %w", err)
	}

	var minFailedHeight uint64
	haveFailure := false
	seen := make(map[string]bool)

	for _, u := range scan.Unspents {
		if u.Height < fromHeight {
			continue
		}
		if uint64(u.Confirmations) < w.cfg.MinConfirmations {
			continue
		}
		dedupKey := fmt.Sprintf("%s:%d", u.TxID, u.Vout)
		if seen[dedupKey] {
			continue
		}
		seen[dedupKey] = true

		rawTx, err := w.rpc.GetRawTransaction(ctx, u.TxID)
		if err != nil {
			if !haveFailure || u.Height < minFailedHeight {
				minFailedHeight = u.Height
				haveFailure = true
			}
			w.logger.Printf("depositwatcher: getrawtransaction(%s) failed, will retry next poll: %v", u.TxID, err)
			continue
		}

		memo, foundOpReturn, validMemo := btxrpc.ParseFirstDepositMemo(rawTx.Vout)
		if !foundOpReturn {
			w.logger.Printf("depositwatcher: reject %s:%d: no OP_RETURN memo", u.TxID, u.Vout)
			continue
		}
		if !validMemo {
			w.logger.Printf("depositwatcher: reject %s:%d: malformed memo", u.TxID, u.Vout)
			continue
		}
		if memo.ChainID != w.cfg.DestinationChainID {
			w.logger.Printf("depositwatcher: reject %s:%d: memo chainId=%d does not match configured destinationChainId=%d",
				u.TxID, u.Vout, memo.ChainID, w.cfg.DestinationChainID)
			continue
		}
		amountSat := btxrpc.BTCToSatoshis(u.Amount.String())
		if amountSat == 0 {
			w.logger.Printf("depositwatcher: reject %s:%d: zero amount", u.TxID, u.Vout)
			continue
		}
		if amountSat != memo.AmountSats {
			w.logger.Printf("depositwatcher: reject %s:%d: memo amount %d does not match observed UTXO amount %d",
				u.TxID, u.Vout, memo.AmountSats, amountSat)
			continue
		}
		if amountSat <= w.cfg.DustSat {
			w.logger.Printf("depositwatcher: reject %s:%d: amount %d at or below dust floor %d",
				u.TxID, u.Vout, amountSat, w.cfg.DustSat)
			continue
		}
		if memo.EVXRecipient == "" || isZeroAddress(memo.EVXRecipient) {
			w.logger.Printf("depositwatcher: reject %s:%d: zero/empty recipient", u.TxID, u.Vout)
			continue
		}

		blockHash, err := w.rpc.GetBlockHash(ctx, u.Height)
		if err != nil {
			if !haveFailure || u.Height < minFailedHeight {
				minFailedHeight = u.Height
				haveFailure = true
			}
			w.logger.Printf("depositwatcher: getblockhash(%d) failed, will retry next poll: %v", u.Height, err)
			continue
		}

		obj := canonical.Object{
			Kind:          canonical.KindDeposit,
			BlockHeight:   u.Height,
			BlockHash:     blockHash,
			Txid:          normalizeTxid(u.TxID),
			Vout:          u.Vout,
			AmountSat:     amountSat,
			SourceChainID: w.cfg.SourceChainID,
			Recipient:     memo.EVXRecipient,
		}
		if err := obj.Validate(); err != nil {
			w.logger.Printf("depositwatcher: reject %s:%d: %v", u.TxID, u.Vout, err)
			continue
		}
		added, err := w.outbox.Put(obj)
		if err != nil {
			return emitted, fmt.Errorf("depositwatcher: outbox.Put: %w", err)
		}
		if added {
			emitted++
			w.logger.Printf("depositwatcher: emitted deposit height=%d txid=%s vout=%d amountSat=%d recipient=%s",
				obj.BlockHeight, obj.Txid, obj.Vout, obj.AmountSat, obj.Recipient)
		}
	}

	safeTip := matureHorizon
	if haveFailure {
		failCap := fromHeight
		if minFailedHeight >= 1 {
			failCap = minFailedHeight - 1
		}
		if failCap < safeTip {
			safeTip = failCap
		}
	}
	if safeTip > cursorState.LastHeight {
		var lastHash string
		if safeTip > 0 {
			h, err := w.rpc.GetBlockHash(ctx, safeTip)
			if err != nil {
				return emitted, fmt.Errorf("depositwatcher: getblockhash(%d) for cursor: %w", safeTip, err)
			}
			lastHash = h
		}
		if err := w.cursor.Save(store.ScanCursor{LastHeight: safeTip, LastHash: lastHash}); err != nil {
			return emitted, fmt.Errorf("depositwatcher: save cursor: %w", err)
		}
	}
	return emitted, nil
}

func isZeroAddress(addr string) bool {
	a := strings.TrimPrefix(strings.TrimPrefix(addr, "0x"), "0X")
	for _, c := range a {
		if c != '0' {
			return false
		}
	}
	return true
}

func normalizeTxid(txid string) string {
	if strings.HasPrefix(txid, "0x") || strings.HasPrefix(txid, "0X") {
		return txid
	}
	return "0x" + txid
}
