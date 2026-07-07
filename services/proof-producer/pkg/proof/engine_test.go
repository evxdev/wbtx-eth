package proof

import (
	"context"
	"encoding/hex"
	"fmt"
	"math/big"
	"path/filepath"
	"testing"

	"github.com/evx/eth-wbtx-proof-producer/pkg/canonical"
	"github.com/evx/eth-wbtx-proof-producer/pkg/leaf"
)

// -- fakes (no live chain, per the Wave-C spec) --

// fakeFeed is a mutable in-memory canonical.Feed: tests can change objects/
// hashes/tip between ProcessNext calls to simulate a reorg.
type fakeFeed struct {
	objects []canonical.Object
	hashes  map[uint64]string
	tip     uint64
}

func (f *fakeFeed) Tip() (uint64, error) { return f.tip, nil }

func (f *fakeFeed) BlockHashAt(h uint64) (string, error) {
	hash, ok := f.hashes[h]
	if !ok {
		return "", fmt.Errorf("fakeFeed: no hash at height %d", h)
	}
	return hash, nil
}

func (f *fakeFeed) Next(afterHeight uint64, afterObjectHash string) (canonical.Object, bool, error) {
	pastSameHeightCursor := afterObjectHash == ""
	for _, o := range f.objects {
		if o.BlockHeight > afterHeight {
			return o, true, nil
		}
		if o.BlockHeight == afterHeight && afterObjectHash != "" {
			if pastSameHeightCursor {
				return o, true, nil
			}
			if o.HashHex() == afterObjectHash {
				pastSameHeightCursor = true
			}
		}
	}
	return canonical.Object{}, false, nil
}

// fakeCall records one broadcast the engine made.
type fakeCall struct {
	from, to string
	data     []byte
}

// fakeRPC is a fully in-memory rpcclient.Client: SendTransaction assigns a
// deterministic tx hash and, unless preSet, immediately "mines" it with
// status 1 — tests that need to control mining timing set receipts directly
// instead.
type fakeRPC struct {
	height   uint64
	receipts map[string]uint64 // txHash -> status; absent == not yet mined
	calls    []fakeCall
	nextSeq  int
	sendErr  error
	autoMine bool
}

func newFakeRPC(autoMine bool) *fakeRPC {
	return &fakeRPC{receipts: map[string]uint64{}, autoMine: autoMine}
}

func (r *fakeRPC) BlockNumber(ctx context.Context) (uint64, error) { return r.height, nil }

func (r *fakeRPC) Call(ctx context.Context, to string, data []byte) ([]byte, error) { return nil, nil }

func (r *fakeRPC) SendTransaction(ctx context.Context, from, to string, data []byte) (string, error) {
	if r.sendErr != nil {
		return "", r.sendErr
	}
	r.nextSeq++
	txHash := fmt.Sprintf("0xtx%d", r.nextSeq)
	r.calls = append(r.calls, fakeCall{from: from, to: to, data: data})
	if r.autoMine {
		r.receipts[txHash] = 1
	}
	return txHash, nil
}

func (r *fakeRPC) TransactionReceipt(ctx context.Context, txHash string) (uint64, bool, error) {
	status, ok := r.receipts[txHash]
	return status, ok, nil
}

// -- shared test fixtures --

var proofModeEVXLC = leaf.Keccak256([]byte("EVX_LC_V1"))

func testMintConfig() TargetConfig {
	return TargetConfig{
		BridgeAddress:      "0xBridge",
		ProofMode:          proofModeEVXLC,
		Expiry:             1999999999,
		DestinationChainID: 31337,
	}
}

func testRedeemConfig() TargetConfig {
	return TargetConfig{BridgeAddress: "0xBridge", ProofMode: proofModeEVXLC, Expiry: 1999999999}
}

