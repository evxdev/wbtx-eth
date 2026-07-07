package emitter

import (
	"context"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"

	"github.com/evx/eth-wbtx-lite-bridge/internal/ethrpc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/store"
	"github.com/evx/eth-wbtx-proof-producer/pkg/feed"
	"github.com/evx/eth-wbtx-proof-producer/pkg/leaf"
)

func TestEncodeSubmitCheckpointCalldata_Decodable(t *testing.T) {
	root := leaf.Keccak256([]byte("test-root"))
	sigs := [][]byte{{0x01, 0x02, 0x03}, {0xAA, 0xBB, 0xCC, 0xDD, 0xEE}}
	calldata := EncodeSubmitCheckpointCalldata(42, root, sigs)

	if len(calldata) < 4 {
		t.Fatalf("calldata too short: %d", len(calldata))
	}
	wantSelector := leaf.Selector("submitCheckpoint(uint64,bytes32,bytes[])")
	for i := 0; i < 4; i++ {
		if calldata[i] != wantSelector[i] {
			t.Fatalf("selector mismatch")
		}
	}
	body := calldata[4:]
	// word0: height (uint64, right-aligned)
	gotHeight := binary.BigEndian.Uint64(body[24:32])
	if gotHeight != 42 {
		t.Fatalf("height = %d, want 42", gotHeight)
	}
	// word1: commitmentRoot
	var gotRoot [32]byte
	copy(gotRoot[:], body[32:64])
	if gotRoot != root {
		t.Fatalf("root mismatch")
	}
	// word2: offset to sigs tail (should be 96)
	offset := binary.BigEndian.Uint64(body[64+24 : 96])
	if offset != 96 {
		t.Fatalf("sigs offset = %d, want 96", offset)
	}
	// sigs tail: length word
	tail := body[96:]
	n := binary.BigEndian.Uint64(tail[24:32])
	if n != uint64(len(sigs)) {
		t.Fatalf("sigs length = %d, want %d", n, len(sigs))
	}
	// element 0 offset is relative to the position right after the array's
	// own length word (i.e. relative to the start of the heads region).
	elem0Offset := binary.BigEndian.Uint64(tail[32+24 : 64])
	elem0Start := 32 + elem0Offset
	elem0Len := binary.BigEndian.Uint64(tail[elem0Start+24 : elem0Start+32])
	if elem0Len != uint64(len(sigs[0])) {
		t.Fatalf("elem0 length = %d, want %d", elem0Len, len(sigs[0]))
	}
	gotElem0 := tail[elem0Start+32 : elem0Start+32+elem0Len]
	if hex.EncodeToString(gotElem0) != hex.EncodeToString(sigs[0]) {
		t.Fatalf("elem0 = %x, want %x", gotElem0, sigs[0])
	}
}

// fakeLightClient is a scriptable fake EVXValidatorLightClient JSON-RPC
// endpoint: eth_call for latestHeight() returns a configurable height,
// eth_sendTransaction/eth_getTransactionReceipt simulate broadcast+mining.
type fakeEthNode struct {
	latestHeight    uint64
	mineImmediately bool
	receipts        map[string]uint64
	sendCount       int
	server          *httptest.Server
}

