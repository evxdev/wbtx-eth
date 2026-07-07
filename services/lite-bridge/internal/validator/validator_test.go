package validator

import (
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	secp256k1 "github.com/decred/dcrd/dcrec/secp256k1/v4"
	"github.com/decred/dcrd/dcrec/secp256k1/v4/ecdsa"

	"github.com/evx/eth-wbtx-lite-bridge/internal/btxrpc"
	"github.com/evx/eth-wbtx-proof-producer/pkg/canonical"
	"github.com/evx/eth-wbtx-proof-producer/pkg/leaf"
	"github.com/evx/eth-wbtx-proof-producer/pkg/proof"
)

func testDomain() proof.ProofDomain {
	return proof.ProofDomain{
		BtxChainID:         1,
		DestinationChainID: 94211,
		BridgeID:           7,
		BridgeAddress:      [20]byte{0xB1},
		TokenAddress:       [20]byte{0x70},
		VerifierAddress:    [20]byte{0xEE},
		ProofMode:          leaf.Keccak256([]byte("EVX_LC_V1")),
	}
}

func canonicalMemo(recipient [20]byte, amount, chainID uint64) []byte {
	memo := make([]byte, 49)
	memo[0] = 0x01
	copy(memo[13:33], recipient[:])
	binary.LittleEndian.PutUint64(memo[33:41], amount)
	binary.LittleEndian.PutUint64(memo[41:49], chainID)
	return memo
}

type scriptPubKey struct {
	ASM  string `json:"asm"`
	Hex  string `json:"hex"`
	Type string `json:"type"`
}

func opReturnVout(memo []byte) map[string]interface{} {
	return map[string]interface{}{
		"value": 0, "n": 1,
		"scriptPubKey": scriptPubKey{Type: "nulldata", ASM: "OP_RETURN " + fmt.Sprintf("%x", memo)},
	}
}

