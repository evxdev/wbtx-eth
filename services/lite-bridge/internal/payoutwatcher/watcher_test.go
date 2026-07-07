package payoutwatcher

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"

	"github.com/evx/eth-wbtx-lite-bridge/internal/btxrpc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/store"
)

func p2mrScript(root byte) []byte {
	s := make([]byte, 34)
	s[0] = 0x52
	s[1] = 0x20
	for i := 2; i < 34; i++ {
		s[i] = root
	}
	return s
}

type fakeBtxd struct {
	rawTx    map[string]interface{}
	header   map[string]interface{}
	notFound bool
}

func newFakeBtxdServer(t *testing.T, f *fakeBtxd) *httptest.Server {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Method string        `json:"method"`
			Params []interface{} `json:"params"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, "bad request", http.StatusBadRequest)
			return
		}
		var result interface{}
		switch req.Method {
		case "getrawtransaction":
			if f.notFound {
				resp := map[string]interface{}{"error": map[string]interface{}{"code": -5, "message": "No such mempool or blockchain transaction"}}
				_ = json.NewEncoder(w).Encode(resp)
				return
			}
			result = f.rawTx
		case "getblockheader":
			result = f.header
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
	t.Cleanup(srv.Close)
	return srv
}

func testStores(t *testing.T) (*store.RedeemJobStore, *store.ReleaseStore, *store.Outbox) {
	t.Helper()
	dir := t.TempDir()
	jobs, err := store.NewRedeemJobStore(filepath.Join(dir, "jobs.json"))
	if err != nil {
		t.Fatalf("NewRedeemJobStore: %v", err)
	}
	rel, err := store.NewReleaseStore(filepath.Join(dir, "released.json"))
	if err != nil {
		t.Fatalf("NewReleaseStore: %v", err)
	}
	outbox, err := store.NewOutbox(filepath.Join(dir, "outbox.json"))
	if err != nil {
		t.Fatalf("NewOutbox: %v", err)
	}
	return jobs, rel, outbox
}

func scriptHash(script []byte) string {
	h := sha256.Sum256(script)
	return "0x" + hex.EncodeToString(h[:])
}

func TestPollOnce_ConfirmedMatchingPayoutEmits(t *testing.T) {
	script := p2mrScript(0x11)
	job := store.RedeemJob{
		RedeemID:                1,
		AmountSat:               50_000_000,
		DestinationScriptPubKey: "0x" + hex.EncodeToString(script),
		DestinationHash:         scriptHash(script),
	}
	f := &fakeBtxd{
		rawTx: map[string]interface{}{
			"txid":          "deterministic-txid-abc",
			"confirmations": 12,
			"blockheight":   200,
			"blockhash":     "0xblockhash200",
			"vout": []map[string]interface{}{
				{"value": 0.5, "n": 0, "scriptPubKey": map[string]interface{}{"hex": hex.EncodeToString(script)}},
			},
		},
	}
	srv := newFakeBtxdServer(t, f)
	rpc := btxrpc.New(srv.URL, "", "")
	jobs, rel, outbox := testStores(t)
	if _, err := jobs.Put(job); err != nil {
		t.Fatalf("Put job: %v", err)
	}
	if err := rel.Finalize(store.ReleaseEntry{RedeemIDHex: fmt.Sprintf("%016x", job.RedeemID), BTXTxID: "deterministic-txid-abc"}); err != nil {
		t.Fatalf("Finalize: %v", err)
	}

	w := New(rpc, Config{MinConfirmations: 12}, jobs, rel, outbox, nil)
	emitted, err := w.PollOnce(context.Background())
	if err != nil {
		t.Fatalf("PollOnce: %v", err)
	}
	if emitted != 1 {
		t.Fatalf("emitted = %d, want 1", emitted)
	}
	all := outbox.All()
	if len(all) != 1 || all[0].RedeemID != 1 || all[0].Vout != 0 {
		t.Fatalf("outbox contents = %+v", all)
	}
}

func TestPollOnce_NotYetConfirmedDoesNotEmit(t *testing.T) {
	script := p2mrScript(0x22)
	job := store.RedeemJob{
		RedeemID:                2,
		AmountSat:               50_000_000,
		DestinationScriptPubKey: "0x" + hex.EncodeToString(script),
		DestinationHash:         scriptHash(script),
	}
	f := &fakeBtxd{
		rawTx: map[string]interface{}{
			"txid": "tx2", "confirmations": 2, "blockheight": 200, "blockhash": "0xh",
			"vout": []map[string]interface{}{
				{"value": 0.5, "n": 0, "scriptPubKey": map[string]interface{}{"hex": hex.EncodeToString(script)}},
			},
		},
	}
	srv := newFakeBtxdServer(t, f)
	rpc := btxrpc.New(srv.URL, "", "")
	jobs, rel, outbox := testStores(t)
	if _, err := jobs.Put(job); err != nil {
		t.Fatalf("Put job: %v", err)
	}
	if err := rel.Finalize(store.ReleaseEntry{RedeemIDHex: fmt.Sprintf("%016x", job.RedeemID), BTXTxID: "tx2"}); err != nil {
		t.Fatalf("Finalize: %v", err)
	}

	w := New(rpc, Config{MinConfirmations: 12}, jobs, rel, outbox, nil)
	emitted, err := w.PollOnce(context.Background())
	if err != nil {
		t.Fatalf("PollOnce: %v", err)
	}
	if emitted != 0 || len(outbox.All()) != 0 {
		t.Fatalf("must not emit before confirmation depth reached, got emitted=%d outbox=%d", emitted, len(outbox.All()))
	}
}

func TestPollOnce_MismatchedOutputNeverEmits(t *testing.T) {
	script := p2mrScript(0x33)
	wrongScript := p2mrScript(0x99)
	job := store.RedeemJob{
		RedeemID:                3,
		AmountSat:               50_000_000,
		DestinationScriptPubKey: "0x" + hex.EncodeToString(script),
		DestinationHash:         scriptHash(script),
	}
	f := &fakeBtxd{
		rawTx: map[string]interface{}{
			"txid": "tx3", "confirmations": 12, "blockheight": 200, "blockhash": "0xh",
			"vout": []map[string]interface{}{
				// pays the WRONG script -- must never be treated as this redeem's payout.
				{"value": 0.5, "n": 0, "scriptPubKey": map[string]interface{}{"hex": hex.EncodeToString(wrongScript)}},
			},
		},
	}
	srv := newFakeBtxdServer(t, f)
	rpc := btxrpc.New(srv.URL, "", "")
	jobs, rel, outbox := testStores(t)
	if _, err := jobs.Put(job); err != nil {
		t.Fatalf("Put job: %v", err)
	}
	if err := rel.Finalize(store.ReleaseEntry{RedeemIDHex: fmt.Sprintf("%016x", job.RedeemID), BTXTxID: "tx3"}); err != nil {
		t.Fatalf("Finalize: %v", err)
	}

	w := New(rpc, Config{MinConfirmations: 12}, jobs, rel, outbox, nil)
	emitted, err := w.PollOnce(context.Background())
	if err != nil {
		t.Fatalf("PollOnce: %v", err)
	}
	if emitted != 0 || len(outbox.All()) != 0 {
		t.Fatalf("must never emit for a mismatched output, got emitted=%d outbox=%d", emitted, len(outbox.All()))
	}
}

func TestPollOnce_NotYetReleasedIsSkipped(t *testing.T) {
	script := p2mrScript(0x44)
	job := store.RedeemJob{
		RedeemID:                4,
		AmountSat:               50_000_000,
		DestinationScriptPubKey: "0x" + hex.EncodeToString(script),
		DestinationHash:         scriptHash(script),
	}
	f := &fakeBtxd{notFound: true}
	srv := newFakeBtxdServer(t, f)
	rpc := btxrpc.New(srv.URL, "", "")
	jobs, rel, outbox := testStores(t)
	if _, err := jobs.Put(job); err != nil {
		t.Fatalf("Put job: %v", err)
	}
	// no Finalize -- job not yet released at all.

	w := New(rpc, Config{MinConfirmations: 12}, jobs, rel, outbox, nil)
	emitted, err := w.PollOnce(context.Background())
	if err != nil {
		t.Fatalf("PollOnce: %v", err)
	}
	if emitted != 0 {
		t.Fatalf("emitted = %d, want 0 for an unreleased job", emitted)
	}
}

func TestPollOnce_ExactlyOnceAcrossRepeatedPolls(t *testing.T) {
	script := p2mrScript(0x55)
	job := store.RedeemJob{
		RedeemID:                5,
		AmountSat:               50_000_000,
		DestinationScriptPubKey: "0x" + hex.EncodeToString(script),
		DestinationHash:         scriptHash(script),
	}
	f := &fakeBtxd{
		rawTx: map[string]interface{}{
			"txid": "tx5", "confirmations": 12, "blockheight": 200, "blockhash": "0xh5",
			"vout": []map[string]interface{}{
				{"value": 0.5, "n": 0, "scriptPubKey": map[string]interface{}{"hex": hex.EncodeToString(script)}},
			},
		},
	}
	srv := newFakeBtxdServer(t, f)
	rpc := btxrpc.New(srv.URL, "", "")
	jobs, rel, outbox := testStores(t)
	if _, err := jobs.Put(job); err != nil {
		t.Fatalf("Put job: %v", err)
	}
	if err := rel.Finalize(store.ReleaseEntry{RedeemIDHex: fmt.Sprintf("%016x", job.RedeemID), BTXTxID: "tx5"}); err != nil {
		t.Fatalf("Finalize: %v", err)
	}

	w := New(rpc, Config{MinConfirmations: 12}, jobs, rel, outbox, nil)
	for i := 0; i < 3; i++ {
		if _, err := w.PollOnce(context.Background()); err != nil {
			t.Fatalf("PollOnce iter %d: %v", i, err)
		}
	}
	if len(outbox.All()) != 1 {
		t.Fatalf("outbox has %d objects after 3 polls, want exactly 1", len(outbox.All()))
	}
}
