package feed

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"

	"github.com/evx/eth-wbtx-proof-producer/pkg/canonical"
	"github.com/evx/eth-wbtx-proof-producer/pkg/leaf"
	"github.com/evx/eth-wbtx-proof-producer/pkg/proof"
)

// fakeAggregator serves CheckpointRecord JSON at /v1/checkpoints/{height}
// from an in-memory map, 404ing for anything not yet published — exactly
// the contract AggregatorClient.FetchCheckpoint expects.
func fakeAggregator(t *testing.T, records map[uint64]CheckpointRecord) *httptest.Server {
	t.Helper()
	mux := http.NewServeMux()
	mux.HandleFunc("/v1/checkpoints/", func(w http.ResponseWriter, r *http.Request) {
		var height uint64
		if _, err := fmt.Sscanf(r.URL.Path, "/v1/checkpoints/%d", &height); err != nil {
			http.Error(w, "bad height", http.StatusBadRequest)
			return
		}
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

func depositObj(height uint64, txidTag string, recipient string, amountSat uint64) canonical.Object {
	tag := strings.TrimPrefix(txidTag, "0x")
	return canonical.Object{
		Kind:          canonical.KindDeposit,
		BlockHeight:   height,
		BlockHash:     fmt.Sprintf("0x%064x", height),
		Txid:          "0x" + tag + fmt.Sprintf("%0*d", 64-len(tag), 0),
		Vout:          0,
		AmountSat:     amountSat,
		SourceChainID: 1,
		Recipient:     recipient,
	}
}

func testDomain() proof.ProofDomain {
	return proof.ProofDomain{
		BtxChainID:         1,
		DestinationChainID: 31337,
		BridgeID:           7,
		BridgeAddress:      [20]byte{0xB1},
		TokenAddress:       [20]byte{0x70},
		VerifierAddress:    [20]byte{0xEE},
		ProofMode:          leaf.Keccak256([]byte("EVX_LC_V1")),
	}
}

func TestAdvance_NotYetPublished(t *testing.T) {
	srv := fakeAggregator(t, map[uint64]CheckpointRecord{})
	f := NewLiveFeed(NewAggregatorClient(srv.URL), 1)
	advanced, err := f.Advance(context.Background())
	if err != nil {
		t.Fatalf("Advance: %v", err)
	}
	if advanced {
		t.Fatalf("Advance: expected advanced=false for an unpublished checkpoint")
	}
	if _, ok := f.Current(); ok {
		t.Fatalf("Current: expected ok=false before any successful Advance")
	}
}

func TestAdvance_LoadsCheckpointAndFeedsObjects(t *testing.T) {
	obj := depositObj(100, "0xaa", "0x1111111111111111111111111111111111111111", 5_000_000_00)
	domain := testDomain()
	batch, err := proof.BuildBatch(1, []canonical.Object{obj}, domain)
	if err != nil {
		t.Fatalf("BuildBatch: %v", err)
	}
	rec := CheckpointRecord{
		CheckpointHeight: 1,
		Root:             fmt.Sprintf("0x%x", batch.Root),
		Objects:          []canonical.Object{obj},
	}
	srv := fakeAggregator(t, map[uint64]CheckpointRecord{1: rec})
	f := NewLiveFeed(NewAggregatorClient(srv.URL), 1)

	advanced, err := f.Advance(context.Background())
	if err != nil || !advanced {
		t.Fatalf("Advance: advanced=%v err=%v", advanced, err)
	}
	cur, ok := f.Current()
	if !ok || cur.CheckpointHeight != 1 {
		t.Fatalf("Current: got %+v ok=%v", cur, ok)
	}

	tip, err := f.Tip()
	if err != nil || tip != 100 {
		t.Fatalf("Tip: got %d err=%v", tip, err)
	}
	hash, err := f.BlockHashAt(100)
	if err != nil || hash != obj.BlockHash {
		t.Fatalf("BlockHashAt: got %q err=%v", hash, err)
	}
	got, ok, err := f.Next(0, "")
	if err != nil || !ok || got.Txid != obj.Txid {
		t.Fatalf("Next: got=%+v ok=%v err=%v", got, ok, err)
	}

	// Advance again before this checkpoint is exhausted just re-polls the
	// NEXT height (2), which is not published — advanced=false, current
	// checkpoint (1) is untouched.
	advanced, err = f.Advance(context.Background())
	if err != nil || advanced {
		t.Fatalf("Advance(next): advanced=%v err=%v", advanced, err)
	}
	if cur2, _ := f.Current(); cur2.CheckpointHeight != 1 {
		t.Fatalf("Current after failed advance: expected unchanged checkpoint 1, got %d", cur2.CheckpointHeight)
	}
}

func TestAdvance_ZeroObjectCheckpointIsRejected(t *testing.T) {
	srv := fakeAggregator(t, map[uint64]CheckpointRecord{1: {CheckpointHeight: 1, Root: "0x00", Objects: nil}})
	f := NewLiveFeed(NewAggregatorClient(srv.URL), 1)
	_, err := f.Advance(context.Background())
	if err == nil {
		t.Fatalf("Advance: expected error for a zero-object checkpoint")
	}
}

// -- end-to-end: LiveFeed driving the UNMODIFIED pkg/proof.Engine against a
// fake RPC, across TWO sequential checkpoints, mirroring what the `daemon`
// subcommand's loop does. --

type fakeCall struct{ from, to string }

type fakeRPC struct {
	height   uint64
	receipts map[string]uint64
	calls    []fakeCall
	nextSeq  int
}

func newFakeRPC() *fakeRPC { return &fakeRPC{receipts: map[string]uint64{}} }

func (r *fakeRPC) BlockNumber(ctx context.Context) (uint64, error) { return r.height, nil }
func (r *fakeRPC) Call(ctx context.Context, to string, data []byte) ([]byte, error) {
	return nil, nil
}
func (r *fakeRPC) SendTransaction(ctx context.Context, from, to string, data []byte) (string, error) {
	r.nextSeq++
	txHash := fmt.Sprintf("0xtx%d", r.nextSeq)
	r.calls = append(r.calls, fakeCall{from: from, to: to})
	r.receipts[txHash] = 1 // auto-mine
	return txHash, nil
}
func (r *fakeRPC) TransactionReceipt(ctx context.Context, txHash string) (uint64, bool, error) {
	status, ok := r.receipts[txHash]
	return status, ok, nil
}

func drainCheckpoint(t *testing.T, engine *proof.Engine, feed *LiveFeed) {
	t.Helper()
	ctx := context.Background()
	for i := 0; i < 50; i++ {
		if _, err := engine.ProcessNext(ctx); err != nil {
			t.Fatalf("ProcessNext: %v", err)
		}
		state, err := engine.Cursor.Load()
		if err != nil {
			t.Fatalf("Cursor.Load: %v", err)
		}
		mined := func(h string) bool {
			rec, ok := state.Submissions[h]
			return ok && rec.Status == proof.StatusMined
		}
		if feed.Drained(mined) {
			return
		}
	}
	t.Fatalf("drainCheckpoint: did not drain within iteration budget")
}

func TestLiveFeed_DrivesEngineAcrossTwoCheckpoints(t *testing.T) {
	domain := testDomain()
	obj1 := depositObj(100, "0xaa", "0x1111111111111111111111111111111111111111", 100_000_000)
	obj2 := depositObj(200, "0xbb", "0x2222222222222222222222222222222222222222", 200_000_000)

	batch1, err := proof.BuildBatch(1, []canonical.Object{obj1}, domain)
	if err != nil {
		t.Fatalf("BuildBatch 1: %v", err)
	}
	batch2, err := proof.BuildBatch(2, []canonical.Object{obj2}, domain)
	if err != nil {
		t.Fatalf("BuildBatch 2: %v", err)
	}

	records := map[uint64]CheckpointRecord{
		1: {CheckpointHeight: 1, Root: fmt.Sprintf("0x%x", batch1.Root), Objects: []canonical.Object{obj1}},
		2: {CheckpointHeight: 2, Root: fmt.Sprintf("0x%x", batch2.Root), Objects: []canonical.Object{obj2}},
	}
	srv := fakeAggregator(t, records)

	liveFeed := NewLiveFeed(NewAggregatorClient(srv.URL), 1)
	rpc := newFakeRPC()
	cursorPath := filepath.Join(t.TempDir(), "cursor.json")
	cursor := proof.NewCursorStore(cursorPath)

	ctx := context.Background()

	// Checkpoint 1.
	advanced, err := liveFeed.Advance(ctx)
	if err != nil || !advanced {
		t.Fatalf("Advance(1): advanced=%v err=%v", advanced, err)
	}
	engine := &proof.Engine{
		Feed:             liveFeed,
		RPC:              rpc,
		Cursor:           cursor,
		Batch:            batch1,
		MinConfirmations: 0,
		From:             "0xFrom",
		Mint:             proof.TargetConfig{BridgeAddress: "0xBridge", ProofMode: domain.ProofMode, Expiry: 2000000000, DestinationChainID: domain.DestinationChainID},
		Redeem:           proof.TargetConfig{BridgeAddress: "0xBridge", ProofMode: domain.ProofMode, Expiry: 2000000000},
	}
	drainCheckpoint(t, engine, liveFeed)
	if len(rpc.calls) != 1 {
		t.Fatalf("expected 1 broadcast after checkpoint 1, got %d", len(rpc.calls))
	}

	// Checkpoint 2: Engine is rebuilt with the new Batch (as the daemon loop
	// does) but the SAME durable Cursor carries forward — this is the
	// property that makes cross-checkpoint idempotency work: the object
	// hash keyspace in CursorState.Submissions is checkpoint-agnostic.
	advanced, err = liveFeed.Advance(ctx)
	if err != nil || !advanced {
		t.Fatalf("Advance(2): advanced=%v err=%v", advanced, err)
	}
	engine2 := &proof.Engine{
		Feed:             liveFeed,
		RPC:              rpc,
		Cursor:           cursor,
		Batch:            batch2,
		MinConfirmations: 0,
		From:             "0xFrom",
		Mint:             engine.Mint,
		Redeem:           engine.Redeem,
	}
	drainCheckpoint(t, engine2, liveFeed)
	if len(rpc.calls) != 2 {
		t.Fatalf("expected 2 broadcasts total after checkpoint 2, got %d", len(rpc.calls))
	}

	// Re-draining checkpoint 2 (e.g. a daemon restart before advancing past
	// it) must NOT rebroadcast — the cursor's per-object submission record
	// already shows StatusMined.
	drainCheckpoint(t, engine2, liveFeed)
	if len(rpc.calls) != 2 {
		t.Fatalf("re-drain must not double-submit: expected 2 broadcasts, got %d", len(rpc.calls))
	}
}