func newEngineForTest(t *testing.T, feed *fakeFeed, rpc *fakeRPC, batch Batch, minConf uint64) *Engine {
	t.Helper()
	cursorPath := filepath.Join(t.TempDir(), "cursor.json")
	return &Engine{
		Feed:             feed,
		RPC:              rpc,
		Cursor:           NewCursorStore(cursorPath),
		Batch:            batch,
		MinConfirmations: minConf,
		From:             "0xFrom",
		Mint:             testMintConfig(),
		Redeem:           testRedeemConfig(),
	}
}

// TestProcessNext_EndToEnd_Deposit exercises the full deliver-then-commit
// happy path for a deposit object: build proof -> broadcast -> "mine" ->
// cursor advances, and the emitted proof bytes decode to the expected tuple
// (MintParams, checkpointHeight, merkleProof).
func TestProcessNext_EndToEnd_Deposit(t *testing.T) {
	deposit := depositObject(t, 100, "0xblockA", 500000)
	batch, err := BuildBatch(5, []canonical.Object{deposit}, testProofDomain(t))
	if err != nil {
		t.Fatalf("BuildBatch: %v", err)
	}
	feed := &fakeFeed{objects: []canonical.Object{deposit}, hashes: map[uint64]string{100: "0xblockA"}, tip: 100}
	rpc := newFakeRPC(true)
	engine := newEngineForTest(t, feed, rpc, batch, 0)

	processed, err := engine.ProcessNext(context.Background())
	if err != nil {
		t.Fatalf("ProcessNext: %v", err)
	}
	if !processed {
		t.Fatal("expected ProcessNext to report processed=true")
	}

	state, err := engine.Cursor.Load()
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	if state.LastProcessedSourceHeight != 100 || state.LastProcessedSourceHash != "0xblockA" {
		t.Fatalf("cursor = %+v, want height=100 hash=0xblockA", state)
	}
	if len(rpc.calls) != 1 {
		t.Fatalf("expected exactly 1 broadcast, got %d", len(rpc.calls))
	}

	// The emitted calldata must decode to the exact MintParams +
	// checkpointHeight + merkleProof this test set up.
	wantTxid := hex32Bytes(t, repeatHexStr("11", 31)+"aa")
	wantTo := hex20Bytes(t, repeatHexStr("00", 19)+"34")
	wantProof, ok := batch.ProofFor(deposit)
	if !ok {
		t.Fatal("batch has no proof for deposit")
	}
	want := EncodeMintCalldata(MintParams{
		SourceChainID:      1001,
		SourceTxid:         wantTxid,
		SourceVout:         3,
		To:                 wantTo,
		AmountSat:          500000,
		Expiry:             1999999999,
		DestinationChainID: 31337,
		ProofMode:          proofModeEVXLC,
	}, 5, wantProof)
	if hex.EncodeToString(rpc.calls[0].data) != hex.EncodeToString(want) {
		t.Fatalf("broadcast calldata mismatch:\n got=%x\nwant=%x", rpc.calls[0].data, want)
	}
	if rpc.calls[0].to != "0xBridge" {
		t.Fatalf("broadcast to=%q, want 0xBridge", rpc.calls[0].to)
	}
}

