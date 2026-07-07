package redeemwatcher

import (
	"context"
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"math/big"
	"path/filepath"
	"testing"

	"github.com/evx/eth-wbtx-lite-bridge/internal/ethrpc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/store"
)

// fakeEthRPC implements ethrpc.Client entirely in-memory for testing the
// watcher's confirmation-depth gating and log decoding without a live node.
type fakeEthRPC struct {
	height uint64
	logs   []ethrpc.Log
}

func (f *fakeEthRPC) BlockNumber(ctx context.Context) (uint64, error) { return f.height, nil }
func (f *fakeEthRPC) ChainID(ctx context.Context) (uint64, error)     { return 31337, nil }
func (f *fakeEthRPC) Call(ctx context.Context, to string, data []byte) ([]byte, error) {
	return nil, nil
}
func (f *fakeEthRPC) SendTransaction(ctx context.Context, from, to string, data []byte) (string, error) {
	return "", nil
}
func (f *fakeEthRPC) TransactionReceipt(ctx context.Context, txHash string) (uint64, bool, error) {
	return 0, false, nil
}
func (f *fakeEthRPC) GasPrice(ctx context.Context) (*big.Int, error) { return big.NewInt(0), nil }
func (f *fakeEthRPC) EstimateGas(ctx context.Context, from, to string, data []byte) (uint64, error) {
	return 0, nil
}
func (f *fakeEthRPC) NonceAt(ctx context.Context, addr string, pending bool) (uint64, error) {
	return 0, nil
}
func (f *fakeEthRPC) GetLogs(ctx context.Context, filter ethrpc.LogFilter) ([]ethrpc.Log, error) {
	var out []ethrpc.Log
	for _, lg := range f.logs {
		if lg.BlockNumber >= filter.FromBlock && lg.BlockNumber <= filter.ToBlock {
			out = append(out, lg)
		}
	}
	return out, nil
}

// encodeWord32 encodes v right-aligned into a 32-byte word.
func encodeWord32(v uint64) []byte {
	w := make([]byte, 32)
	binary.BigEndian.PutUint64(w[24:], v)
	return w
}

func encodeUint256Word(v *big.Int) []byte {
	w := make([]byte, 32)
	b := v.Bytes()
	copy(w[32-len(b):], b)
	return w
}

// encodeRedeemRequestedData builds the exact ABI data blob
// (uint64 amountSat, bytes btxDestination, uint256 amountWbtx) this
// package's decodeRedeemRequestedData expects, mirroring solidity's
// non-indexed event data encoding.
func encodeRedeemRequestedData(amountSat uint64, btxDestination []byte, amountWbtx *big.Int) []byte {
	head := append([]byte{}, encodeWord32(amountSat)...)
	head = append(head, encodeWord32(96)...) // offset to tail (3 head words * 32)
	head = append(head, encodeUint256Word(amountWbtx)...)
	lenWord := encodeWord32(uint64(len(btxDestination)))
	tail := append([]byte{}, lenWord...)
	tail = append(tail, btxDestination...)
	pad := (32 - len(btxDestination)%32) % 32
	tail = append(tail, make([]byte, pad)...)
	return append(head, tail...)
}

func p2mrScript(root byte) []byte {
	s := make([]byte, 34)
	s[0] = 0x52
	s[1] = 0x20
	for i := 2; i < 34; i++ {
		s[i] = root
	}
	return s
}

func topicHex(redeemID uint64) string {
	w := encodeWord32(redeemID)
	return "0x" + hex.EncodeToString(w)
}

func addressTopic(addr string) string {
	b, _ := hex.DecodeString(addr)
	w := make([]byte, 32)
	copy(w[32-len(b):], b)
	return "0x" + hex.EncodeToString(w)
}

func makeLog(blockNumber, redeemID uint64, from string, amountSat uint64, script []byte, amountWbtx *big.Int, logIndex uint64) ethrpc.Log {
	return ethrpc.Log{
		Address:     "0xBridge",
		Topics:      []string{RedeemRequestedSignatureHex(), topicHex(redeemID), addressTopic(from)},
		Data:        encodeRedeemRequestedData(amountSat, script, amountWbtx),
		BlockNumber: blockNumber,
		TxHash:      fmt.Sprintf("0xtx%d", redeemID),
		LogIndex:    logIndex,
	}
}

func testStores(t *testing.T) (*store.RedeemJobStore, *store.CursorStore) {
	t.Helper()
	dir := t.TempDir()
	jobs, err := store.NewRedeemJobStore(filepath.Join(dir, "jobs.json"))
	if err != nil {
		t.Fatalf("NewRedeemJobStore: %v", err)
	}
	cursor := store.NewCursorStore(filepath.Join(dir, "cursor.json"))
	return jobs, cursor
}