// paymentVout is the ACTUAL BTX-value-bearing output (as opposed to the
// zero-value OP_RETURN memo output at index 0) a real deposit transaction
// carries. It has no scriptPubKey.hex set since verifyDeposit only reads
// TxVout.Value for a deposit (the destination address on this leg is not
// validated the way a payout's P2MR script is).
func paymentVout(amountBTC float64) map[string]interface{} {
	return map[string]interface{}{"value": amountBTC, "n": 0, "scriptPubKey": scriptPubKey{Type: "pubkeyhash"}}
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

func newFakeBtxd(t *testing.T, rawTxs map[string]map[string]interface{}) *btxrpc.Client {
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
			txid := req.Params[0].(string)
			tx, ok := rawTxs[txid]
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
	t.Cleanup(srv.Close)
	return btxrpc.New(srv.URL, "", "")
}

func testKey(t *testing.T) *secp256k1.PrivateKey {
	t.Helper()
	seed := make([]byte, 32)
	for i := range seed {
		seed[i] = byte(i + 1)
	}
	return secp256k1.PrivKeyFromBytes(seed)
}

func testValidator(t *testing.T, rpc *btxrpc.Client, minConf, payoutMinConf uint64) (*Validator, *secp256k1.PrivateKey) {
	t.Helper()
	priv := testKey(t)
	dir := t.TempDir()
	equiv, err := NewEquivocationStore(filepath.Join(dir, "equiv.json"))
	if err != nil {
		t.Fatalf("NewEquivocationStore: %v", err)
	}
	cfg := Config{
		Domain:                 testDomain(),
		EthereumChainID:        94211,
		LightClientAddress:     [20]byte{0x11, 0x11},
		ValidatorSetID:         1,
		MinConfirmations:       minConf,
		PayoutMinConfirmations: payoutMinConf,
	}
	v := New(rpc, cfg, equiv, priv, nil)
	return v, priv
}

func TestValidateAndSign_ValidDepositApproves(t *testing.T) {
	recipient := [20]byte{0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11}
	memo := canonicalMemo(recipient, 100_000_000, 94211)
	txid := "aa00000000000000000000000000000000000000000000000000000000000000"
	rawTxs := map[string]map[string]interface{}{
		txid: {"txid": txid, "confirmations": 12, "vout": []map[string]interface{}{opReturnVout(memo), paymentVout(1.0)}},
	}
	rpc := newFakeBtxd(t, rawTxs)
	v, _ := testValidator(t, rpc, 12, 12)

	obj := canonical.Object{
		Kind: canonical.KindDeposit, BlockHeight: 100, BlockHash: "0xh",
		Txid: "0x" + txid, Vout: 1, AmountSat: 100_000_000, SourceChainID: 1,
		Recipient: "0x" + hex.EncodeToString(recipient[:]),
	}
	batch, err := proof.BuildBatch(1, []canonical.Object{obj}, testDomain())
	if err != nil {
		t.Fatalf("BuildBatch: %v", err)
	}
	rootHex := "0x" + hex.EncodeToString(batch.Root[:])

	approved, sig, reason, err := v.ValidateAndSign(context.Background(), 1, rootHex, []canonical.Object{obj})
	if err != nil {
		t.Fatalf("ValidateAndSign: %v", err)
	}
	if !approved {
		t.Fatalf("expected approval, reason=%q", reason)
	}
	if sig == "" {
		t.Fatalf("expected a non-empty signature")
	}

	// The signature must actually recover to this validator's address.
	sigBytes, _ := hex.DecodeString(sig[2:])
	recVal := sigBytes[64]
	compact := make([]byte, 65)
	compact[0] = recVal
	copy(compact[1:33], sigBytes[0:32])
	copy(compact[33:65], sigBytes[32:64])
	digest := CheckpointDigest(94211, [20]byte{0x11, 0x11}, 1, 1, 1, batch.Root)
	pub, _, err := ecdsa.RecoverCompact(compact, digest[:])
	if err != nil {
		t.Fatalf("RecoverCompact: %v", err)
	}
	if AddressFromPubKey(pub) != v.Address() {
		t.Fatalf("recovered address does not match validator's own address")
	}
}

func TestValidateAndSign_RejectsUnknownLeafKind(t *testing.T) {
	rpc := newFakeBtxd(t, nil)
	v, _ := testValidator(t, rpc, 12, 12)
	bogus := canonical.Object{Kind: "ethereum_price_fact", BlockHeight: 1, BlockHash: "0xh", Txid: "0xaa", AmountSat: 1}
	approved, _, reason, err := v.ValidateAndSign(context.Background(), 1, "0xdead", []canonical.Object{bogus})
	if err != nil {
		t.Fatalf("ValidateAndSign: %v", err)
	}
	if approved {
		t.Fatalf("must reject a non-deposit/payout leaf kind")
	}
	if reason == "" {
		t.Fatalf("expected a rejection reason")
	}
}

func TestValidateAndSign_RejectsTamperedAmount(t *testing.T) {
	recipient := [20]byte{0x22}
	memo := canonicalMemo(recipient, 100_000_000, 94211)
	txid := "bb00000000000000000000000000000000000000000000000000000000000000"
	rawTxs := map[string]map[string]interface{}{
		txid: {"txid": txid, "confirmations": 12, "vout": []map[string]interface{}{opReturnVout(memo), paymentVout(1.0)}},
	}
	rpc := newFakeBtxd(t, rawTxs)
	v, _ := testValidator(t, rpc, 12, 12)

	// Claims DOUBLE the real memo amount -- a forged/tampered object.
	obj := canonical.Object{
		Kind: canonical.KindDeposit, BlockHeight: 100, BlockHash: "0xh",
		Txid: "0x" + txid, Vout: 1, AmountSat: 200_000_000, SourceChainID: 1,
		Recipient: "0x" + hex.EncodeToString(recipient[:]),
	}
	batch, err := proof.BuildBatch(1, []canonical.Object{obj}, testDomain())
	if err != nil {
		t.Fatalf("BuildBatch: %v", err)
	}
	rootHex := "0x" + hex.EncodeToString(batch.Root[:])

	approved, _, reason, err := v.ValidateAndSign(context.Background(), 1, rootHex, []canonical.Object{obj})
	if err != nil {
		t.Fatalf("ValidateAndSign: %v", err)
	}
	if approved {
		t.Fatalf("must reject a tampered amount object")
	}
	if reason == "" {
		t.Fatalf("expected a rejection reason")
	}
}

func TestValidateAndSign_RejectsRootMismatch(t *testing.T) {
	rpc := newFakeBtxd(t, nil)
	v, _ := testValidator(t, rpc, 12, 12)
	obj := canonical.Object{
		Kind: canonical.KindDeposit, BlockHeight: 100, BlockHash: "0xh",
		Txid: "0xaa00000000000000000000000000000000000000000000000000000000000000",
		Vout: 0, AmountSat: 1, SourceChainID: 1, Recipient: "0x1111111111111111111111111111111111111111",
	}
	approved, _, reason, err := v.ValidateAndSign(context.Background(), 1, "0xbadroot0000000000000000000000000000000000000000000000000000000000", []canonical.Object{obj})
	if err != nil {
		t.Fatalf("ValidateAndSign: %v", err)
	}
	if approved {
		t.Fatalf("must reject a claimed root that does not match the independently recomputed root")
	}
	if reason == "" {
		t.Fatalf("expected a rejection reason")
	}
}

func TestValidateAndSign_RefusesConflictingRootSameHeight(t *testing.T) {
	recipient := [20]byte{0x33}
	memo := canonicalMemo(recipient, 100_000_000, 94211)
	txid1 := "cc00000000000000000000000000000000000000000000000000000000000000"
	txid2 := "dd00000000000000000000000000000000000000000000000000000000000000"
	rawTxs := map[string]map[string]interface{}{
		txid1: {"txid": txid1, "confirmations": 12, "vout": []map[string]interface{}{opReturnVout(memo), paymentVout(1.0)}},
		txid2: {"txid": txid2, "confirmations": 12, "vout": []map[string]interface{}{opReturnVout(memo), paymentVout(1.0)}},
	}
	rpc := newFakeBtxd(t, rawTxs)
	v, _ := testValidator(t, rpc, 12, 12)

	obj1 := canonical.Object{
		Kind: canonical.KindDeposit, BlockHeight: 100, BlockHash: "0xh1",
		Txid: "0x" + txid1, Vout: 1, AmountSat: 100_000_000, SourceChainID: 1,
		Recipient: "0x" + hex.EncodeToString(recipient[:]),
	}
	obj2 := canonical.Object{
		Kind: canonical.KindDeposit, BlockHeight: 100, BlockHash: "0xh2",
		Txid: "0x" + txid2, Vout: 1, AmountSat: 100_000_000, SourceChainID: 1,
		Recipient: "0x" + hex.EncodeToString(recipient[:]),
	}
	batch1, _ := proof.BuildBatch(1, []canonical.Object{obj1}, testDomain())
	batch2, _ := proof.BuildBatch(1, []canonical.Object{obj2}, testDomain())
	root1 := "0x" + hex.EncodeToString(batch1.Root[:])
	root2 := "0x" + hex.EncodeToString(batch2.Root[:])
	if root1 == root2 {
		t.Fatalf("test fixture bug: expected two DIFFERENT roots for the same height")
	}

	approved1, _, _, err := v.ValidateAndSign(context.Background(), 1, root1, []canonical.Object{obj1})
	if err != nil || !approved1 {
		t.Fatalf("first sign at height=1 should succeed: approved=%v err=%v", approved1, err)
	}

	// A second, DIFFERENT root at the SAME height must be refused with an
	// error (not merely approved=false) -- this is the equivocation guard.
	_, _, _, err = v.ValidateAndSign(context.Background(), 1, root2, []canonical.Object{obj2})
	if err == nil {
		t.Fatalf("expected an error refusing to sign a conflicting root at the same height")
	}

	// Re-signing the SAME root at the SAME height must still succeed
	// (idempotent, deterministic signature).
	approved1Again, sigAgain, _, err := v.ValidateAndSign(context.Background(), 1, root1, []canonical.Object{obj1})
	if err != nil || !approved1Again || sigAgain == "" {
		t.Fatalf("re-signing the SAME root must succeed idempotently: approved=%v sig=%q err=%v", approved1Again, sigAgain, err)
	}
}

func TestEquivocationStore_RefusesToStartOnCorruption(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "equiv.json")
	if err := os.WriteFile(path, []byte("{ this is not valid json"), 0o640); err != nil {
		t.Fatalf("WriteFile: %v", err)
	}
	if _, err := NewEquivocationStore(path); err == nil {
		t.Fatalf("expected NewEquivocationStore to refuse to start on a corrupt store file")
	}
}