// TestProcessNext_CrashAfterBroadcastBeforeCommit simulates a restart with a
// pending submission record whose tx is ALREADY mined on the (fake) chain:
// the engine must reattach (poll the existing tx hash) rather than
// broadcasting a second tx, and advance the cursor exactly once.
func TestProcessNext_CrashAfterBroadcastBeforeCommit(t *testing.T) {
	deposit := depositObject(t, 100, "0xblockA", 500000)
	batch, err := BuildBatch(5, []canonical.Object{deposit}, testProofDomain(t))
	if err != nil {
		t.Fatalf("BuildBatch: %v", err)
	}
	feed := &fakeFeed{objects: []canonical.Object{deposit}, hashes: map[uint64]string{100: "0xblockA"}, tip: 100}
	rpc := newFakeRPC(false) // no auto-mine: receipts are set explicitly below
	engine := newEngineForTest(t, feed, rpc, batch, 0)

	// Simulate: a prior process instance broadcast tx "0xtxPreCrash" for this
	// deposit and recorded it pending, then crashed before observing the
	// receipt. By the time this instance starts, the tx has since mined.
	key := hex.EncodeToString(func() []byte { h := deposit.Hash(); return h[:] }())
	state, err := engine.Cursor.Load()
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	state.Submissions[key] = SubmissionRecord{EthTxHash: "0xtxPreCrash", Status: StatusPending}
	if err := engine.Cursor.Save(state); err != nil {
		t.Fatalf("Save: %v", err)
	}
	rpc.receipts["0xtxPreCrash"] = 1

	processed, err := engine.ProcessNext(context.Background())
	if err != nil {
		t.Fatalf("ProcessNext: %v", err)
	}
	if !processed {
		t.Fatal("expected processed=true (reattach + commit)")
	}
	if len(rpc.calls) != 0 {
		t.Fatalf("expected NO new broadcast (reattach only), got %d calls", len(rpc.calls))
	}

	final, err := engine.Cursor.Load()
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	if final.LastProcessedSourceHeight != 100 {
		t.Fatalf("cursor height = %d, want 100", final.LastProcessedSourceHeight)
	}
	if final.LastProcessedSourceObjectHash != key {
		t.Fatalf("cursor object hash = %q, want %q", final.LastProcessedSourceObjectHash, key)
	}
	if final.Submissions[key].Status != StatusMined || final.Submissions[key].EthTxHash != "0xtxPreCrash" {
		t.Fatalf("submission record = %+v, want mined/0xtxPreCrash", final.Submissions[key])
	}

	// A second call must not reprocess (no more objects past height 100) and
	// must not rebroadcast.
	processed2, err := engine.ProcessNext(context.Background())
	if err != nil {
		t.Fatalf("ProcessNext (2nd): %v", err)
	}
	if processed2 {
		t.Fatal("expected processed=false on the second call (nothing left to process)")
	}
	if len(rpc.calls) != 0 {
		t.Fatalf("expected still 0 broadcasts after the 2nd call, got %d", len(rpc.calls))
	}
}

func TestProcessNext_SameHeightObjectsAreNotSkipped(t *testing.T) {
	objA := depositObject(t, 100, "0xblockA", 500000)
	objB := canonical.Object{
		Kind:          canonical.KindDeposit,
		BlockHeight:   100,
		BlockHash:     "0xblockA",
		Txid:          "0x" + repeatHexStr("44", 31) + "dd",
		Vout:          4,
		AmountSat:     600000,
		SourceChainID: 1001,
		Recipient:     "0x" + repeatHexStr("00", 19) + "35",
	}
	objects := []canonical.Object{objA, objB}
	batch, err := BuildBatch(5, objects, testProofDomain(t))
	if err != nil {
		t.Fatalf("BuildBatch: %v", err)
	}
	feed := &fakeFeed{objects: objects, hashes: map[uint64]string{100: "0xblockA"}, tip: 100}
	rpc := newFakeRPC(true)
	engine := newEngineForTest(t, feed, rpc, batch, 0)

	processed, err := engine.ProcessNext(context.Background())
	if err != nil || !processed {
		t.Fatalf("first ProcessNext: processed=%v err=%v", processed, err)
	}
	processed, err = engine.ProcessNext(context.Background())
	if err != nil || !processed {
		t.Fatalf("second ProcessNext: processed=%v err=%v", processed, err)
	}
	if len(rpc.calls) != 2 {
		t.Fatalf("expected both same-height objects to broadcast, got %d calls", len(rpc.calls))
	}
	state, err := engine.Cursor.Load()
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	keyA := objA.HashHex()
	keyB := objB.HashHex()
	if state.Submissions[keyA].Status != StatusMined || state.Submissions[keyB].Status != StatusMined {
		t.Fatalf("same-height submissions not both mined: A=%+v B=%+v", state.Submissions[keyA], state.Submissions[keyB])
	}
}

