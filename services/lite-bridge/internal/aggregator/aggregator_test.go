package aggregator

import (
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"path/filepath"
	"testing"

	"github.com/evx/eth-wbtx-lite-bridge/internal/store"
	"github.com/evx/eth-wbtx-proof-producer/pkg/canonical"
	"github.com/evx/eth-wbtx-proof-producer/pkg/leaf"
	"github.com/evx/eth-wbtx-proof-producer/pkg/proof"
)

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

func depositObj(height uint64, tag string) canonical.Object {
	return canonical.Object{
		Kind:          canonical.KindDeposit,
		BlockHeight:   height,
		BlockHash:     fmt.Sprintf("0x%064x", height),
		Txid:          "0x" + tag + fmt.Sprintf("%0*d", 64-len(tag), 0),
		Vout:          0,
		AmountSat:     100_000_000,
		SourceChainID: 1,
		Recipient:     "0x1111111111111111111111111111111111111111",
	}
}

// fakeSigner always approves and returns a deterministic fake signature.
type fakeSigner struct {
	addr    string
	approve bool
}

func (f *fakeSigner) Address() string { return f.addr }
func (f *fakeSigner) RequestSignature(ctx context.Context, req SignRequest) (bool, string, error) {
	if !f.approve {
		return false, "", nil
	}
	return true, "sig-from-" + f.addr, nil
}

func testAggregator(t *testing.T, threshold int, validators ...Signer) (*Aggregator, *store.Outbox) {
	t.Helper()
	dir := t.TempDir()
	pending, err := store.NewOutbox(filepath.Join(dir, "pending.json"))
	if err != nil {
		t.Fatalf("NewOutbox: %v", err)
	}
	checkpoints, err := NewCheckpointStore(filepath.Join(dir, "checkpoints.json"))
	if err != nil {
		t.Fatalf("NewCheckpointStore: %v", err)
	}
	a := New(Config{Domain: testDomain(), Threshold: threshold, Validators: validators}, pending, checkpoints, nil)
	return a, pending
}

func TestBuildAndSign_QuorumReached(t *testing.T) {
	a, pending := testAggregator(t, 2,
		&fakeSigner{addr: "v1", approve: true},
		&fakeSigner{addr: "v2", approve: true},
		&fakeSigner{addr: "v3", approve: false},
	)
	obj := depositObj(100, "aa")
	if _, err := a.Ingest(obj); err != nil {
		t.Fatalf("Ingest: %v", err)
	}
	rec, ok, err := a.BuildAndSignNextCheckpoint(context.Background())
	if err != nil {
		t.Fatalf("BuildAndSignNextCheckpoint: %v", err)
	}
	if !ok {
		t.Fatalf("expected quorum reached")
	}
	if rec.CheckpointHeight != 1 || len(rec.Objects) != 1 || len(rec.Signatures) != 2 {
		t.Fatalf("rec = %+v", rec)
	}
	if len(pending.All()) != 1 {
		t.Fatalf("pending objects are NOT removed from the outbox (only marked committed), got %d", len(pending.All()))
	}
}

func TestBuildAndSign_QuorumNotReached(t *testing.T) {
	a, _ := testAggregator(t, 3,
		&fakeSigner{addr: "v1", approve: true},
		&fakeSigner{addr: "v2", approve: false},
		&fakeSigner{addr: "v3", approve: false},
	)
	if _, err := a.Ingest(depositObj(100, "bb")); err != nil {
		t.Fatalf("Ingest: %v", err)
	}
	rec, ok, err := a.BuildAndSignNextCheckpoint(context.Background())
	if err != nil {
		t.Fatalf("BuildAndSignNextCheckpoint: %v", err)
	}
	if ok {
		t.Fatalf("expected quorum NOT reached, got rec=%+v", rec)
	}
	// The object must remain pending for a future attempt.
	if _, isOk, _ := a.FindDepositProof(1, depositObj(100, "bb").Txid, 0); isOk {
		t.Fatalf("an unpublished checkpoint must not produce a findable proof")
	}
}

func TestBuildAndSign_NoObjectsIsNotError(t *testing.T) {
	a, _ := testAggregator(t, 1, &fakeSigner{addr: "v1", approve: true})
	_, ok, err := a.BuildAndSignNextCheckpoint(context.Background())
	if err != nil {
		t.Fatalf("BuildAndSignNextCheckpoint: %v", err)
	}
	if ok {
		t.Fatalf("expected ok=false with zero pending objects")
	}
}

