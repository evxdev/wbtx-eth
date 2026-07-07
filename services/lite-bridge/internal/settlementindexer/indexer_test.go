package settlementindexer

import (
	"context"
	"encoding/binary"
	"encoding/hex"
	"math/big"
	"path/filepath"
	"testing"

	"github.com/evx/eth-wbtx-lite-bridge/internal/ethrpc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/store"
)

// fakeEthRPC serves a fixed set of logs (all returned regardless of the
// requested topic -- the indexer itself filters/tags), and a fixed tip.
type fakeEthRPC struct {
	height uint64
	logs   map[string][]ethrpc.Log // keyed by topic0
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
	if len(filter.Topics) == 0 {
		return nil, nil
	}
	var out []ethrpc.Log
	for _, lg := range f.logs[filter.Topics[0]] {
		if lg.BlockNumber >= filter.FromBlock && lg.BlockNumber <= filter.ToBlock {
			out = append(out, lg)
		}
	}
	return out, nil
}

func addrTopic(a string) string {
	b, _ := hex.DecodeString(a)
	w := make([]byte, 32)
	copy(w[32-len(b):], b)
	return "0x" + hex.EncodeToString(w)
}

func bytes32Topic(tag string) string {
	return "0x" + tag + fmtRepeat("0", 64-len(tag))
}

func fmtRepeat(s string, n int) string {
	out := make([]byte, n)
	for i := range out {
		out[i] = s[0]
	}
	return string(out)
}

func word64(v uint64) []byte {
	w := make([]byte, 32)
	binary.BigEndian.PutUint64(w[24:], v)
	return w
}

func wordAddr(a string) []byte {
	b, _ := hex.DecodeString(a)
	w := make([]byte, 32)
	copy(w[12:], b)
	return w
}

func encodeCreatedData(wbtxRecipient, counterAsset, counterAssetRecipient string, wbtxAmount, counterAmount uint64, expiry, salt uint64) []byte {
	var out []byte
	out = append(out, wordAddr(wbtxRecipient)...)
	out = append(out, wordAddr(counterAsset)...)
	out = append(out, wordAddr(counterAssetRecipient)...)
	out = append(out, word64(wbtxAmount)...)
	out = append(out, word64(counterAmount)...)
	out = append(out, word64(expiry)...)
	out = append(out, word64(salt)...)
	out = append(out, make([]byte, 32)...) // metadataHash = zero
	return out
}

func testStores(t *testing.T) (*Store, *store.CursorStore) {
	t.Helper()
	dir := t.TempDir()
	st, err := NewStore(filepath.Join(dir, "agreements.json"))
	if err != nil {
		t.Fatalf("NewStore: %v", err)
	}
	cursor := store.NewCursorStore(filepath.Join(dir, "cursor.json"))
	return st, cursor
}

func TestPollOnce_CreateThenFundLifecycle(t *testing.T) {
	agreementID := bytes32Topic("aa")
	maker := "1111111111111111111111111111111111111111"
	counterparty := "2222222222222222222222222222222222222222"
	data := encodeCreatedData("3333333333333333333333333333333333333333", "0000000000000000000000000000000000000000", "4444444444444444444444444444444444444444", 100, 200, 9999999999, 1)

	rpc := &fakeEthRPC{
		height: 112,
		logs: map[string][]ethrpc.Log{
			sigHex(sigAgreementCreated): {
				{Topics: []string{sigHex(sigAgreementCreated), agreementID, addrTopic(maker), addrTopic(counterparty)}, Data: data, BlockNumber: 100, LogIndex: 0},
			},
			sigHex(sigAgreementFunded): {
				{Topics: []string{sigHex(sigAgreementFunded), agreementID}, BlockNumber: 100, LogIndex: 1},
			},
		},
	}
	st, cursor := testStores(t)
	idx := New(rpc, Config{SettlementAddress: "0xSettlement", MinConfirmations: 0}, st, cursor, nil)

	applied, err := idx.PollOnce(context.Background())
	if err != nil {
		t.Fatalf("PollOnce: %v", err)
	}
	if applied != 2 {
		t.Fatalf("applied = %d, want 2", applied)
	}
	a, ok := st.Get(agreementID)
	if !ok {
		t.Fatalf("agreement not found")
	}
	if a.Status != StatusFunded {
		t.Fatalf("status = %q, want funded", a.Status)
	}
	if a.Maker != "0x"+maker {
		t.Fatalf("maker = %q", a.Maker)
	}
	if a.Counterparty != "0x"+counterparty {
		t.Fatalf("counterparty = %q", a.Counterparty)
	}
	if a.WbtxAmount != "100" || a.CounterAmount != "200" {
		t.Fatalf("amounts = %s/%s", a.WbtxAmount, a.CounterAmount)
	}
}