func TestPayoutVerification_RejectsMismatchedScript(t *testing.T) {
	script := p2mrScript(0xAA)
	wrongScript := p2mrScript(0xBB)
	txid := "ee00000000000000000000000000000000000000000000000000000000000000"
	rawTxs := map[string]map[string]interface{}{
		txid: {
			"txid": txid, "confirmations": 12,
			"vout": []map[string]interface{}{
				{"value": 0.5, "n": 0, "scriptPubKey": map[string]interface{}{"hex": hex.EncodeToString(wrongScript)}},
			},
		},
	}
	rpc := newFakeBtxd(t, rawTxs)
	v, _ := testValidator(t, rpc, 12, 12)

	h := sha256.Sum256(script)
	obj := canonical.Object{
		Kind: canonical.KindPayout, BlockHeight: 200, BlockHash: "0xh", Txid: "0x" + txid, Vout: 0,
		AmountSat: 50_000_000, RedeemID: 1,
		DestinationScriptPubKey: "0x" + hex.EncodeToString(script),
		DestinationHash:         "0x" + hex.EncodeToString(h[:]),
	}
	batch, err := proof.BuildBatch(1, []canonical.Object{obj}, testDomain())
	if err != nil {
		t.Fatalf("BuildBatch: %v", err)
	}
	rootHex := "0x" + hex.EncodeToString(batch.Root[:])
	approved, _, reason, err := v.ValidateAndSign(context.Background(), 1, rootHex, []canonical.Object{obj})
	if err != nil {
		t.Fatalf("ValidateAndSign: %v", err)
	}
	if approved {
		t.Fatalf("must reject when on-chain script does not match claimed destination")
	}
	if reason == "" {
		t.Fatalf("expected a rejection reason")
	}
}
