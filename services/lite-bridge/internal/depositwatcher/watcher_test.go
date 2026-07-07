package depositwatcher

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"sync"
	"testing"

	"github.com/evx/eth-wbtx-lite-bridge/internal/btxrpc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/store"
)

// canonicalMemo builds a 49-byte canonical EVX deposit memo:
// 0x01 || recipient(32, low-20=addr) || amount(8 LE) || chainID(8 LE).
func canonicalMemo(recipientByte byte, amount, chainID uint64) []byte {
	memo := make([]byte, 49)
	memo[0] = 0x01
	for i := 0; i < 20; i++ {
		memo[13+i] = recipientByte
	}
	binary.LittleEndian.PutUint64(memo[33:41], amount)
	binary.LittleEndian.PutUint64(memo[41:49], chainID)
	return memo
}

type scriptPubKey struct {
	ASM     string `json:"asm"`
	Hex     string `json:"hex"`
	Type    string `json:"type"`
	Address string `json:"address,omitempty"`
}

func opReturnVout(memo []byte) map[string]interface{} {
	return map[string]interface{}{
		"value": 0,
		"n":     1,
		"scriptPubKey": scriptPubKey{
			Type: "nulldata",
			ASM:  "OP_RETURN " + fmt.Sprintf("%x", memo),
		},
	}
}

// fakeBtxd is a scriptable mock btxd JSON-RPC server whose responses can be
// mutated between polls (to simulate a deposit maturing across successive
// PollOnce calls).
type fakeBtxd struct {
	mu       sync.Mutex
	tip      uint64
	unspents []map[string]interface{}
	rawTxs   map[string]map[string]interface{} // txid -> getrawtransaction result
	server   *httptest.Server
}

func newFakeBtxd(t *testing.T) *fakeBtxd {
	t.Helper()
	f := &fakeBtxd{rawTxs: map[string]map[string]interface{}{}}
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
		case "getblockcount":
			result = f.tip
		case "getblockhash":
			h := uint64(req.Params[0].(float64))
			result = fmt.Sprintf("hash-at-%d", h)
		case "scantxoutset":
			result = map[string]interface{}{"success": true, "height": f.tip, "unspents": f.unspents}
		case "getrawtransaction":
			txid := req.Params[0].(string)
			tx, ok := f.rawTxs[txid]
			if !ok {
				resp := map[string]interface{}{"error": map[string]interface{}{"code": -5, "message": "no such tx"}}
				_ = json.NewEncoder(w).Encode(resp)
				return
			}
			result = tx
		default:
			resp := map[string]interface{}{"error": map[string]interface{}{"code": -32601, "message": "method not found"}}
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

func (f *fakeBtxd) setTip(h uint64) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.tip = h
}

func (f *fakeBtxd) addUnspent(txid string, vout uint32, height uint64, confirmations uint32, amountBTC string, vouts []map[string]interface{}) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.unspents = append(f.unspents, map[string]interface{}{
		"txid": txid, "vout": vout, "amount": json.Number(amountBTC), "height": height, "confirmations": confirmations,
	})
	f.rawTxs[txid] = map[string]interface{}{
		"txid": txid, "confirmations": confirmations, "vout": vouts,
	}
}

func testWatcher(t *testing.T, f *fakeBtxd, minConf uint64) (*Watcher, *store.Outbox, *store.CursorStore) {
	t.Helper()
	dir := t.TempDir()
	outbox, err := store.NewOutbox(filepath.Join(dir, "outbox.json"))
	if err != nil {
		t.Fatalf("NewOutbox: %v", err)
	}
	cursor := store.NewCursorStore(filepath.Join(dir, "cursor.json"))
	rpc := btxrpc.New(f.server.URL, "", "")
	cfg := Config{
		VaultAddress:       "bcrt1qvault",
		SourceChainID:      1,
		DestinationChainID: 94211,
		MinConfirmations:   minConf,
		DustSat:            10000,
	}
	w := New(rpc, cfg, outbox, cursor, nil)
	return w, outbox, cursor
}

func txid64(tag string) string {
	return tag + fmt.Sprintf("%0*d", 64-len(tag), 0)
}

func TestPollOnce_ValidConfirmedDepositEmits(t *testing.T) {
	f := newFakeBtxd(t)
	f.setTip(112)
	tx := txid64("aa")
	memo := canonicalMemo(0x11, 100_000_000, 94211)
	f.addUnspent(tx, 0, 100, 12, "1.0", []map[string]interface{}{opReturnVout(memo)})

	w, outbox, _ := testWatcher(t, f, 12)
	emitted, err := w.PollOnce(context.Background())
	if err != nil {
		t.Fatalf("PollOnce: %v", err)
	}
	if emitted != 1 {
		t.Fatalf("emitted = %d, want 1", emitted)
	}
	if len(outbox.All()) != 1 {
		t.Fatalf("outbox has %d objects, want 1", len(outbox.All()))
	}
	obj := outbox.All()[0]
	if obj.AmountSat != 100_000_000 || obj.Recipient == "" {
		t.Fatalf("emitted object = %+v", obj)
	}
}

