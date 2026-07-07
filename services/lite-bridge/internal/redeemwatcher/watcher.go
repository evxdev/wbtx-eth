// Package redeemwatcher implements B3 (lite-redeem-watcher):
// ARCHITECTURE.md B3, LITE-STANDALONE-BRIDGE-SPEC.md §7.5/§11.2. It watches
// EthereumWBTXBridge's `RedeemRequested` event, waits an Ethereum
// confirmation depth, decodes the redeem, and durably persists exactly one
// payout job PER redeemId -- preserving the raw btxDestination P2MR script
// verbatim (LITE-SPEC §20), since the contract only stores its hash.
package redeemwatcher

import (
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"log"
	"math/big"
	"strings"

	"github.com/evx/eth-wbtx-lite-bridge/internal/ethrpc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/store"
	"github.com/evx/eth-wbtx-proof-producer/pkg/leaf"
)

// RedeemRequestedSignature is keccak256("RedeemRequested(uint256,address,uint64,bytes,uint256)")
// -- EthereumWBTXBridge.sol's exact event signature
// (`event RedeemRequested(uint256 indexed redeemId, address indexed from,
// uint64 amountSat, bytes btxDestination, uint256 amountWbtx)`), the
// eth_getLogs topics[0] filter value.
var RedeemRequestedSignature = leaf.Keccak256([]byte("RedeemRequested(uint256,address,uint64,bytes,uint256)"))

// RedeemRequestedSignatureHex is the "0x"-prefixed hex form used as an
// eth_getLogs topic filter.
func RedeemRequestedSignatureHex() string {
	return "0x" + hex.EncodeToString(RedeemRequestedSignature[:])
}

// Config configures one Watcher instance.
type Config struct {
	// BridgeAddress is EthereumWBTXBridge's deployed address.
	BridgeAddress string
	// MinConfirmations is the Ethereum confirmation depth required before
	// a RedeemRequested log is treated as final.
	MinConfirmations uint64
	// LogBatchSize bounds how many blocks are scanned in one eth_getLogs
	// call (some RPC providers cap the range); 0 selects a large default.
	LogBatchSize uint64
}

// Watcher polls an Ethereum RPC for confirmed RedeemRequested events.
type Watcher struct {
	rpc    ethrpc.Client
	cfg    Config
	jobs   *store.RedeemJobStore
	cursor *store.CursorStore
	logger *log.Logger
}

// New creates a Watcher.
func New(rpc ethrpc.Client, cfg Config, jobs *store.RedeemJobStore, cursor *store.CursorStore, logger *log.Logger) *Watcher {
	if logger == nil {
		logger = log.Default()
	}
	if cfg.LogBatchSize == 0 {
		cfg.LogBatchSize = 5000
	}
	return &Watcher{rpc: rpc, cfg: cfg, jobs: jobs, cursor: cursor, logger: logger}
}

// PollOnce scans a bounded [fromBlock, toBlock] range (toBlock capped at
// tip - MinConfirmations) for RedeemRequested logs, decodes each into a
// RedeemJob, and durably persists exactly one job per redeemId. Returns
// the count of NEWLY created jobs this call.
func (w *Watcher) PollOnce(ctx context.Context) (created int, err error) {
	cursorState, err := w.cursor.Load()
	if err != nil {
		return 0, fmt.Errorf("redeemwatcher: load cursor: %w", err)
	}
	tip, err := w.rpc.BlockNumber(ctx)
	if err != nil {
		return 0, fmt.Errorf("redeemwatcher: eth_blockNumber: %w", err)
	}
	if tip < w.cfg.MinConfirmations {
		return 0, nil
	}
	maxFinal := tip - w.cfg.MinConfirmations
	fromBlock := cursorState.LastHeight + 1
	if fromBlock > maxFinal {
		return 0, nil
	}

	for fromBlock <= maxFinal {
		toBlock := fromBlock + w.cfg.LogBatchSize - 1
		if toBlock > maxFinal {
			toBlock = maxFinal
		}
		logs, err := w.rpc.GetLogs(ctx, ethrpc.LogFilter{
			Address:   w.cfg.BridgeAddress,
			Topics:    []string{RedeemRequestedSignatureHex()},
			FromBlock: fromBlock,
			ToBlock:   toBlock,
		})
		if err != nil {
			return created, fmt.Errorf("redeemwatcher: eth_getLogs [%d,%d]: %w", fromBlock, toBlock, err)
		}
		for _, lg := range logs {
			if lg.Removed {
				// A log the node itself already flags as removed (reorged
				// out) must never be persisted as a job.
				continue
			}
			job, err := decodeRedeemRequested(lg)
			if err != nil {
				w.logger.Printf("redeemwatcher: reject log tx=%s logIndex=%d: %v", lg.TxHash, lg.LogIndex, err)
				continue
			}
			added, err := w.jobs.Put(job)
			if err != nil {
				return created, fmt.Errorf("redeemwatcher: jobs.Put: %w", err)
			}
			if added {
				created++
				w.logger.Printf("redeemwatcher: created payout job redeemId=%d amountSat=%d dest=%s",
					job.RedeemID, job.AmountSat, job.DestinationScriptPubKey)
			}
		}
		if err := w.cursor.Save(store.ScanCursor{LastHeight: toBlock}); err != nil {
			return created, fmt.Errorf("redeemwatcher: save cursor: %w", err)
		}
		fromBlock = toBlock + 1
	}
	return created, nil
}

