package settlementindexer

import (
	"context"
	"encoding/hex"
	"fmt"
	"log"
	"math/big"
	"sort"
	"strings"

	"github.com/evx/eth-wbtx-lite-bridge/internal/ethrpc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/store"
	"github.com/evx/eth-wbtx-proof-producer/pkg/leaf"
)

// Event signature hashes -- byte-identical to
// contracts/WBTXSettlement.sol's `event` declarations.
var (
	sigAgreementCreated   = leaf.Keccak256([]byte("AgreementCreated(bytes32,address,address,address,address,address,uint256,uint256,uint64,uint64,bytes32)"))
	sigAgreementFunded    = leaf.Keccak256([]byte("AgreementFunded(bytes32)"))
	sigAgreementFilled    = leaf.Keccak256([]byte("AgreementFilled(bytes32,address)"))
	sigAgreementCancelled = leaf.Keccak256([]byte("AgreementCancelled(bytes32,address)"))
	sigAgreementRefunded  = leaf.Keccak256([]byte("AgreementRefunded(bytes32,address,uint256)"))
)

func sigHex(h [32]byte) string { return "0x" + hex.EncodeToString(h[:]) }

// Config configures one Indexer instance.
type Config struct {
	SettlementAddress string
	MinConfirmations  uint64
	LogBatchSize      uint64
}

// Indexer watches WBTXSettlement's lifecycle events.
type Indexer struct {
	eth    ethrpc.Client
	cfg    Config
	store  *Store
	cursor *store.CursorStore
	logger *log.Logger
}

// New creates an Indexer.
func New(eth ethrpc.Client, cfg Config, st *Store, cursor *store.CursorStore, logger *log.Logger) *Indexer {
	if logger == nil {
		logger = log.Default()
	}
	if cfg.LogBatchSize == 0 {
		cfg.LogBatchSize = 5000
	}
	return &Indexer{eth: eth, cfg: cfg, store: st, cursor: cursor, logger: logger}
}

type taggedLog struct {
	sig string
	log ethrpc.Log
}

// PollOnce scans a bounded, confirmation-depth-gated block range for every
// lifecycle event, applies them to the Store IN LOG ORDER (block, then log
// index -- createAgreement/fillWithPermit emit two events in the SAME
// transaction, so cross-event-type ordering matters), and advances the
// durable cursor. Returns the count of log events applied.
func (idx *Indexer) PollOnce(ctx context.Context) (applied int, err error) {
	cursorState, err := idx.cursor.Load()
	if err != nil {
		return 0, fmt.Errorf("settlementindexer: load cursor: %w", err)
	}
	tip, err := idx.eth.BlockNumber(ctx)
	if err != nil {
		return 0, fmt.Errorf("settlementindexer: eth_blockNumber: %w", err)
	}
	if tip < idx.cfg.MinConfirmations {
		return 0, nil
	}
	maxFinal := tip - idx.cfg.MinConfirmations
	fromBlock := cursorState.LastHeight + 1
	if fromBlock > maxFinal {
		return 0, nil
	}

	sigs := []string{
		sigHex(sigAgreementCreated), sigHex(sigAgreementFunded), sigHex(sigAgreementFilled),
		sigHex(sigAgreementCancelled), sigHex(sigAgreementRefunded),
	}

	for fromBlock <= maxFinal {
		toBlock := fromBlock + idx.cfg.LogBatchSize - 1
		if toBlock > maxFinal {
			toBlock = maxFinal
		}

		var all []taggedLog
		for _, sig := range sigs {
			logs, err := idx.eth.GetLogs(ctx, ethrpc.LogFilter{
				Address: idx.cfg.SettlementAddress, Topics: []string{sig}, FromBlock: fromBlock, ToBlock: toBlock,
			})
			if err != nil {
				return applied, fmt.Errorf("settlementindexer: eth_getLogs [%d,%d] sig=%s: %w", fromBlock, toBlock, sig, err)
			}
			for _, lg := range logs {
				if lg.Removed {
					continue
				}
				all = append(all, taggedLog{sig: sig, log: lg})
			}
		}
		sort.Slice(all, func(i, j int) bool {
			if all[i].log.BlockNumber != all[j].log.BlockNumber {
				return all[i].log.BlockNumber < all[j].log.BlockNumber
			}
			return all[i].log.LogIndex < all[j].log.LogIndex
		})

		for _, tl := range all {
			ok, err := idx.applyLog(tl)
			if err != nil {
				idx.logger.Printf("settlementindexer: reject log tx=%s logIndex=%d: %v", tl.log.TxHash, tl.log.LogIndex, err)
				continue
			}
			if ok {
				applied++
			}
		}

		if err := idx.cursor.Save(store.ScanCursor{LastHeight: toBlock}); err != nil {
			return applied, fmt.Errorf("settlementindexer: save cursor: %w", err)
		}
		fromBlock = toBlock + 1
	}
	return applied, nil
}