func TestProcessNext_PendingWithoutTxHashFailsClosed(t *testing.T) {
	deposit := depositObject(t, 100, "0xblockA", 500000)
	batch, err := BuildBatch(5, []canonical.Object{deposit}, testProofDomain(t))
	if err != nil {
		t.Fatalf("BuildBatch: %v", err)
	}
	feed := &fakeFeed{objects: []canonical.Object{deposit}, hashes: map[uint64]string{100: "0xblockA"}, tip: 100}
	rpc := newFakeRPC(true)
	engine := newEngineForTest(t, feed, rpc, batch, 0)

	state, err := engine.Cursor.Load()
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	key := deposit.HashHex()
	state.Submissions[key] = SubmissionRecord{Status: StatusPending}
	if err := engine.Cursor.Save(state); err != nil {
		t.Fatalf("Save: %v", err)
	}

	processed, err := engine.ProcessNext(context.Background())
	if err == nil || processed {
		t.Fatalf("expected fail-closed ambiguous pending record, processed=%v err=%v", processed, err)
	}
	if len(rpc.calls) != 0 {
		t.Fatalf("expected no rebroadcast for ambiguous pending record, got %d", len(rpc.calls))
	}
}

// TestProcessNext_Reorg simulates a reorg: the object originally confirmed at
// height 100 is replaced by a different object at the same height (the feed
// now reports a different block hash there). The engine must detect the
// mismatch, rewind its cursor, and reprocess WITHOUT resubmitting the
// original (now-orphaned) tx.
func TestProcessNext_Reorg(t *testing.T) {
	objA := depositObject(t, 100, "0xblockA", 500000)
	objB := canonical.Object{
		Kind:          canonical.KindDeposit,
		BlockHeight:   100,
		BlockHash:     "0xblockB",
		Txid:          "0x" + repeatHexStr("44", 31) + "dd", // different txid: a distinct deposit replaced A
		Vout:          3,
		AmountSat:     500000,
		SourceChainID: 1001,
		Recipient:     "0x" + repeatHexStr("00", 19) + "34",
	}
	batch, err := BuildBatch(5, []canonical.Object{objA, objB}, testProofDomain(t))
	if err != nil {
		t.Fatalf("BuildBatch: %v", err)
	}
	feed := &fakeFeed{objects: []canonical.Object{objA}, hashes: map[uint64]string{100: "0xblockA"}, tip: 100}
	rpc := newFakeRPC(true)
	engine := newEngineForTest(t, feed, rpc, batch, 0)

	processed, err := engine.ProcessNext(context.Background())
	if err != nil || !processed {
		t.Fatalf("initial ProcessNext: processed=%v err=%v", processed, err)
	}
	if len(rpc.calls) != 1 {
		t.Fatalf("expected 1 broadcast before reorg, got %d", len(rpc.calls))
	}

	// Reorg: height 100 now resolves to objB with a different block hash.
	feed.hashes[100] = "0xblockB"
	feed.objects = []canonical.Object{objB}

	processed, err = engine.ProcessNext(context.Background())
	if err != nil || !processed {
		t.Fatalf("post-reorg ProcessNext: processed=%v err=%v", processed, err)
	}

	state, err := engine.Cursor.Load()
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	if state.LastProcessedSourceHeight != 100 || state.LastProcessedSourceHash != "0xblockB" {
		t.Fatalf("cursor = %+v, want height=100 hash=0xblockB", state)
	}
	// Exactly 2 broadcasts total: one for A (pre-reorg), one for B
	// (post-reorg) — A is never resubmitted.
	if len(rpc.calls) != 2 {
		t.Fatalf("expected exactly 2 broadcasts total (A then B, no A resubmit), got %d", len(rpc.calls))
	}
	keyA := hex.EncodeToString(func() []byte { h := objA.Hash(); return h[:] }())
	keyB := hex.EncodeToString(func() []byte { h := objB.Hash(); return h[:] }())
	if state.Submissions[keyA].Status != StatusMined {
		t.Fatalf("objA submission = %+v, want mined (untouched by the reorg's rewind)", state.Submissions[keyA])
	}
	if state.Submissions[keyB].Status != StatusMined {
		t.Fatalf("objB submission = %+v, want mined", state.Submissions[keyB])
	}
}

