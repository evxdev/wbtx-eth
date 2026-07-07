package releaser

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"math/big"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/evx/eth-wbtx-lite-bridge/internal/btxrpc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/ethrpc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/store"
)

// zeroDestinationHash is the "0x"+64-zero-hex-char string that matches
// encodeRedeemState's default (unset) on-chain destinationHash word.
var zeroDestinationHash = "0x" + strings.Repeat("00", 32)

// fakeEthRPC serves a single canned redeems(uint256) return value (and
// nothing else this package needs).
type fakeEthRPC struct {
	returnData []byte
}

func (f *fakeEthRPC) BlockNumber(ctx context.Context) (uint64, error) { return 0, nil }
func (f *fakeEthRPC) ChainID(ctx context.Context) (uint64, error)     { return 31337, nil }
func (f *fakeEthRPC) Call(ctx context.Context, to string, data []byte) ([]byte, error) {
	return f.returnData, nil
}
func (f *fakeEthRPC) SendTransaction(ctx context.Context, from, to string, data []byte) (string, error) {
	return "", nil
}
func (f *fakeEthRPC) TransactionReceipt(ctx context.Context, txHash string) (uint64, bool, error) {
	return 0, false, nil
}
func (f *fakeEthRPC) GetLogs(ctx context.Context, filter ethrpc.LogFilter) ([]ethrpc.Log, error) {
	return nil, nil
}
func (f *fakeEthRPC) GasPrice(ctx context.Context) (*big.Int, error) { return big.NewInt(0), nil }
func (f *fakeEthRPC) EstimateGas(ctx context.Context, from, to string, data []byte) (uint64, error) {
	return 0, nil
}
func (f *fakeEthRPC) NonceAt(ctx context.Context, addr string, pending bool) (uint64, error) {
	return 0, nil
}

// encodeRedeemState builds the exact 8-word (256-byte) tuple
// EthereumWBTXBridge's `redeems(uint256)` auto-getter returns, matching
// FetchRedeemState's decode offsets.
func encodeRedeemState(fulfilled, refunded bool, amountSat, refundAfter uint64) []byte {
	return encodeRedeemStateWithDest(fulfilled, refunded, amountSat, refundAfter, [32]byte{})
}

// encodeRedeemStateWithDest is encodeRedeemState plus an explicit
// destinationHash word, for tests that need to assert on the P1
// fetch-vs-job reconciliation check.
func encodeRedeemStateWithDest(fulfilled, refunded bool, amountSat, refundAfter uint64, destHash [32]byte) []byte {
	out := make([]byte, 256)
	// word0: from (leave zero)
	// word1: amountWbtx (leave zero)
	binary.BigEndian.PutUint64(out[64+24:96], amountSat)
	copy(out[96:128], destHash[:])
	binary.BigEndian.PutUint64(out[128+24:160], uint64(time.Now().Unix())) // requestedAt (irrelevant to tests)
	binary.BigEndian.PutUint64(out[160+24:192], refundAfter)
	if fulfilled {
		out[192+31] = 1
	}
	if refunded {
		out[224+31] = 1
	}
	return out
}

// fakeBtxWallet is a scriptable mock btxd wallet RPC server for the
// createrawtransaction/fundrawtransaction/signrawtransactionwithwallet/
// decoderawtransaction/sendrawtransaction sequence.
type fakeBtxWallet struct {
	mu        sync.Mutex
	sendErr   string // if non-empty, sendrawtransaction returns this rpc error message
	sendCalls []string
	server    *httptest.Server
}