func TestPollOnce_ImmatureDepositNotEmittedThenMatures(t *testing.T) {
	f := newFakeBtxd(t)
	tx := txid64("bb")
	memo := canonicalMemo(0x22, 100_000_000, 94211)

	// Tip such that confirmations = tip - height + 1 = 5 (below minConf=12).
	f.setTip(104)
	f.addUnspent(tx, 0, 100, 5, "1.0", []map[string]interface{}{opReturnVout(memo)})

	w, outbox, _ := testWatcher(t, f, 12)
	emitted, err := w.PollOnce(context.Background())
	if err != nil {
		t.Fatalf("PollOnce (immature): %v", err)
	}
	if emitted != 0 || len(outbox.All()) != 0 {
		t.Fatalf("expected no emission while immature, got emitted=%d outbox=%d", emitted, len(outbox.All()))
	}

	// Advance tip + confirmations to maturity and re-poll (simulating a
	// reorg-free confirmation advance, or equally "no reorg happened").
	f.setTip(111)
	f.mu.Lock()
	f.unspents[0]["confirmations"] = uint32(12)
	f.rawTxs[tx]["confirmations"] = uint32(12)
	f.mu.Unlock()

	emitted, err = w.PollOnce(context.Background())
	if err != nil {
		t.Fatalf("PollOnce (mature): %v", err)
	}
	if emitted != 1 || len(outbox.All()) != 1 {
		t.Fatalf("expected exactly one emission once mature, got emitted=%d outbox=%d", emitted, len(outbox.All()))
	}
}

func TestPollOnce_ReorgBeforeFinalNeverEmits(t *testing.T) {
	f := newFakeBtxd(t)
	tx := txid64("cc")
	memo := canonicalMemo(0x33, 100_000_000, 94211)
	f.setTip(104)
	f.addUnspent(tx, 0, 100, 5, "1.0", []map[string]interface{}{opReturnVout(memo)})

	w, outbox, _ := testWatcher(t, f, 12)
	if _, err := w.PollOnce(context.Background()); err != nil {
		t.Fatalf("PollOnce: %v", err)
	}

	// Simulate the deposit being reorged out before it ever matured: it
	// simply disappears from the next scantxoutset result.
	f.mu.Lock()
	f.unspents = nil
	f.mu.Unlock()
	f.setTip(120)

	emitted, err := w.PollOnce(context.Background())
	if err != nil {
		t.Fatalf("PollOnce (post-reorg): %v", err)
	}
	if emitted != 0 || len(outbox.All()) != 0 {
		t.Fatalf("reorged-out deposit must never be emitted, got emitted=%d outbox=%d", emitted, len(outbox.All()))
	}
}

func TestPollOnce_MalformedMemoRejected(t *testing.T) {
	f := newFakeBtxd(t)
	f.setTip(112)
	tx := txid64("dd")
	junk := []byte("not a valid memo at all, wrong length")
	f.addUnspent(tx, 0, 100, 12, "1.0", []map[string]interface{}{opReturnVout(junk)})

	w, outbox, _ := testWatcher(t, f, 12)
	emitted, err := w.PollOnce(context.Background())
	if err != nil {
		t.Fatalf("PollOnce: %v", err)
	}
	if emitted != 0 || len(outbox.All()) != 0 {
		t.Fatalf("malformed memo must be rejected, got emitted=%d outbox=%d", emitted, len(outbox.All()))
	}
}

func TestPollOnce_WrongChainIDRejected(t *testing.T) {
	f := newFakeBtxd(t)
	f.setTip(112)
	tx := txid64("ee")
	memo := canonicalMemo(0x44, 100_000_000, 999999) // wrong chain id
	f.addUnspent(tx, 0, 100, 12, "1.0", []map[string]interface{}{opReturnVout(memo)})

	w, outbox, _ := testWatcher(t, f, 12)
	emitted, err := w.PollOnce(context.Background())
	if err != nil {
		t.Fatalf("PollOnce: %v", err)
	}
	if emitted != 0 || len(outbox.All()) != 0 {
		t.Fatalf("wrong chain id memo must be rejected, got emitted=%d outbox=%d", emitted, len(outbox.All()))
	}
}

func TestPollOnce_DustRejected(t *testing.T) {
	f := newFakeBtxd(t)
	f.setTip(112)
	tx := txid64("ff")
	memo := canonicalMemo(0x55, 5000, 94211) // below DustSat=10000
	f.addUnspent(tx, 0, 100, 12, "0.00005", []map[string]interface{}{opReturnVout(memo)})

	w, outbox, _ := testWatcher(t, f, 12)
	emitted, err := w.PollOnce(context.Background())
	if err != nil {
		t.Fatalf("PollOnce: %v", err)
	}
	if emitted != 0 || len(outbox.All()) != 0 {
		t.Fatalf("dust deposit must be rejected, got emitted=%d outbox=%d", emitted, len(outbox.All()))
	}
}

func TestPollOnce_ExactlyOnceAcrossRepeatedPolls(t *testing.T) {
	f := newFakeBtxd(t)
	f.setTip(112)
	tx := txid64("11")
	memo := canonicalMemo(0x66, 100_000_000, 94211)
	f.addUnspent(tx, 0, 100, 12, "1.0", []map[string]interface{}{opReturnVout(memo)})

	w, outbox, _ := testWatcher(t, f, 12)
	for i := 0; i < 3; i++ {
		if _, err := w.PollOnce(context.Background()); err != nil {
			t.Fatalf("PollOnce iter %d: %v", i, err)
		}
	}
	if len(outbox.All()) != 1 {
		t.Fatalf("outbox has %d objects after 3 polls of the same UTXO, want exactly 1", len(outbox.All()))
	}
}
