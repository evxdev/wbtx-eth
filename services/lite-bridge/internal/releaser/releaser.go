// Package releaser implements B4 (lite-btx-releaser): ARCHITECTURE.md B4,
// LITE-STANDALONE-BRIDGE-SPEC.md §7.6/§11.3. It consumes payout jobs from
// B3 (internal/redeemwatcher / store.RedeemJobStore), revalidates redeem
// state directly on Ethereum immediately before spending BTX (P0/B-15:
// "release worker checks refund state immediately before BTX broadcast"),
// and broadcasts a BTX payout to the job's EXACT P2MR destination script.
//
// No-double-pay design (P0-14, B-7): unlike a comment-embedded
// listtransactions scan (services/bridge-relayer/internal/releaser's
// approach for sendtoaddress, which is not usable here since a redeem's
// destination is a raw script, not an address a wallet "owns" to tag),
// this releaser computes the signed transaction's txid BEFORE ever
// broadcasting it (decoderawtransaction on the fully-signed hex is
// side-effect-free) and durably records BOTH the txid and the exact
// SignedRawHex via store.ReleaseStore.MarkIntent before calling
// sendrawtransaction. A crash at any point after that intent is written
// is safe to resume: rebroadcasting the IDENTICAL signed bytes yields the
// IDENTICAL txid, so btxd either accepts it once more (no-op, same tx) or
// reports it already known -- never a second, distinct payment.
package releaser

import (
	"context"
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"log"
	"strings"
	"time"

	"github.com/evx/eth-wbtx-lite-bridge/internal/btxrpc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/btxscript"
	"github.com/evx/eth-wbtx-lite-bridge/internal/ethrpc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/store"
	"github.com/evx/eth-wbtx-proof-producer/pkg/leaf"
)

var redeemsSelector = leaf.Selector("redeems(uint256)")

// RedeemState mirrors EthereumWBTXBridge.Redeem's on-chain fields (the
// mapping(uint256=>Redeem) public getter's return tuple), read fresh
// immediately before every BTX broadcast.
type RedeemState struct {
	From            [20]byte
	AmountWbtx      [32]byte // uint256, kept raw (not needed for release logic beyond echoing)
	AmountSat       uint64
	DestinationHash [32]byte
	RequestedAt     uint64
	RefundAfter     uint64
	Fulfilled       bool
	Refunded        bool
}

// FetchRedeemState calls EthereumWBTXBridge.redeems(redeemId) via eth_call
// and decodes its 8-word tuple return.
func FetchRedeemState(ctx context.Context, rpc ethrpc.Client, bridgeAddress string, redeemID uint64) (RedeemState, error) {
	var idBytes [32]byte
	binary.BigEndian.PutUint64(idBytes[24:], redeemID)
	calldata := leaf.EncodeCall(redeemsSelector, []leaf.Arg{leaf.StaticUint256(idBytes[:])})

	ret, err := rpc.Call(ctx, bridgeAddress, calldata)
	if err != nil {
		return RedeemState{}, fmt.Errorf("releaser: redeems(%d): %w", redeemID, err)
	}
	if len(ret) < 32*8 {
		return RedeemState{}, fmt.Errorf("releaser: redeems(%d): return data too short (%d bytes, want >= 256)", redeemID, len(ret))
	}
	var s RedeemState
	copy(s.From[:], ret[12:32])
	copy(s.AmountWbtx[:], ret[32:64])
	s.AmountSat = binary.BigEndian.Uint64(ret[64+24 : 96])
	copy(s.DestinationHash[:], ret[96:128])
	s.RequestedAt = binary.BigEndian.Uint64(ret[128+24 : 160])
	s.RefundAfter = binary.BigEndian.Uint64(ret[160+24 : 192])
	s.Fulfilled = ret[192+31] != 0
	s.Refunded = ret[224+31] != 0
	return s, nil
}

// Config configures one Releaser instance.
type Config struct {
	BridgeAddress      string
	WalletName         string
	HRP                string // bech32/bech32m human-readable prefix (internal/btxscript)
	MaxReleaseSatoshis uint64
	// RefundGraceSeconds aborts a release if now is within this many
	// seconds of the redeem's on-chain refundAfter (B-15: a release that
	// races the refund window open is unsafe -- "fulfillment relayer
	// prioritizes paid redemptions before refund windows open" implies the
	// releaser must not even ATTEMPT a payout it cannot land before that
	// window opens).
	RefundGraceSeconds uint64
	Now                func() time.Time // overridable for tests; nil = time.Now
}