// TestRootParity_MatchesPkgProofDirectly proves the aggregator's published
// root is BYTE-IDENTICAL to what an independent pkg/proof.BuildBatch call
// over the same objects+domain produces — the B-1/P0-12 requirement that
// the root is never computed any other way.
func TestRootParity_MatchesPkgProofDirectly(t *testing.T) {
	domain := testDomain()
	a, _ := testAggregator(t, 1, &fakeSigner{addr: "v1", approve: true})
	obj := depositObj(100, "cc")
	if _, err := a.Ingest(obj); err != nil {
		t.Fatalf("Ingest: %v", err)
	}
	rec, ok, err := a.BuildAndSignNextCheckpoint(context.Background())
	if err != nil || !ok {
		t.Fatalf("BuildAndSignNextCheckpoint: ok=%v err=%v", ok, err)
	}
	independentBatch, err := proof.BuildBatch(1, []canonical.Object{obj}, domain)
	if err != nil {
		t.Fatalf("independent BuildBatch: %v", err)
	}
	wantRoot := "0x" + hex.EncodeToString(independentBatch.Root[:])
	if rec.Root != wantRoot {
		t.Fatalf("aggregator root = %s, want %s (independently computed)", rec.Root, wantRoot)
	}
}

func TestFindDepositProof_VerifiesAgainstRoot(t *testing.T) {
	a, _ := testAggregator(t, 1, &fakeSigner{addr: "v1", approve: true})
	obj := depositObj(100, "dd")
	if _, err := a.Ingest(obj); err != nil {
		t.Fatalf("Ingest: %v", err)
	}
	if _, ok, err := a.BuildAndSignNextCheckpoint(context.Background()); err != nil || !ok {
		t.Fatalf("BuildAndSignNextCheckpoint: ok=%v err=%v", ok, err)
	}
	resp, ok, err := a.FindDepositProof(obj.SourceChainID, obj.Txid, obj.Vout)
	if err != nil || !ok {
		t.Fatalf("FindDepositProof: ok=%v err=%v", ok, err)
	}
	leafBytes, _ := hex.DecodeString(resp.Leaf[2:])
	rootBytes, _ := hex.DecodeString(resp.Root[2:])
	var leafArr, rootArr [32]byte
	copy(leafArr[:], leafBytes)
	copy(rootArr[:], rootBytes)
	proofArr := make([][32]byte, len(resp.Proof))
	for i, p := range resp.Proof {
		b, _ := hex.DecodeString(p[2:])
		copy(proofArr[i][:], b)
	}
	if !leaf.VerifyProof(proofArr, rootArr, leafArr) {
		t.Fatalf("returned Merkle proof does not verify against returned root")
	}
}

// -- HTTP API tests --

func TestHandler_IngestAndProofLookup(t *testing.T) {
	a, _ := testAggregator(t, 1, &fakeSigner{addr: "v1", approve: true})
	srv := httptest.NewServer(Handler(a))
	defer srv.Close()

	obj := depositObj(100, "ee")
	body, _ := json.Marshal(obj)
	resp, err := http.Post(srv.URL+"/v1/deposits", "application/json", bytes.NewReader(body))
	if err != nil {
		t.Fatalf("POST /v1/deposits: %v", err)
	}
	if resp.StatusCode != http.StatusAccepted {
		t.Fatalf("POST /v1/deposits status = %d", resp.StatusCode)
	}

	if _, ok, err := a.BuildAndSignNextCheckpoint(context.Background()); err != nil || !ok {
		t.Fatalf("BuildAndSignNextCheckpoint: ok=%v err=%v", ok, err)
	}

	lookupURL := fmt.Sprintf("%s/v1/proofs/deposit/%d/%s/%d", srv.URL, obj.SourceChainID, url.PathEscape(obj.Txid), obj.Vout)
	resp2, err := http.Get(lookupURL)
	if err != nil {
		t.Fatalf("GET proof: %v", err)
	}
	if resp2.StatusCode != http.StatusOK {
		t.Fatalf("GET proof status = %d", resp2.StatusCode)
	}
	var pr ProofResponse
	if err := json.NewDecoder(resp2.Body).Decode(&pr); err != nil {
		t.Fatalf("decode proof response: %v", err)
	}
	if pr.CheckpointHeight != 1 {
		t.Fatalf("pr.CheckpointHeight = %d, want 1", pr.CheckpointHeight)
	}
}

func TestHandler_CheckpointNotFoundYet(t *testing.T) {
	a, _ := testAggregator(t, 1, &fakeSigner{addr: "v1", approve: true})
	srv := httptest.NewServer(Handler(a))
	defer srv.Close()

	resp, err := http.Get(srv.URL + "/v1/checkpoints/1")
	if err != nil {
		t.Fatalf("GET: %v", err)
	}
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("status = %d, want 404 for an unpublished checkpoint", resp.StatusCode)
	}
}

func TestHandler_IngestWrongKindRejected(t *testing.T) {
	a, _ := testAggregator(t, 1, &fakeSigner{addr: "v1", approve: true})
	srv := httptest.NewServer(Handler(a))
	defer srv.Close()

	obj := depositObj(100, "ff") // Kind = deposit
	body, _ := json.Marshal(obj)
	resp, err := http.Post(srv.URL+"/v1/payouts", "application/json", bytes.NewReader(body))
	if err != nil {
		t.Fatalf("POST: %v", err)
	}
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("status = %d, want 400 for a deposit posted to /v1/payouts", resp.StatusCode)
	}
}