func newFakeBtxWallet(t *testing.T) *fakeBtxWallet {
	t.Helper()
	f := &fakeBtxWallet{}
	f.server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Method string        `json:"method"`
			Params []interface{} `json:"params"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, "bad request", http.StatusBadRequest)
			return
		}
		f.mu.Lock()
		defer f.mu.Unlock()
		var result interface{}
		switch req.Method {
		case "createrawtransaction":
			result = "unsignedhex"
		case "fundrawtransaction":
			result = map[string]interface{}{"hex": "fundedhex", "fee": 0.0001, "changepos": 1}
		case "signrawtransactionwithwallet":
			result = map[string]interface{}{"hex": "signedhex", "complete": true}
		case "decoderawtransaction":
			result = map[string]interface{}{"txid": "deterministic-txid-abc"}
		case "sendrawtransaction":
			f.sendCalls = append(f.sendCalls, req.Params[0].(string))
			if f.sendErr != "" {
				resp := map[string]interface{}{"error": map[string]interface{}{"code": -27, "message": f.sendErr}}
				_ = json.NewEncoder(w).Encode(resp)
				return
			}
			result = "deterministic-txid-abc"
		default:
			resp := map[string]interface{}{"error": map[string]interface{}{"code": -32601, "message": "method not found: " + req.Method}}
			_ = json.NewEncoder(w).Encode(resp)
			return
		}
		raw, _ := json.Marshal(result)
		resp := map[string]interface{}{"result": json.RawMessage(raw)}
		w.Header().Set("content-type", "application/json")
		_ = json.NewEncoder(w).Encode(resp)
	}))
	t.Cleanup(f.server.Close)
	return f
}

func testJob(redeemID uint64) store.RedeemJob {
	script := make([]byte, 34)
	script[0] = 0x52
	script[1] = 0x20
	for i := 2; i < 34; i++ {
		script[i] = 0xAB
	}
	return store.RedeemJob{
		RedeemID:                redeemID,
		From:                    "0x1111111111111111111111111111111111111111",
		AmountSat:               50_000_000,
		DestinationScriptPubKey: "0x" + fmt.Sprintf("%x", script),
		DestinationHash:         zeroDestinationHash,
	}
}

func testStores(t *testing.T, jobs ...store.RedeemJob) (*store.RedeemJobStore, *store.ReleaseStore) {
	t.Helper()
	dir := t.TempDir()
	js, err := store.NewRedeemJobStore(filepath.Join(dir, "jobs.json"))
	if err != nil {
		t.Fatalf("NewRedeemJobStore: %v", err)
	}
	for _, j := range jobs {
		if _, err := js.Put(j); err != nil {
			t.Fatalf("Put job: %v", err)
		}
	}
	rs, err := store.NewReleaseStore(filepath.Join(dir, "released.json"))
	if err != nil {
		t.Fatalf("NewReleaseStore: %v", err)
	}
	return js, rs
}

func TestProcessNext_SuccessfulRelease(t *testing.T) {
	job := testJob(1)
	ethRPC := &fakeEthRPC{returnData: encodeRedeemState(false, false, job.AmountSat, uint64(time.Now().Add(24*time.Hour).Unix()))}
	btxSrv := newFakeBtxWallet(t)
	btxRPC := btxrpc.New(btxSrv.server.URL, "", "")
	jobs, released := testStores(t, job)

	r := New(ethRPC, btxRPC, Config{BridgeAddress: "0xBridge", RefundGraceSeconds: 3600}, jobs, released, nil)
	didRelease, err := r.ProcessNext(context.Background())
	if err != nil {
		t.Fatalf("ProcessNext: %v", err)
	}
	if !didRelease {
		t.Fatalf("expected a release to happen")
	}
	entry, ok := released.IsSettled(fmt.Sprintf("%016x", job.RedeemID))
	if !ok || entry.BTXTxID != "deterministic-txid-abc" {
		t.Fatalf("expected settled entry, got %+v ok=%v", entry, ok)
	}
}

func TestProcessNext_SkipsAlreadyFulfilled(t *testing.T) {
	job := testJob(2)
	ethRPC := &fakeEthRPC{returnData: encodeRedeemState(true, false, job.AmountSat, uint64(time.Now().Add(24*time.Hour).Unix()))}
	btxSrv := newFakeBtxWallet(t)
	btxRPC := btxrpc.New(btxSrv.server.URL, "", "")
	jobs, released := testStores(t, job)

	r := New(ethRPC, btxRPC, Config{BridgeAddress: "0xBridge", RefundGraceSeconds: 3600}, jobs, released, nil)
	didRelease, err := r.ProcessNext(context.Background())
	if err != nil {
		t.Fatalf("ProcessNext: %v", err)
	}
	if didRelease {
		t.Fatalf("must not release an already-fulfilled redeem")
	}
	if len(btxSrv.sendCalls) != 0 {
		t.Fatalf("must never call sendrawtransaction for an already-fulfilled redeem")
	}
}

func TestProcessNext_AbortsNearRefundWindow(t *testing.T) {
	job := testJob(3)
	// refundAfter is only 60s in the future; grace is 3600s -> abort.
	ethRPC := &fakeEthRPC{returnData: encodeRedeemState(false, false, job.AmountSat, uint64(time.Now().Add(60*time.Second).Unix()))}
	btxSrv := newFakeBtxWallet(t)
	btxRPC := btxrpc.New(btxSrv.server.URL, "", "")
	jobs, released := testStores(t, job)

	r := New(ethRPC, btxRPC, Config{BridgeAddress: "0xBridge", RefundGraceSeconds: 3600}, jobs, released, nil)
	didRelease, err := r.ProcessNext(context.Background())
	if err != nil {
		t.Fatalf("ProcessNext: %v", err)
	}
	if didRelease {
		t.Fatalf("must abort a release racing the refund window (B-15)")
	}
	if len(btxSrv.sendCalls) != 0 {
		t.Fatalf("must never broadcast when aborting for refund-window proximity")
	}
	if released.IsKnown(fmt.Sprintf("%016x", job.RedeemID)) {
		t.Fatalf("an aborted release must not be recorded as known/in-flight")
	}
}

func TestReconcile_CrashAfterSignedNeverDoublePays(t *testing.T) {
	job := testJob(4)
	btxSrv := newFakeBtxWallet(t)
	btxRPC := btxrpc.New(btxSrv.server.URL, "", "")
	jobs, released := testStores(t, job)
	key := fmt.Sprintf("%016x", job.RedeemID)

	// Simulate a prior run that got as far as MarkIntent (signed, txid
	// known) but crashed before/during the original broadcast.
	if err := released.MarkIntent(store.ReleaseEntry{
		RedeemIDHex:  key,
		BTXTxID:      "deterministic-txid-abc",
		SignedRawHex: "signedhex-from-before-crash",
	}); err != nil {
		t.Fatalf("MarkIntent: %v", err)
	}

	ethRPC := &fakeEthRPC{returnData: encodeRedeemState(false, false, job.AmountSat, uint64(time.Now().Add(24*time.Hour).Unix()))}
	r := New(ethRPC, btxRPC, Config{BridgeAddress: "0xBridge", RefundGraceSeconds: 3600}, jobs, released, nil)

	if _, err := r.ProcessNext(context.Background()); err != nil {
		t.Fatalf("ProcessNext (reconcile): %v", err)
	}
	if len(btxSrv.sendCalls) != 1 || btxSrv.sendCalls[0] != "signedhex-from-before-crash" {
		t.Fatalf("expected exactly one rebroadcast of the PRE-CRASH signed hex, got %v", btxSrv.sendCalls)
	}
	entry, ok := released.IsSettled(key)
	if !ok || entry.BTXTxID != "deterministic-txid-abc" {
		t.Fatalf("expected settlement after reconciliation, got %+v ok=%v", entry, ok)
	}
}

func TestReconcile_CrashAfterBroadcastIdempotent(t *testing.T) {
	job := testJob(5)
	btxSrv := newFakeBtxWallet(t)
	btxSrv.sendErr = "already have transaction deterministic-txid-abc"
	btxRPC := btxrpc.New(btxSrv.server.URL, "", "")
	jobs, released := testStores(t, job)
	key := fmt.Sprintf("%016x", job.RedeemID)

	if err := released.MarkIntent(store.ReleaseEntry{
		RedeemIDHex:  key,
		BTXTxID:      "deterministic-txid-abc",
		SignedRawHex: "signedhex-already-broadcast",
	}); err != nil {
		t.Fatalf("MarkIntent: %v", err)
	}

	ethRPC := &fakeEthRPC{returnData: encodeRedeemState(false, false, job.AmountSat, uint64(time.Now().Add(24*time.Hour).Unix()))}
	r := New(ethRPC, btxRPC, Config{BridgeAddress: "0xBridge", RefundGraceSeconds: 3600}, jobs, released, nil)

	if _, err := r.ProcessNext(context.Background()); err != nil {
		t.Fatalf("ProcessNext (reconcile idempotent): %v", err)
	}
	entry, ok := released.IsSettled(key)
	if !ok {
		t.Fatalf("expected settlement even though the node reported the tx already known")
	}
	if entry.BTXTxID != "deterministic-txid-abc" {
		t.Fatalf("entry.BTXTxID = %q", entry.BTXTxID)
	}
}

func TestProcessNext_AlreadySettledIsSkippedEntirely(t *testing.T) {
	job := testJob(6)
	jobs, released := testStores(t, job)
	key := fmt.Sprintf("%016x", job.RedeemID)
	if err := released.Finalize(store.ReleaseEntry{RedeemIDHex: key, BTXTxID: "already-done"}); err != nil {
		t.Fatalf("Finalize: %v", err)
	}
	btxSrv := newFakeBtxWallet(t)
	btxRPC := btxrpc.New(btxSrv.server.URL, "", "")
	ethRPC := &fakeEthRPC{} // must never even be called

	r := New(ethRPC, btxRPC, Config{BridgeAddress: "0xBridge", RefundGraceSeconds: 3600}, jobs, released, nil)
	didRelease, err := r.ProcessNext(context.Background())
	if err != nil {
		t.Fatalf("ProcessNext: %v", err)
	}
	if didRelease {
		t.Fatalf("must not report a release for an already-settled job")
	}
	if len(btxSrv.sendCalls) != 0 {
		t.Fatalf("must not touch btxd for an already-settled job")
	}
}

func TestFetchRedeemState_RejectsShortReturn(t *testing.T) {
	ethRPC := &fakeEthRPC{returnData: []byte{0x01, 0x02}}
	if _, err := FetchRedeemState(context.Background(), ethRPC, "0xBridge", 1); err == nil {
		t.Fatalf("expected an error for short return data")
	}
}

// TestProcessNext_AbortsOnAmountMismatch asserts the P1 fail-closed
// reconciliation (Opus review): if the local job's AmountSat disagrees
// with the freshly-fetched on-chain redeem record, the releaser must
// refuse to spend anything rather than trust the (possibly stale/wrong)
// local job.
func TestProcessNext_AbortsOnAmountMismatch(t *testing.T) {
	job := testJob(7)
	// Chain says a different amount than the job record.
	ethRPC := &fakeEthRPC{returnData: encodeRedeemState(false, false, job.AmountSat+1, uint64(time.Now().Add(24*time.Hour).Unix()))}
	btxSrv := newFakeBtxWallet(t)
	btxRPC := btxrpc.New(btxSrv.server.URL, "", "")
	jobs, released := testStores(t, job)
	key := fmt.Sprintf("%016x", job.RedeemID)

	r := New(ethRPC, btxRPC, Config{BridgeAddress: "0xBridge", RefundGraceSeconds: 3600}, jobs, released, nil)
	didRelease, err := r.ProcessNext(context.Background())
	if err == nil {
		t.Fatalf("expected an amount-mismatch error, got nil (didRelease=%v)", didRelease)
	}
	if didRelease {
		t.Fatalf("must not report a release on amount mismatch")
	}
	if len(btxSrv.sendCalls) != 0 {
		t.Fatalf("must never broadcast BTX on amount mismatch, got sendCalls=%v", btxSrv.sendCalls)
	}
	if released.IsKnown(key) {
		t.Fatalf("an aborted (mismatched) release must not be recorded as known/in-flight/settled")
	}
}

// TestProcessNext_AbortsOnDestinationHashMismatch mirrors the amount-
// mismatch test for the destination hash half of the P1 check.
func TestProcessNext_AbortsOnDestinationHashMismatch(t *testing.T) {
	job := testJob(8)
	// Chain's destinationHash is non-zero; job.DestinationHash (set by
	// testJob) is the all-zero hash -- a mismatch.
	chainDest := [32]byte{0xDE, 0xAD, 0xBE, 0xEF}
	ethRPC := &fakeEthRPC{returnData: encodeRedeemStateWithDest(false, false, job.AmountSat, uint64(time.Now().Add(24*time.Hour).Unix()), chainDest)}
	btxSrv := newFakeBtxWallet(t)
	btxRPC := btxrpc.New(btxSrv.server.URL, "", "")
	jobs, released := testStores(t, job)
	key := fmt.Sprintf("%016x", job.RedeemID)

	r := New(ethRPC, btxRPC, Config{BridgeAddress: "0xBridge", RefundGraceSeconds: 3600}, jobs, released, nil)
	didRelease, err := r.ProcessNext(context.Background())
	if err == nil {
		t.Fatalf("expected a destinationHash-mismatch error, got nil (didRelease=%v)", didRelease)
	}
	if didRelease {
		t.Fatalf("must not report a release on destinationHash mismatch")
	}
	if len(btxSrv.sendCalls) != 0 {
		t.Fatalf("must never broadcast BTX on destinationHash mismatch, got sendCalls=%v", btxSrv.sendCalls)
	}
	if released.IsKnown(key) {
		t.Fatalf("an aborted (mismatched) release must not be recorded as known/in-flight/settled")
	}
}