// Releaser drives payout jobs to completion.
type Releaser struct {
	ethRPC  ethrpc.Client
	btxRPC  *btxrpc.Client
	cfg     Config
	jobs    *store.RedeemJobStore
	release *store.ReleaseStore
	logger  *log.Logger
}

// New creates a Releaser.
func New(ethRPC ethrpc.Client, btxRPC *btxrpc.Client, cfg Config, jobs *store.RedeemJobStore, release *store.ReleaseStore, logger *log.Logger) *Releaser {
	if logger == nil {
		logger = log.Default()
	}
	if cfg.Now == nil {
		cfg.Now = time.Now
	}
	return &Releaser{ethRPC: ethRPC, btxRPC: btxRPC, cfg: cfg, jobs: jobs, release: release, logger: logger}
}

func redeemIDHex(redeemID uint64) string {
	return fmt.Sprintf("%016x", redeemID)
}

// ProcessNext advances at most one job: it picks the first job (in
// RedeemID order) that is not yet fully settled, revalidates/reconciles it,
// and returns released=true iff a NEW broadcast happened this call
// (released=false, err=nil covers "nothing to do", "already settled", and
// "reconciled an in-flight intent without a new broadcast").
func (r *Releaser) ProcessNext(ctx context.Context) (released bool, err error) {
	for _, job := range r.jobs.All() {
		key := redeemIDHex(job.RedeemID)
		if _, ok := r.release.IsSettled(key); ok {
			continue
		}
		return r.processJob(ctx, job, key)
	}
	return false, nil
}

func (r *Releaser) processJob(ctx context.Context, job store.RedeemJob, key string) (released bool, err error) {
	if entry, ok := r.release.IsInFlight(key); ok {
		return r.reconcileInFlight(ctx, entry)
	}

	state, err := FetchRedeemState(ctx, r.ethRPC, r.cfg.BridgeAddress, job.RedeemID)
	if err != nil {
		return false, fmt.Errorf("releaser: fetch redeem state for redeemId=%d: %w", job.RedeemID, err)
	}
	if state.Fulfilled {
		r.logger.Printf("releaser: redeemId=%d already fulfilled on-chain; nothing to release", job.RedeemID)
		return false, nil
	}
	if state.Refunded {
		r.logger.Printf("releaser: redeemId=%d already refunded on-chain; refusing to release", job.RedeemID)
		return false, nil
	}
	// Fail-closed reconciliation (Opus review, P1): the local job record and
	// the fresh on-chain redeem record MUST agree on exactly what is being
	// paid out before this releaser -- the one actor that spends real BTX --
	// is allowed to spend anything. A mismatch (stale/corrupted job store,
	// wrong event decode, etc.) must abort rather than silently pay the
	// job's (possibly wrong) amount/destination.
	if state.AmountSat != job.AmountSat {
		return false, fmt.Errorf("releaser: redeemId=%d amount mismatch: chain=%d job=%d", job.RedeemID, state.AmountSat, job.AmountSat)
	}
	if !strings.EqualFold("0x"+hex.EncodeToString(state.DestinationHash[:]), job.DestinationHash) {
		return false, fmt.Errorf("releaser: redeemId=%d destinationHash mismatch", job.RedeemID)
	}
	now := uint64(r.cfg.Now().Unix())
	if state.RefundAfter != 0 && now+r.cfg.RefundGraceSeconds >= state.RefundAfter {
		r.logger.Printf(
			"releaser: redeemId=%d refund window opens at %d (now=%d, grace=%ds); aborting release (B-15)",
			job.RedeemID, state.RefundAfter, now, r.cfg.RefundGraceSeconds,
		)
		return false, nil
	}
	if r.cfg.MaxReleaseSatoshis > 0 && job.AmountSat > r.cfg.MaxReleaseSatoshis {
		return false, fmt.Errorf("releaser: redeemId=%d amount %d exceeds per-release cap %d", job.RedeemID, job.AmountSat, r.cfg.MaxReleaseSatoshis)
	}

	scriptBytes, err := hex.DecodeString(strings.TrimPrefix(job.DestinationScriptPubKey, "0x"))
	if err != nil {
		return false, fmt.Errorf("releaser: redeemId=%d decode destination script: %w", job.RedeemID, err)
	}
	address, err := btxscript.P2MRAddress(hrpOrDefault(r.cfg.HRP), scriptBytes)
	if err != nil {
		return false, fmt.Errorf("releaser: redeemId=%d derive destination address: %w", job.RedeemID, err)
	}

	rawHex, err := r.btxRPC.CreateRawTransaction(ctx, address, btxrpc.BTCFromSatoshis(job.AmountSat))
	if err != nil {
		return false, fmt.Errorf("releaser: redeemId=%d createrawtransaction: %w", job.RedeemID, err)
	}
	funded, err := r.btxRPC.FundRawTransaction(ctx, r.cfg.WalletName, rawHex)
	if err != nil {
		return false, fmt.Errorf("releaser: redeemId=%d fundrawtransaction: %w", job.RedeemID, err)
	}
	signed, err := r.btxRPC.SignRawTransactionWithWallet(ctx, r.cfg.WalletName, funded.Hex)
	if err != nil {
		return false, fmt.Errorf("releaser: redeemId=%d signrawtransactionwithwallet: %w", job.RedeemID, err)
	}
	if !signed.Complete {
		return false, fmt.Errorf("releaser: redeemId=%d: signature incomplete (multisig wallet not supported by this path)", job.RedeemID)
	}
	txid, err := r.btxRPC.DecodeRawTransaction(ctx, signed.Hex)
	if err != nil {
		return false, fmt.Errorf("releaser: redeemId=%d decoderawtransaction: %w", job.RedeemID, err)
	}

	// Durable intent BEFORE broadcast, WITH the deterministic txid and the
	// exact signed bytes -- the crash-safety boundary (P0-14).
	if err := r.release.MarkIntent(store.ReleaseEntry{
		RedeemIDHex:             key,
		BTXTxID:                 txid,
		SignedRawHex:            signed.Hex,
		AmountSatoshis:          job.AmountSat,
		DestinationScriptPubKey: job.DestinationScriptPubKey,
		EthBlockNumber:          job.EthBlockNumber,
	}); err != nil {
		return false, fmt.Errorf("releaser: redeemId=%d MarkIntent: %w", job.RedeemID, err)
	}

	if err := r.broadcast(ctx, signed.Hex); err != nil {
		return false, fmt.Errorf("releaser: redeemId=%d broadcast: %w", job.RedeemID, err)
	}

	if err := r.release.Finalize(store.ReleaseEntry{
		RedeemIDHex:             key,
		BTXTxID:                 txid,
		SignedRawHex:            signed.Hex,
		AmountSatoshis:          job.AmountSat,
		DestinationScriptPubKey: job.DestinationScriptPubKey,
		EthBlockNumber:          job.EthBlockNumber,
	}); err != nil {
		return false, fmt.Errorf("releaser: redeemId=%d Finalize: %w", job.RedeemID, err)
	}
	r.logger.Printf("releaser: redeemId=%d released txid=%s amountSat=%d", job.RedeemID, txid, job.AmountSat)
	return true, nil
}