func newFakeEthNode(t *testing.T, latestHeight uint64, mineImmediately bool) *fakeEthNode {
	t.Helper()
	f := &fakeEthNode{latestHeight: latestHeight, mineImmediately: mineImmediately, receipts: map[string]uint64{}}
	f.server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Method string        `json:"method"`
			Params []interface{} `json:"params"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, "bad", http.StatusBadRequest)
			return
		}
		var result interface{}
		switch req.Method {
		case "eth_call":
			w32 := make([]byte, 32)
			binary.BigEndian.PutUint64(w32[24:], f.latestHeight)
			result = "0x" + hex.EncodeToString(w32)
		case "eth_sendTransaction":
			f.sendCount++
			txHash := fmt.Sprintf("0xtx%d", f.sendCount)
			if f.mineImmediately {
				f.receipts[txHash] = 1
			}
			result = txHash
		case "eth_getTransactionReceipt":
			txHash := req.Params[0].(string)
			status, ok := f.receipts[txHash]
			if !ok {
				result = nil
			} else {
				result = map[string]interface{}{"status": fmt.Sprintf("0x%x", status)}
			}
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

func fakeAggregatorServer(t *testing.T, records map[uint64]feed.CheckpointRecord) *httptest.Server {
	t.Helper()
	mux := http.NewServeMux()
	mux.HandleFunc("/v1/checkpoints/", func(w http.ResponseWriter, r *http.Request) {
		var height uint64
		fmt.Sscanf(r.URL.Path, "/v1/checkpoints/%d", &height)
		rec, ok := records[height]
		if !ok {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("content-type", "application/json")
		_ = json.NewEncoder(w).Encode(rec)
	})
	srv := httptest.NewServer(mux)
	t.Cleanup(srv.Close)
	return srv
}

func TestProcessNext_SubmitsAndConfirms(t *testing.T) {
	root := leaf.Keccak256([]byte("checkpoint-1"))
	records := map[uint64]feed.CheckpointRecord{
		1: {CheckpointHeight: 1, Root: "0x" + hex.EncodeToString(root[:]), Signatures: []feed.CheckpointSignature{{Validator: "0xV1", Signature: "0xaabb"}}},
	}
	aggSrv := fakeAggregatorServer(t, records)
	node := newFakeEthNode(t, 0, true)

	eth := ethrpc.NewHTTPClient(node.server.URL)
	aggClient := feed.NewAggregatorClient(aggSrv.URL)
	cursor := store.NewCursorStore(filepath.Join(t.TempDir(), "cursor.json"))
	e := New(eth, aggClient, Config{LightClientAddress: "0xLC", From: "0xFrom"}, cursor, nil)

	submitted, err := e.ProcessNext(context.Background())
	if err != nil {
		t.Fatalf("ProcessNext: %v", err)
	}
	if !submitted {
		t.Fatalf("expected submitted=true")
	}
	if node.sendCount != 1 {
		t.Fatalf("sendCount = %d, want 1", node.sendCount)
	}
	state, _ := cursor.Load()
	if state.LastHeight != 1 {
		t.Fatalf("cursor LastHeight = %d, want 1", state.LastHeight)
	}
}

// TestProcessNext_AlreadyConfirmedOnChainAdvancesCursor covers the general
// "stale relative to on-chain latestHeight" case (P2, Opus review): a
// fetched checkpoint whose height is already <= on-chain latestHeight can
// never be (re)submitted (submitCheckpoint's own StaleCheckpoint guard
// rejects it), so erroring forever would wedge the emitter. Instead this
// must be idempotent success: advance the cursor past this height (without
// ever calling SendTransaction) so the next call moves on to the following
// height.
func TestProcessNext_AlreadyConfirmedOnChainAdvancesCursor(t *testing.T) {
	root := leaf.Keccak256([]byte("checkpoint-1"))
	records := map[uint64]feed.CheckpointRecord{
		1: {CheckpointHeight: 1, Root: "0x" + hex.EncodeToString(root[:]), Signatures: []feed.CheckpointSignature{{Validator: "0xV1", Signature: "0xaabb"}}},
	}
	aggSrv := fakeAggregatorServer(t, records)
	// on-chain latestHeight is ALREADY 5 -- checkpoint 1 is stale.
	node := newFakeEthNode(t, 5, true)

	eth := ethrpc.NewHTTPClient(node.server.URL)
	aggClient := feed.NewAggregatorClient(aggSrv.URL)
	cursor := store.NewCursorStore(filepath.Join(t.TempDir(), "cursor.json"))
	e := New(eth, aggClient, Config{LightClientAddress: "0xLC", From: "0xFrom"}, cursor, nil)

	submitted, err := e.ProcessNext(context.Background())
	if err != nil {
		t.Fatalf("ProcessNext: unexpected error for an already-confirmed checkpoint: %v", err)
	}
	if !submitted {
		t.Fatalf("expected submitted=true when advancing past an already-confirmed checkpoint")
	}
	if node.sendCount != 0 {
		t.Fatalf("must never (re)broadcast an already-confirmed checkpoint, sendCount=%d", node.sendCount)
	}
	state, _ := cursor.Load()
	if state.LastHeight != 1 {
		t.Fatalf("cursor LastHeight = %d, want 1 (advanced past the already-confirmed checkpoint)", state.LastHeight)
	}
}

// TestProcessNext_RestartAfterMinedButCursorNotSavedAdvancesCursor is the
// literal P2 crash scenario: the submission mined on-chain (latestHeight
// already reflects it) but the process crashed before cursor.Save, so a
// fresh Emitter instance (empty in-memory pendingTx map, as after a
// restart) still has an unsaved/stale cursor. It must resume by advancing
// the cursor -- never erroring, never resubmitting.
func TestProcessNext_RestartAfterMinedButCursorNotSavedAdvancesCursor(t *testing.T) {
	root := leaf.Keccak256([]byte("checkpoint-1"))
	records := map[uint64]feed.CheckpointRecord{
		1: {CheckpointHeight: 1, Root: "0x" + hex.EncodeToString(root[:]), Signatures: []feed.CheckpointSignature{{Validator: "0xV1", Signature: "0xaabb"}}},
	}
	aggSrv := fakeAggregatorServer(t, records)
	// The submission for height 1 already mined (on-chain latestHeight==1)
	// but the cursor file on disk was never updated before the crash.
	node := newFakeEthNode(t, 1, true)

	eth := ethrpc.NewHTTPClient(node.server.URL)
	aggClient := feed.NewAggregatorClient(aggSrv.URL)
	cursorPath := filepath.Join(t.TempDir(), "cursor.json")
	cursor := store.NewCursorStore(cursorPath)

	// Simulate the restart: a brand-new Emitter (fresh in-memory
	// pendingTx map), same on-disk (unsaved-past-this-height) cursor.
	e := New(eth, aggClient, Config{LightClientAddress: "0xLC", From: "0xFrom"}, cursor, nil)

	submitted, err := e.ProcessNext(context.Background())
	if err != nil {
		t.Fatalf("ProcessNext (post-crash restart): unexpected error: %v", err)
	}
	if !submitted {
		t.Fatalf("expected submitted=true resuming an already-mined checkpoint")
	}
	if node.sendCount != 0 {
		t.Fatalf("must not re-submit a checkpoint that already mined before the crash, sendCount=%d", node.sendCount)
	}
	state, err := cursor.Load()
	if err != nil {
		t.Fatalf("cursor.Load: %v", err)
	}
	if state.LastHeight != 1 {
		t.Fatalf("cursor LastHeight = %d, want 1 (resumed/advanced without erroring)", state.LastHeight)
	}
}

func TestProcessNext_NoCheckpointYetIsNotError(t *testing.T) {
	aggSrv := fakeAggregatorServer(t, map[uint64]feed.CheckpointRecord{})
	node := newFakeEthNode(t, 0, true)
	eth := ethrpc.NewHTTPClient(node.server.URL)
	aggClient := feed.NewAggregatorClient(aggSrv.URL)
	cursor := store.NewCursorStore(filepath.Join(t.TempDir(), "cursor.json"))
	e := New(eth, aggClient, Config{LightClientAddress: "0xLC", From: "0xFrom"}, cursor, nil)

	submitted, err := e.ProcessNext(context.Background())
	if err != nil {
		t.Fatalf("ProcessNext: %v", err)
	}
	if submitted {
		t.Fatalf("expected submitted=false with no checkpoint published yet")
	}
}

func TestProcessNext_WaitsForConfirmationBeforeAdvancingCursor(t *testing.T) {
	root := leaf.Keccak256([]byte("checkpoint-1"))
	records := map[uint64]feed.CheckpointRecord{
		1: {CheckpointHeight: 1, Root: "0x" + hex.EncodeToString(root[:]), Signatures: []feed.CheckpointSignature{{Validator: "0xV1", Signature: "0xaabb"}}},
	}
	aggSrv := fakeAggregatorServer(t, records)
	node := newFakeEthNode(t, 0, false) // tx never mines in this test
	eth := ethrpc.NewHTTPClient(node.server.URL)
	aggClient := feed.NewAggregatorClient(aggSrv.URL)
	cursor := store.NewCursorStore(filepath.Join(t.TempDir(), "cursor.json"))
	e := New(eth, aggClient, Config{LightClientAddress: "0xLC", From: "0xFrom"}, cursor, nil)

	submitted, err := e.ProcessNext(context.Background())
	if err != nil {
		t.Fatalf("ProcessNext: %v", err)
	}
	if submitted {
		t.Fatalf("must not report submitted=true before the tx is confirmed")
	}
	state, _ := cursor.Load()
	if state.LastHeight != 0 {
		t.Fatalf("cursor must not advance before confirmation, got LastHeight=%d", state.LastHeight)
	}
	if node.sendCount != 1 {
		t.Fatalf("expected exactly one broadcast, got %d", node.sendCount)
	}

	// Re-polling while pending must NOT rebroadcast (reattach instead).
	if _, err := e.ProcessNext(context.Background()); err != nil {
		t.Fatalf("ProcessNext (still pending): %v", err)
	}
	if node.sendCount != 1 {
		t.Fatalf("re-polling a pending submission must not rebroadcast, sendCount=%d", node.sendCount)
	}
}
