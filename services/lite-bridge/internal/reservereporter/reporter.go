package reservereporter

import (
	"context"
	"encoding/hex"
	"fmt"
	"log"
	"math/big"
	"strings"
	"time"

	"github.com/evx/eth-wbtx-lite-bridge/internal/btxrpc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/ethrpc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/store"
	"github.com/evx/eth-wbtx-proof-producer/pkg/leaf"
)

var (
	totalSupplySelector        = leaf.Selector("totalSupply()")
	lastFinalizedRoundSelector = leaf.Selector("lastFinalizedRound()")
	operationalBufferSelector  = leaf.Selector("operationalBufferWbtx()")
	maxStalenessSelector       = leaf.Selector("maxStaleness()")
	lastUpdatedAtSelector      = leaf.Selector("lastUpdatedAt()")
	custodyCommitmentSelector  = leaf.Selector("custodyCommitment()")
	// X-3: reportReserve gained a third (custodyCommitment) argument --
	// QuorumReserveGate.reportReserve(uint64,uint256,bytes32).
	reportReserveSelector = leaf.Selector("reportReserve(uint64,uint256,bytes32)")
)

// ErrCustodyCommitmentMismatch is returned by ReportOnce (never silently
// swallowed) when the commitment DERIVED from the configured VaultAddress
// does not equal the commitment currently PINNED on QuorumReserveGate. This
// is X-3's fail-closed refusal: the reporter must never submit a reading
// whose custody script is not the one the gate is bound to -- reporting
// under a stale/wrong pin would be silently accepted by a governance
// mis-step, and the whole point of the pin is that it can't be.
var ErrCustodyCommitmentMismatch = fmt.Errorf("reservereporter: derived custody commitment does not match the on-chain pin")

// Config configures one Reporter instance.
type Config struct {
	VaultAddress string
	TokenAddress string
	ReserveGate  string
	From         string
	Now          func() time.Time
}

// Reporter gathers a Reading and reports it to QuorumReserveGate.
type Reporter struct {
	btxRPC *btxrpc.Client
	ethRPC ethrpc.Client
	cfg    Config
	jobs   *store.RedeemJobStore
	rel    *store.ReleaseStore
	logger *log.Logger
}

// New creates a Reporter. jobs/rel may be nil if this deployment has no
// local redeem-job visibility (PendingRedeemSat will be reported as 0 --
// document this as a residual for a reporter run out-of-process from the
// watcher/releaser daemons).
func New(btxRPC *btxrpc.Client, ethRPC ethrpc.Client, cfg Config, jobs *store.RedeemJobStore, rel *store.ReleaseStore, logger *log.Logger) *Reporter {
	if logger == nil {
		logger = log.Default()
	}
	if cfg.Now == nil {
		cfg.Now = time.Now
	}
	return &Reporter{btxRPC: btxRPC, ethRPC: ethRPC, cfg: cfg, jobs: jobs, rel: rel, logger: logger}
}

// Gather reads the current BTX+Ethereum state into a Reading.
func (r *Reporter) Gather(ctx context.Context) (Reading, error) {
	scan, err := r.btxRPC.ScanTxOutSet(ctx, fmt.Sprintf("addr(%s)", r.cfg.VaultAddress))
	if err != nil {
		return Reading{}, fmt.Errorf("reservereporter: scantxoutset: %w", err)
	}
	var reserveSat uint64
	for _, u := range scan.Unspents {
		reserveSat += btxrpc.BTCToSatoshis(u.Amount.String())
	}

	supplyRet, err := r.ethRPC.Call(ctx, r.cfg.TokenAddress, leaf.EncodeCall(totalSupplySelector, nil))
	if err != nil {
		return Reading{}, fmt.Errorf("reservereporter: totalSupply(): %w", err)
	}
	totalSupply := bigIntFromWord(supplyRet)

	var pendingRedeemSat uint64
	if r.jobs != nil && r.rel != nil {
		for _, job := range r.jobs.All() {
			key := fmt.Sprintf("%016x", job.RedeemID)
			if _, settled := r.rel.IsSettled(key); !settled {
				pendingRedeemSat += job.AmountSat
			}
		}
	}

	bufferRet, err := r.ethRPC.Call(ctx, r.cfg.ReserveGate, leaf.EncodeCall(operationalBufferSelector, nil))
	if err != nil {
		return Reading{}, fmt.Errorf("reservereporter: operationalBufferWbtx(): %w", err)
	}

	return Reading{
		ReserveSat:           reserveSat,
		TotalSupplyWei:       totalSupply,
		QueuedMintSat:        0, // residual: guardian mint queue not indexed by this lite build
		PendingRedeemSat:     pendingRedeemSat,
		OperationalBufferWei: bigIntFromWord(bufferRet),
	}, nil
}

// DeriveVaultCommitment computes the X-3 custody commitment for a SINGLE
// claimed script (the common/expected case: this reporter's `VaultAddress`
// is the ETH_WRAPPER product's one currently-active custody script), using
// the EXACT SAME formula `WBTXCustodyCensus.custodyCommitment` computes for a
// product with exactly one claim:
//
//	commitment = keccak256(abi.encode(bytes32(0), keccak256(scriptPubKey)))
//
// Both operands of the OUTER keccak256 are already bytes32-sized, so
// `abi.encode` of the pair is just their 64-byte concatenation — no ABI
// head/tail machinery is needed to reproduce it here.
//
// This is intentionally scoped to the single-script case: if governance ever
// claims a SECOND script for ETH_WRAPPER before releasing the first (e.g.
// mid-rotation), this function's result will no longer match the on-chain
// fold, and ReportOnce will correctly refuse to report
// (ErrCustodyCommitmentMismatch) until the reporter's configuration is
// updated to track the new script set -- a conservative, fail-closed
// consequence of an operational assumption, not a bug.
func DeriveVaultCommitment(scriptPubKey []byte) [32]byte {
	scriptHash := leaf.Keccak256(scriptPubKey)
	var zero [32]byte
	return leaf.Keccak256(zero[:], scriptHash[:])
}