// reconcileInFlight resumes a crash-interrupted release: it rebroadcasts
// the EXACT signed bytes recorded before the crash (idempotent — same
// txid either way) and finalizes on success.
func (r *Releaser) reconcileInFlight(ctx context.Context, entry store.ReleaseEntry) (released bool, err error) {
	if entry.SignedRawHex == "" {
		return false, fmt.Errorf("releaser: in-flight entry for redeemId=%s has no SignedRawHex to safely rebroadcast; manual intervention required", entry.RedeemIDHex)
	}
	if err := r.broadcast(ctx, entry.SignedRawHex); err != nil {
		return false, fmt.Errorf("releaser: reconcile redeemId=%s: rebroadcast: %w", entry.RedeemIDHex, err)
	}
	if err := r.release.Finalize(entry); err != nil {
		return false, fmt.Errorf("releaser: reconcile redeemId=%s: Finalize: %w", entry.RedeemIDHex, err)
	}
	r.logger.Printf("releaser: reconciled in-flight redeemId=%s txid=%s (rebroadcast identical signed tx)", entry.RedeemIDHex, entry.BTXTxID)
	return false, nil
}

// broadcast calls sendrawtransaction, treating "already known" node
// responses (mempool/chain) as success rather than an error -- the
// idempotency the whole no-double-pay design relies on.
func (r *Releaser) broadcast(ctx context.Context, signedHex string) error {
	_, err := r.btxRPC.SendRawTransaction(ctx, signedHex)
	if err == nil {
		return nil
	}
	msg := strings.ToLower(err.Error())
	if strings.Contains(msg, "already have transaction") ||
		strings.Contains(msg, "already in block chain") ||
		strings.Contains(msg, "txn-already-known") ||
		strings.Contains(msg, "txn-already-in-mempool") {
		return nil
	}
	return err
}

func hrpOrDefault(hrp string) string {
	if hrp == "" {
		return "bcrt"
	}
	return hrp
}