// TestProcessNext_ImmatureBlock asserts an object below MinConfirmations is
// left unprocessed: no broadcast, no cursor advance, no error (it is simply
// not ready yet, so a future call — once the feed's tip advances — is
// expected to eventually succeed).
func TestProcessNext_ImmatureBlock(t *testing.T) {
	deposit := depositObject(t, 100, "0xblockA", 500000)
	batch, err := BuildBatch(5, []canonical.Object{deposit}, testProofDomain(t))
	if err != nil {
		t.Fatalf("BuildBatch: %v", err)
	}
	feed := &fakeFeed{objects: []canonical.Object{deposit}, hashes: map[uint64]string{100: "0xblockA"}, tip: 100}
	rpc := newFakeRPC(true)
	engine := newEngineForTest(t, feed, rpc, batch, 6) // needs 6 confirmations; tip-height == 0

	processed, err := engine.ProcessNext(context.Background())
	if err != nil {
		t.Fatalf("ProcessNext: %v", err)
	}
	if processed {
		t.Fatal("expected processed=false for an immature object")
	}
	if len(rpc.calls) != 0 {
		t.Fatalf("expected no broadcast for an immature object, got %d", len(rpc.calls))
	}
	state, err := engine.Cursor.Load()
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	if state.LastProcessedSourceHeight != 0 || len(state.Submissions) != 0 {
		t.Fatalf("cursor mutated for an immature object: %+v", state)
	}

	// Once the feed advances past MinConfirmations, the SAME object must now
	// process.
	feed.tip = 106
	processed, err = engine.ProcessNext(context.Background())
	if err != nil {
		t.Fatalf("ProcessNext after maturing: %v", err)
	}
	if !processed {
		t.Fatal("expected processed=true once the object matures")
	}
}

// TestProcessNext_MalformedSourceObject asserts a malformed object (here:
// zero amountSat, which canonical.Object.Validate rejects) fails closed: an
// error is returned, nothing is broadcast, and the cursor is not advanced.
func TestProcessNext_MalformedSourceObject(t *testing.T) {
	bad := depositObject(t, 100, "0xblockA", 0)
	good := depositObject(t, 100, "0xblockA", 500000) // only used to build a batch containing SOME leaf
	batch, err := BuildBatch(5, []canonical.Object{good}, testProofDomain(t))
	if err != nil {
		t.Fatalf("BuildBatch: %v", err)
	}
	feed := &fakeFeed{objects: []canonical.Object{bad}, hashes: map[uint64]string{100: "0xblockA"}, tip: 100}
	rpc := newFakeRPC(true)
	engine := newEngineForTest(t, feed, rpc, batch, 0)

	processed, err := engine.ProcessNext(context.Background())
	if err == nil {
		t.Fatal("expected an error for a malformed source object")
	}
	if processed {
		t.Fatal("expected processed=false for a malformed source object")
	}
	if len(rpc.calls) != 0 {
		t.Fatalf("expected no broadcast for a malformed source object, got %d", len(rpc.calls))
	}
	state, err := engine.Cursor.Load()
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	if state.LastProcessedSourceHeight != 0 || len(state.Submissions) != 0 {
		t.Fatalf("cursor mutated for a malformed source object: %+v", state)
	}
}

// -- R11-service: decimals (satoshi vs. wei) at the service boundary --

// TestSatToWei_NoOverflow_UintMax asserts the sat->wei conversion always uses
// big.Int arithmetic: uint64 max satoshis * 1e10 vastly exceeds 2^64 and MUST
// NOT be computed in a fixed-width Go integer type (which would silently
// wrap).
func TestSatToWei_NoOverflow_UintMax(t *testing.T) {
	const maxSat = ^uint64(0) // 18446744073709551615
	got := canonical.SatToWei(maxSat)
	want, ok := new(big.Int).SetString("184467440737095516150000000000", 10)
	if !ok {
		t.Fatal("bad literal")
	}
	if got.Cmp(want) != 0 {
		t.Fatalf("SatToWei(maxUint64) = %s, want %s", got, want)
	}
}