func (idx *Indexer) applyLog(tl taggedLog) (bool, error) {
	lg := tl.log
	if len(lg.Topics) < 2 {
		return false, fmt.Errorf("log has fewer than 2 topics (missing agreementId)")
	}
	agreementID := strings.ToLower(lg.Topics[1])

	switch tl.sig {
	case sigHex(sigAgreementCreated):
		// event AgreementCreated(bytes32 indexed agreementId, address indexed
		// maker, address wbtxRecipient, address indexed counterparty, ...):
		// 3 indexed params -> topics = [sig, agreementId, maker, counterparty].
		if len(lg.Topics) != 4 {
			return false, fmt.Errorf("AgreementCreated: expected 4 topics, got %d", len(lg.Topics))
		}
		makerAddr := addressFromTopic(lg.Topics[2])
		counterpartyAddr := addressFromTopic(lg.Topics[3])
		fields, err := decodeAgreementCreatedData(lg.Data)
		if err != nil {
			return false, err
		}
		var applied bool
		err = idx.store.Upsert(agreementID, func(a Agreement) (Agreement, bool) {
			if a.AgreementID != "" {
				return a, false // already recorded (idempotent re-scan)
			}
			applied = true
			return Agreement{
				AgreementID: agreementID, Maker: makerAddr, WbtxRecipient: fields.wbtxRecipient,
				Counterparty: counterpartyAddr, CounterAsset: fields.counterAsset, CounterAssetRecipient: fields.counterAssetRecipient,
				WbtxAmount: fields.wbtxAmount.String(), CounterAmount: fields.counterAmount.String(),
				Expiry: fields.expiry, Salt: fields.salt, MetadataHash: fields.metadataHash,
				Status: StatusCreated, CreatedAtBlock: lg.BlockNumber, LastUpdatedAtBlock: lg.BlockNumber,
			}, true
		})
		return applied, err

	case sigHex(sigAgreementFunded):
		var applied bool
		err := idx.store.Upsert(agreementID, func(a Agreement) (Agreement, bool) {
			if a.Status != StatusCreated {
				return a, false
			}
			a.Status = StatusFunded
			a.LastUpdatedAtBlock = lg.BlockNumber
			applied = true
			return a, true
		})
		return applied, err

	case sigHex(sigAgreementFilled):
		if len(lg.Topics) != 3 {
			return false, fmt.Errorf("AgreementFilled: expected 3 topics, got %d", len(lg.Topics))
		}
		filler := addressFromTopic(lg.Topics[2])
		var applied bool
		err := idx.store.Upsert(agreementID, func(a Agreement) (Agreement, bool) {
			if a.Status == StatusFilled || a.Status == StatusCancelled || a.Status == StatusRefunded {
				return a, false
			}
			a.Status = StatusFilled
			a.Filler = filler
			a.LastUpdatedAtBlock = lg.BlockNumber
			applied = true
			return a, true
		})
		return applied, err

	case sigHex(sigAgreementCancelled):
		if len(lg.Topics) != 3 {
			return false, fmt.Errorf("AgreementCancelled: expected 3 topics, got %d", len(lg.Topics))
		}
		by := addressFromTopic(lg.Topics[2])
		var applied bool
		err := idx.store.Upsert(agreementID, func(a Agreement) (Agreement, bool) {
			if a.Status == StatusFilled || a.Status == StatusCancelled || a.Status == StatusRefunded {
				return a, false
			}
			a.Status = StatusCancelled
			a.CancelledBy = by
			a.LastUpdatedAtBlock = lg.BlockNumber
			applied = true
			return a, true
		})
		return applied, err

	case sigHex(sigAgreementRefunded):
		if len(lg.Topics) != 3 {
			return false, fmt.Errorf("AgreementRefunded: expected 3 topics, got %d", len(lg.Topics))
		}
		to := addressFromTopic(lg.Topics[2])
		amount := new(big.Int).SetBytes(lg.Data)
		var applied bool
		err := idx.store.Upsert(agreementID, func(a Agreement) (Agreement, bool) {
			if a.Status == StatusFilled || a.Status == StatusCancelled || a.Status == StatusRefunded {
				return a, false
			}
			a.Status = StatusRefunded
			a.RefundedTo = to
			a.RefundedWbtxAmount = amount.String()
			a.LastUpdatedAtBlock = lg.BlockNumber
			applied = true
			return a, true
		})
		return applied, err

	default:
		return false, fmt.Errorf("unknown event signature %s", tl.sig)
	}
}

type createdFields struct {
	wbtxRecipient         string
	counterAsset          string
	counterAssetRecipient string
	wbtxAmount            *big.Int
	counterAmount         *big.Int
	expiry                uint64
	salt                  uint64
	metadataHash          string
}

// decodeAgreementCreatedData ABI-decodes AgreementCreated's non-indexed
// data: (address wbtxRecipient, address counterAsset, address
// counterAssetRecipient, uint256 wbtxAmount, uint256 counterAmount, uint64
// expiry, uint64 salt, bytes32 metadataHash) -- ALL static (no dynamic
// fields), so this is simply 8 consecutive 32-byte words.
func decodeAgreementCreatedData(data []byte) (createdFields, error) {
	if len(data) < 32*8 {
		return createdFields{}, fmt.Errorf("AgreementCreated data too short: %d bytes, want >= 256", len(data))
	}
	word := func(i int) []byte { return data[32*i : 32*i+32] }
	addr := func(i int) string { return "0x" + hex.EncodeToString(word(i)[12:32]) }
	u64 := func(i int) uint64 {
		w := word(i)
		var v uint64
		for _, b := range w[24:32] {
			v = v<<8 | uint64(b)
		}
		return v
	}
	return createdFields{
		wbtxRecipient:         addr(0),
		counterAsset:          addr(1),
		counterAssetRecipient: addr(2),
		wbtxAmount:            new(big.Int).SetBytes(word(3)),
		counterAmount:         new(big.Int).SetBytes(word(4)),
		expiry:                u64(5),
		salt:                  u64(6),
		metadataHash:          "0x" + hex.EncodeToString(word(7)),
	}, nil
}

func addressFromTopic(topic string) string {
	b, err := hex.DecodeString(strings.TrimPrefix(topic, "0x"))
	if err != nil || len(b) != 32 {
		return topic
	}
	return "0x" + hex.EncodeToString(b[12:32])
}