func TestPollOnce_FundedThenCancelledIsTerminal(t *testing.T) {
	agreementID := bytes32Topic("bb")
	data := encodeCreatedData("3333333333333333333333333333333333333333", "0000000000000000000000000000000000000000", "4444444444444444444444444444444444444444", 100, 200, 9999999999, 1)
	canceller := "5555555555555555555555555555555555555555"

	rpc := &fakeEthRPC{
		height: 112,
		logs: map[string][]ethrpc.Log{
			sigHex(sigAgreementCreated): {
				{Topics: []string{sigHex(sigAgreementCreated), agreementID, addrTopic("1111111111111111111111111111111111111111"), addrTopic("0000000000000000000000000000000000000000")}, Data: data, BlockNumber: 100, LogIndex: 0},
			},
			sigHex(sigAgreementFunded): {
				{Topics: []string{sigHex(sigAgreementFunded), agreementID}, BlockNumber: 100, LogIndex: 1},
			},
			sigHex(sigAgreementCancelled): {
				{Topics: []string{sigHex(sigAgreementCancelled), agreementID, addrTopic(canceller)}, BlockNumber: 105, LogIndex: 0},
			},
		},
	}
	st, cursor := testStores(t)
	idx := New(rpc, Config{SettlementAddress: "0xSettlement", MinConfirmations: 0}, st, cursor, nil)
	if _, err := idx.PollOnce(context.Background()); err != nil {
		t.Fatalf("PollOnce: %v", err)
	}
	a, _ := st.Get(agreementID)
	if a.Status != StatusCancelled || a.CancelledBy != "0x"+canceller {
		t.Fatalf("agreement = %+v", a)
	}

	// A terminal state must never be overwritten by a stray later poll
	// re-observing the same (or any further) event for this agreement.
	applied2, err := idx.PollOnce(context.Background())
	if err != nil {
		t.Fatalf("PollOnce 2: %v", err)
	}
	if applied2 != 0 {
		t.Fatalf("re-poll must not re-apply already-processed events, applied=%d", applied2)
	}
}

func TestPollOnce_FillWithPermitCreatesThenFillsAtomically(t *testing.T) {
	agreementID := bytes32Topic("cc")
	data := encodeCreatedData("3333333333333333333333333333333333333333", "0000000000000000000000000000000000000000", "4444444444444444444444444444444444444444", 100, 200, 9999999999, 1)
	filler := "6666666666666666666666666666666666666666"

	// fillWithPermit emits AgreementCreated then AgreementFilled in the
	// SAME transaction/block -- NO AgreementFunded in between.
	rpc := &fakeEthRPC{
		height: 112,
		logs: map[string][]ethrpc.Log{
			sigHex(sigAgreementCreated): {
				{Topics: []string{sigHex(sigAgreementCreated), agreementID, addrTopic("1111111111111111111111111111111111111111"), addrTopic("0000000000000000000000000000000000000000")}, Data: data, BlockNumber: 100, LogIndex: 0},
			},
			sigHex(sigAgreementFilled): {
				{Topics: []string{sigHex(sigAgreementFilled), agreementID, addrTopic(filler)}, BlockNumber: 100, LogIndex: 1},
			},
		},
	}
	st, cursor := testStores(t)
	idx := New(rpc, Config{SettlementAddress: "0xSettlement", MinConfirmations: 0}, st, cursor, nil)
	applied, err := idx.PollOnce(context.Background())
	if err != nil {
		t.Fatalf("PollOnce: %v", err)
	}
	if applied != 2 {
		t.Fatalf("applied = %d, want 2", applied)
	}
	a, _ := st.Get(agreementID)
	if a.Status != StatusFilled || a.Filler != "0x"+filler {
		t.Fatalf("agreement = %+v", a)
	}
}