// decodeRedeemRequested decodes one RedeemRequested log into a RedeemJob,
// preserving the raw btxDestination script and validating it is a BTX
// P2MR witness-v2 script (0x52 0x20 <32-byte nonzero root>), exactly the
// shape EthereumWBTXBridge.requestRedeem itself requires.
func decodeRedeemRequested(lg ethrpc.Log) (store.RedeemJob, error) {
	if len(lg.Topics) != 3 {
		return store.RedeemJob{}, fmt.Errorf("expected 3 topics (sig, redeemId, from), got %d", len(lg.Topics))
	}
	if !strings.EqualFold(lg.Topics[0], RedeemRequestedSignatureHex()) {
		return store.RedeemJob{}, fmt.Errorf("topic[0] %s does not match RedeemRequested signature", lg.Topics[0])
	}
	redeemIDBig, err := hexToBigInt(lg.Topics[1])
	if err != nil {
		return store.RedeemJob{}, fmt.Errorf("decode redeemId topic: %w", err)
	}
	if !redeemIDBig.IsUint64() {
		return store.RedeemJob{}, fmt.Errorf("redeemId %s does not fit uint64 (lite bridge limitation)", redeemIDBig)
	}
	fromBytes, err := hexToBytes32(lg.Topics[2])
	if err != nil {
		return store.RedeemJob{}, fmt.Errorf("decode from topic: %w", err)
	}
	for _, b := range fromBytes[:12] {
		if b != 0 {
			return store.RedeemJob{}, fmt.Errorf("from topic has nonzero high bytes (not a valid address)")
		}
	}
	from := "0x" + hex.EncodeToString(fromBytes[12:])

	amountSat, script, amountWbtx, err := decodeRedeemRequestedData(lg.Data)
	if err != nil {
		return store.RedeemJob{}, fmt.Errorf("decode data: %w", err)
	}
	destHash, err := destinationHashFromScript(script)
	if err != nil {
		return store.RedeemJob{}, err
	}

	return store.RedeemJob{
		RedeemID:                redeemIDBig.Uint64(),
		From:                    from,
		AmountSat:               amountSat,
		AmountWbtxDecimal:       amountWbtx.String(),
		DestinationScriptPubKey: "0x" + hex.EncodeToString(script),
		DestinationHash:         destHash,
		EthBlockNumber:          lg.BlockNumber,
		EthTxHash:               lg.TxHash,
		EthLogIndex:             lg.LogIndex,
	}, nil
}

// decodeRedeemRequestedData ABI-decodes the log's non-indexed data:
// (uint64 amountSat, bytes btxDestination, uint256 amountWbtx) -- the same
// head/tail layout abi.encode uses for calldata, except offsets in a LOG's
// data are relative to the start of the data blob itself (no 4-byte
// selector prefix).
func decodeRedeemRequestedData(data []byte) (amountSat uint64, btxDestination []byte, amountWbtx *big.Int, err error) {
	if len(data) < 96 {
		return 0, nil, nil, fmt.Errorf("data too short: %d bytes, want >= 96 (3 head words)", len(data))
	}
	word0 := data[0:32]
	for _, b := range word0[:24] {
		if b != 0 {
			return 0, nil, nil, fmt.Errorf("amountSat word has nonzero high bytes")
		}
	}
	amountSat = binary.BigEndian.Uint64(word0[24:32])

	offset := new(big.Int).SetBytes(data[32:64])
	if !offset.IsUint64() || offset.Uint64() > uint64(len(data)) {
		return 0, nil, nil, fmt.Errorf("btxDestination offset %s out of range (data len %d)", offset, len(data))
	}
	off := offset.Uint64()
	if off+32 > uint64(len(data)) {
		return 0, nil, nil, fmt.Errorf("btxDestination length word out of range")
	}
	length := new(big.Int).SetBytes(data[off : off+32])
	if !length.IsUint64() {
		return 0, nil, nil, fmt.Errorf("btxDestination length overflow")
	}
	l := length.Uint64()
	start := off + 32
	if start+l > uint64(len(data)) {
		return 0, nil, nil, fmt.Errorf("btxDestination bytes out of range (start=%d len=%d data=%d)", start, l, len(data))
	}
	btxDestination = append([]byte(nil), data[start:start+l]...)

	amountWbtx = new(big.Int).SetBytes(data[64:96])
	return amountSat, btxDestination, amountWbtx, nil
}

// destinationHashFromScript validates script as a BTX P2MR witness-v2
// script (0x52 0x20 <32-byte nonzero root>) and returns sha256(script) as
// "0x"-prefixed hex -- the exact value EthereumWBTXBridge stores for
// redeem fulfillment binding.
func destinationHashFromScript(script []byte) (string, error) {
	if len(script) != 34 {
		return "", fmt.Errorf("destinationScriptPubKey is %d bytes, want 34 (BTX P2MR)", len(script))
	}
	if script[0] != 0x52 || script[1] != 0x20 {
		return "", fmt.Errorf("destinationScriptPubKey is not BTX P2MR witness-v2")
	}
	allZero := true
	for _, b := range script[2:] {
		if b != 0 {
			allZero = false
			break
		}
	}
	if allZero {
		return "", fmt.Errorf("destinationScriptPubKey has zero P2MR root")
	}
	h := sha256.Sum256(script)
	return "0x" + hex.EncodeToString(h[:]), nil
}

func hexToBigInt(s string) (*big.Int, error) {
	s = strings.TrimPrefix(s, "0x")
	v, ok := new(big.Int).SetString(s, 16)
	if !ok {
		return nil, fmt.Errorf("invalid hex %q", s)
	}
	return v, nil
}

func hexToBytes32(s string) ([32]byte, error) {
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