func TestPollOnce_DecodesLogAndPreservesScript(t *testing.T) {
	script := p2mrScript(0xAB)
	lg := makeLog(100, 1, "1111111111111111111111111111111111111111", 50_000_000, script, big.NewInt(500_000_000_000), 0)
	rpc := &fakeEthRPC{height: 112, logs: []ethrpc.Log{lg}}
	jobs, cursor := testStores(t)
	w := New(rpc, Config{BridgeAddress: "0xBridge", MinConfirmations: 12}, jobs, cursor, nil)

	created, err := w.PollOnce(context.Background())
	if err != nil {
		t.Fatalf("PollOnce: %v", err)
	}
	if created != 1 {
		t.Fatalf("created = %d, want 1", created)
	}
	job, ok := jobs.Get(1)
	if !ok {
		t.Fatalf("job for redeemId=1 not found")
	}
	if job.AmountSat != 50_000_000 {
		t.Fatalf("AmountSat = %d, want 50000000", job.AmountSat)
	}
	if job.From != "0x1111111111111111111111111111111111111111" {
		t.Fatalf("From = %q", job.From)
	}
	wantScript := "0x" + hex.EncodeToString(script)
	if job.DestinationScriptPubKey != wantScript {
		t.Fatalf("DestinationScriptPubKey = %q, want %q (raw script must be preserved)", job.DestinationScriptPubKey, wantScript)
	}
	if job.AmountWbtxDecimal != "500000000000" {
		t.Fatalf("AmountWbtxDecimal = %q", job.AmountWbtxDecimal)
	}
}

func TestPollOnce_ConfirmationDepthGating(t *testing.T) {
	script := p2mrScript(0xCD)
	lg := makeLog(100, 2, "2222222222222222222222222222222222222222", 1_000_000, script, big.NewInt(10_000_000_000), 0)
	rpc := &fakeEthRPC{height: 105, logs: []ethrpc.Log{lg}} // confirmations = 105-100 = 5, below minConf=12
	jobs, cursor := testStores(t)
	w := New(rpc, Config{BridgeAddress: "0xBridge", MinConfirmations: 12}, jobs, cursor, nil)

	created, err := w.PollOnce(context.Background())
	if err != nil {
		t.Fatalf("PollOnce: %v", err)
	}
	if created != 0 {
		t.Fatalf("created = %d, want 0 (not yet confirmed)", created)
	}

	rpc.height = 112 // confirmations now 12
	created, err = w.PollOnce(context.Background())
	if err != nil {
		t.Fatalf("PollOnce (mature): %v", err)
	}
	if created != 1 {
		t.Fatalf("created = %d, want 1 once confirmed", created)
	}
}

func TestPollOnce_RejectsNonP2MRScript(t *testing.T) {
	badScript := []byte{0x00, 0x14, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18} // wrong prefix + length
	lg := makeLog(100, 3, "3333333333333333333333333333333333333333", 1_000_000, badScript, big.NewInt(10_000_000_000), 0)
	rpc := &fakeEthRPC{height: 112, logs: []ethrpc.Log{lg}}
	jobs, cursor := testStores(t)
	w := New(rpc, Config{BridgeAddress: "0xBridge", MinConfirmations: 12}, jobs, cursor, nil)

	created, err := w.PollOnce(context.Background())
	if err != nil {
		t.Fatalf("PollOnce: %v", err)
	}
	if created != 0 {
		t.Fatalf("created = %d, want 0 for a non-P2MR script", created)
	}
}

func TestPollOnce_NeverTwoJobsForSameRedeemID(t *testing.T) {
	script := p2mrScript(0xEF)
	lg := makeLog(100, 4, "4444444444444444444444444444444444444444", 1_000_000, script, big.NewInt(10_000_000_000), 0)
	rpc := &fakeEthRPC{height: 112, logs: []ethrpc.Log{lg}}
	jobs, cursor := testStores(t)
	w := New(rpc, Config{BridgeAddress: "0xBridge", MinConfirmations: 12}, jobs, cursor, nil)

	if _, err := w.PollOnce(context.Background()); err != nil {
		t.Fatalf("PollOnce 1: %v", err)
	}
	// Re-poll (the cursor has already advanced past this log's block, so a
	// well-behaved watcher won't even re-fetch it — but the RedeemJobStore
	// dedup-by-redeemId is the real guard even if it did).
	created, err := w.PollOnce(context.Background())
	if err != nil {
		t.Fatalf("PollOnce 2: %v", err)
	}
	if created != 0 {
		t.Fatalf("created = %d on re-poll, want 0 (already known)", created)
	}
	if len(jobs.All()) != 1 {
		t.Fatalf("jobs.All() = %d, want exactly 1", len(jobs.All()))
	}
}