// TestValidate_RejectsMismatchedDecimalsHint asserts a source object whose
// declared AmountWbtxHint does NOT equal amountSat*1e10 is rejected — the
// service-boundary decimals guard against a source that already pre-scaled
// (or otherwise unit-confused) an amount.
func TestValidate_RejectsMismatchedDecimalsHint(t *testing.T) {
	obj := depositObject(t, 100, "0xblockA", 500000)
	obj.AmountWbtxHint = "500000" // WRONG: should be 500000 * 1e10
	if err := obj.Validate(); err == nil {
		t.Fatal("expected Validate to reject a mismatched amountWbtxHint")
	}

	obj.AmountWbtxHint = canonical.SatToWei(500000).String() // correct
	if err := obj.Validate(); err != nil {
		t.Fatalf("expected Validate to accept a correct amountWbtxHint, got %v", err)
	}
}

// TestProcessNext_RejectsMismatchedDecimalsHint exercises the same guard
// through the full engine path: an object with a wrong hint must fail closed
// (no broadcast, cursor not advanced) exactly like any other malformed
// object.
func TestProcessNext_RejectsMismatchedDecimalsHint(t *testing.T) {
	bad := depositObject(t, 100, "0xblockA", 500000)
	bad.AmountWbtxHint = "1" // wildly wrong
	batch, err := BuildBatch(5, []canonical.Object{depositObject(t, 100, "0xblockA", 500000)}, testProofDomain(t))
	if err != nil {
		t.Fatalf("BuildBatch: %v", err)
	}
	feed := &fakeFeed{objects: []canonical.Object{bad}, hashes: map[uint64]string{100: "0xblockA"}, tip: 100}
	rpc := newFakeRPC(true)
	engine := newEngineForTest(t, feed, rpc, batch, 0)

	processed, err := engine.ProcessNext(context.Background())
	if err == nil {
		t.Fatal("expected an error for a mismatched amountWbtxHint")
	}
	if processed || len(rpc.calls) != 0 {
		t.Fatalf("expected fail-closed (processed=false, no broadcast); got processed=%v calls=%d", processed, len(rpc.calls))
	}
}

// TestMintParams_AmountSatSemantics asserts the producer passes amountSat
// through to MintParams UNCHANGED (never pre-multiplied by SAT_SCALE) — the
// contract, not the producer, performs the sat->wei scaling
// (EthereumWBTXBridge._executeMint: amountWbtx = amountSat * SAT_SCALE).
func TestMintParams_AmountSatSemantics(t *testing.T) {
	deposit := depositObject(t, 100, "0xblockA", 500000)
	batch, err := BuildBatch(5, []canonical.Object{deposit}, testProofDomain(t))
	if err != nil {
		t.Fatalf("BuildBatch: %v", err)
	}
	engine := &Engine{Batch: batch, Mint: testMintConfig(), Redeem: testRedeemConfig()}
	_, data, err := engine.buildCalldata(deposit)
	if err != nil {
		t.Fatalf("buildCalldata: %v", err)
	}
	// MintParams.amountSat is head word index 4 (0-based) after the 4-byte
	// selector: selector(4) + 4 static words (sourceChainId, sourceTxid,
	// sourceVout, to) precede it.
	const amountSatWordOffset = 4 + 4*32
	word := data[amountSatWordOffset : amountSatWordOffset+32]
	var gotSat uint64
	for _, b := range word[24:32] {
		gotSat = gotSat<<8 | uint64(b)
	}
	if gotSat != 500000 {
		t.Fatalf("MintParams.amountSat in calldata = %d, want 500000 (raw satoshis, unscaled)", gotSat)
	}
	// And make sure it is emphatically NOT the wei-scaled value.
	if gotSat == 500000*10_000_000_000 {
		t.Fatal("MintParams.amountSat was pre-scaled to wei; the contract must do that multiply, not the producer")
	}
}