// deriveCustodyCommitment resolves cfg.VaultAddress to its scriptPubKey (via
// btxd's non-wallet validateaddress) and computes DeriveVaultCommitment over it.
func (r *Reporter) deriveCustodyCommitment(ctx context.Context) ([32]byte, error) {
	var commitment [32]byte
	info, err := r.btxRPC.ValidateAddress(ctx, r.cfg.VaultAddress)
	if err != nil {
		return commitment, fmt.Errorf("reservereporter: deriving custody commitment: %w", err)
	}
	scriptPubKey, err := hex.DecodeString(strings.TrimPrefix(info.ScriptPubKey, "0x"))
	if err != nil {
		return commitment, fmt.Errorf("reservereporter: decoding scriptPubKey %q: %w", info.ScriptPubKey, err)
	}
	return DeriveVaultCommitment(scriptPubKey), nil
}

// ReportOnce gathers a Reading, evaluates it, and — regardless of
// deficit/surplus (honest reporting, not gatekeeping; the gate's own
// isHealthy is the enforcement point) — submits it via reportReserve. It
// refuses to submit if the on-chain round is stale in a way that makes the
// roundId unknowable (an RPC failure), never merely because the figure looks
// bad -- and (X-3) it ALSO refuses if the custody commitment derived from
// `VaultAddress` does not match QuorumReserveGate's currently-pinned
// commitment: reporting under the wrong pin would be indistinguishable from
// an honest report once on-chain, so this check must happen BEFORE
// submission, not after.
func (r *Reporter) ReportOnce(ctx context.Context) (availableBackingWei *big.Int, deficit bool, err error) {
	reading, err := r.Gather(ctx)
	if err != nil {
		return nil, false, err
	}
	availableBackingWei, deficit, shortfall := reading.Evaluate()
	if deficit {
		r.logger.Printf("reservereporter: DEFICIT detected: shortfall=%s wei (reserveSat=%d)", shortfall, reading.ReserveSat)
	}

	derivedCommitment, err := r.deriveCustodyCommitment(ctx)
	if err != nil {
		return nil, deficit, err
	}
	pinnedRet, err := r.ethRPC.Call(ctx, r.cfg.ReserveGate, leaf.EncodeCall(custodyCommitmentSelector, nil))
	if err != nil {
		return nil, deficit, fmt.Errorf("reservereporter: custodyCommitment(): %w", err)
	}
	var pinnedCommitment [32]byte
	copy(pinnedCommitment[:], pinnedRet)
	if pinnedCommitment == ([32]byte{}) || derivedCommitment != pinnedCommitment {
		return nil, deficit, fmt.Errorf(
			"%w: derived=0x%s pinned=0x%s vault=%s",
			ErrCustodyCommitmentMismatch, hex.EncodeToString(derivedCommitment[:]), hex.EncodeToString(pinnedCommitment[:]), r.cfg.VaultAddress,
		)
	}

	roundRet, err := r.ethRPC.Call(ctx, r.cfg.ReserveGate, leaf.EncodeCall(lastFinalizedRoundSelector, nil))
	if err != nil {
		return nil, deficit, fmt.Errorf("reservereporter: lastFinalizedRound(): %w", err)
	}
	nextRound := bigIntFromWord(roundRet).Uint64() + 1

	staleRet, err := r.ethRPC.Call(ctx, r.cfg.ReserveGate, leaf.EncodeCall(maxStalenessSelector, nil))
	if err != nil {
		return nil, deficit, fmt.Errorf("reservereporter: maxStaleness(): %w", err)
	}
	updatedRet, err := r.ethRPC.Call(ctx, r.cfg.ReserveGate, leaf.EncodeCall(lastUpdatedAtSelector, nil))
	if err != nil {
		return nil, deficit, fmt.Errorf("reservereporter: lastUpdatedAt(): %w", err)
	}
	stale := IsStale(bigIntFromWord(updatedRet).Uint64(), bigIntFromWord(staleRet).Uint64(), uint64(r.cfg.Now().Unix()))
	if stale {
		r.logger.Printf("reservereporter: on-chain reserve reading is STALE (lastUpdatedAt too old); reporting a fresh figure now")
	}

	calldata := encodeReportReserve(nextRound, availableBackingWei, pinnedCommitment)
	txHash, err := r.ethRPC.SendTransaction(ctx, r.cfg.From, r.cfg.ReserveGate, calldata)
	if err != nil {
		return availableBackingWei, deficit, fmt.Errorf("reservereporter: reportReserve(round=%d): %w", nextRound, err)
	}
	r.logger.Printf("reservereporter: reported round=%d availableBackingWei=%s custodyCommitment=0x%s tx=%s", nextRound, availableBackingWei, hex.EncodeToString(pinnedCommitment[:]), txHash)
	return availableBackingWei, deficit, nil
}

func encodeReportReserve(roundID uint64, availableBackingWei *big.Int, custodyCommitment [32]byte) []byte {
	return leaf.EncodeCall(reportReserveSelector, []leaf.Arg{
		leaf.StaticUint64(roundID),
		leaf.StaticUint256(availableBackingWei.Bytes()),
		leaf.StaticBytes32(custodyCommitment),
	})
}

func bigIntFromWord(ret []byte) *big.Int {
	if len(ret) < 32 {
		return new(big.Int)
	}
	return new(big.Int).SetBytes(ret[len(ret)-32:])
}
