package btxrpc

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"testing"
)

// mockBtxd creates a test server returning canned JSON-RPC responses.
func mockBtxd(t *testing.T, handlers map[string]interface{}) *httptest.Server {
	t.Helper()
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req rpcRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, "bad request", http.StatusBadRequest)
			return
		}
		result, ok := handlers[req.Method]
		if !ok {
			resp := rpcResponse{
				Error: &rpcError{Code: -32601, Message: fmt.Sprintf("method not found: %s", req.Method)},
			}
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(resp)
			return
		}
		raw, _ := json.Marshal(result)
		resp := rpcResponse{Result: json.RawMessage(raw)}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(resp)
	}))
}

func TestGetBestBlockHash(t *testing.T) {
	const want = "000000000000000000024bead8df69990852c202daef0679e4be3e23fe2fd3d2"
	srv := mockBtxd(t, map[string]interface{}{"getbestblockhash": want})
	defer srv.Close()

	c := New(srv.URL, "", "")
	got, err := c.GetBestBlockHash(context.Background())
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if got != want {
		t.Errorf("got %q want %q", got, want)
	}
}

func TestGetBlockCount(t *testing.T) {
	const want = uint64(99999)
	srv := mockBtxd(t, map[string]interface{}{"getblockcount": want})
	defer srv.Close()

	c := New(srv.URL, "", "")
	got, err := c.GetBlockCount(context.Background())
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if got != want {
		t.Errorf("got %d want %d", got, want)
	}
}

func TestGetChainTip(t *testing.T) {
	const wantHash = "000000000000000000024bead8df69990852c202daef0679e4be3e23fe2fd3d2"
	const wantHeight = uint64(123456)
	const wantTime = int64(1700000042)

	srv := mockBtxd(t, map[string]interface{}{
		"getbestblockhash": wantHash,
		"getblockheader": BlockHeaderResult{
			Hash:      wantHash,
			Height:    wantHeight,
			Time:      wantTime,
			ChainWork: "0000000000000000000000000000000000000000deadbeef",
		},
	})
	defer srv.Close()

	c := New(srv.URL, "user", "pass")
	tip, err := c.GetChainTip(context.Background())
	if err != nil {
		t.Fatalf("GetChainTip error: %v", err)
	}
	if tip.Height != wantHeight {
		t.Errorf("Height=%d want %d", tip.Height, wantHeight)
	}
	if tip.Hash != wantHash {
		t.Errorf("Hash=%q want %q", tip.Hash, wantHash)
	}
	if tip.ChainWork == nil || tip.ChainWork.Sign() == 0 {
		t.Error("ChainWork should be non-zero")
	}
}

func TestScanTxOutSet(t *testing.T) {
	wantResult := ScanResult{
		Success: true,
		Height:  500,
		Unspents: []UnspentOutput{
			{TxID: "aaaa", Vout: 0, Amount: "1.0", Height: 490, Confirmations: 10},
			{TxID: "bbbb", Vout: 1, Amount: "0.5", Height: 495, Confirmations: 5},
		},
	}
	srv := mockBtxd(t, map[string]interface{}{"scantxoutset": wantResult})
	defer srv.Close()

	c := New(srv.URL, "", "")
	result, err := c.ScanTxOutSet(context.Background(), "addr(testaddr)")
	if err != nil {
		t.Fatalf("ScanTxOutSet error: %v", err)
	}
	if !result.Success {
		t.Error("expected Success=true")
	}
	if len(result.Unspents) != 2 {
		t.Errorf("Unspents count=%d want 2", len(result.Unspents))
	}
}

func TestScanTxOutSet_Failure(t *testing.T) {
	srv := mockBtxd(t, map[string]interface{}{
		"scantxoutset": ScanResult{Success: false},
	})
	defer srv.Close()

	c := New(srv.URL, "", "")
	_, err := c.ScanTxOutSet(context.Background(), "addr(x)")
	if err == nil {
		t.Error("expected error for success=false")
	}
}

func TestGetRawTransaction(t *testing.T) {
	want := RawTransaction{
		TxID:          "deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef",
		Confirmations: 7,
		Vout: []TxVout{
			{
				Value: 1.0,
				N:     0,
				ScriptPubKey: struct {
					ASM     string `json:"asm"`
					Hex     string `json:"hex"`
					Type    string `json:"type"`
					Address string `json:"address,omitempty"`
				}{
					Type:    "pubkeyhash",
					Address: "mvault1",
				},
			},
		},
	}
	srv := mockBtxd(t, map[string]interface{}{"getrawtransaction": want})
	defer srv.Close()

	c := New(srv.URL, "", "")
	tx, err := c.GetRawTransaction(context.Background(), want.TxID)
	if err != nil {
		t.Fatalf("GetRawTransaction error: %v", err)
	}
	if tx.TxID != want.TxID {
		t.Errorf("TxID=%q want %q", tx.TxID, want.TxID)
	}
	if tx.Confirmations != want.Confirmations {
		t.Errorf("Confirmations=%d want %d", tx.Confirmations, want.Confirmations)
	}
}

// opReturnVout wraps a raw memo payload in a nulldata OP_RETURN TxVout.
func opReturnVout(memo []byte) TxVout {
	return TxVout{
		ScriptPubKey: struct {
			ASM     string `json:"asm"`
			Hex     string `json:"hex"`
			Type    string `json:"type"`
			Address string `json:"address,omitempty"`
		}{
			Type: "nulldata",
			ASM:  "OP_RETURN " + fmt.Sprintf("%x", memo),
		},
	}
}

// canonicalMemo builds a 49-byte canonical EVX deposit memo:
// 0x01 || recipient(32, low-20 = addr) || amount(8 LE) || chainID(8 LE).
func canonicalMemo(amount, chainID uint64) []byte {
	memo := make([]byte, 49)
	memo[0] = 0x01
	for i := 0; i < 20; i++ {
		memo[13+i] = byte(i + 1)
	}
	binary.LittleEndian.PutUint64(memo[33:41], amount)
	binary.LittleEndian.PutUint64(memo[41:49], chainID)
	return memo
}

// TestParseDepositMemo verifies the live indexer parser decodes the CANONICAL
// 49-byte memo byte-identically to BTXDepositVerifier._parseMemo.
func TestParseDepositMemo(t *testing.T) {
	amount := uint64(50_000_000) // 0.5 wBTX
	chainID := uint64(94211)
	vouts := []TxVout{opReturnVout(canonicalMemo(amount, chainID))}

	memo, found, ok := ParseFirstDepositMemo(vouts)
	if !found || !ok {
		t.Fatalf("ParseFirstDepositMemo found=%t ok=%t, want true/true", found, ok)
	}
	if memo.ChainID != chainID {
		t.Errorf("ChainID=%d want %d", memo.ChainID, chainID)
	}

	recipient, sats := ParseDepositMemo(vouts)
	if recipient == "" {
		t.Fatal("expected non-empty recipient")
	}
	if recipient != "0x0102030405060708090a0b0c0d0e0f1011121314" {
		t.Errorf("recipient=%q", recipient)
	}
	if sats != amount {
		t.Errorf("sats=%d want %d", sats, amount)
	}
}

func TestParseDepositMemo_BindsToFirstOpReturn(t *testing.T) {
	amount := uint64(50_000_000)
	chainID := uint64(94211)
	vouts := []TxVout{
		opReturnVout([]byte("junk")),
		opReturnVout(canonicalMemo(amount, chainID)),
	}

	memo, found, ok := ParseFirstDepositMemo(vouts)
	if !found {
		t.Fatal("expected first OP_RETURN to be found")
	}
	if ok {
		t.Fatalf("first OP_RETURN junk must reject even with later valid memo, got %+v", memo)
	}

	recipient, sats := ParseDepositMemo(vouts)
	if recipient != "" || sats != 0 {
		t.Fatalf("compat wrapper scanned past first OP_RETURN, got recipient=%q sats=%d", recipient, sats)
	}
}

// TestParseDepositMemo_RejectsLegacy verifies the legacy 64-byte
// "EVX:"||recipient(20)||amount(8 BE)||session_id(32) memo is REJECTED — the
// on-chain verifier (MEMO_LEN=49, tag 0x01) would never accept it.
func TestParseDepositMemo_RejectsLegacy(t *testing.T) {
	legacy := make([]byte, 4+20+8+32) // 64 bytes
	copy(legacy[0:4], "EVX:")
	for i := 0; i < 20; i++ {
		legacy[4+i] = byte(i + 1)
	}
	amount := uint64(50_000_000)
	for i := 0; i < 8; i++ {
		legacy[24+i] = byte(amount >> (56 - uint(i)*8)) // big-endian
	}
	for i := 0; i < 32; i++ {
		legacy[32+i] = 0xAA
	}
	recipient, sats := ParseDepositMemo([]TxVout{opReturnVout(legacy)})
	if recipient != "" || sats != 0 {
		t.Errorf("legacy memo must be rejected, got recipient=%q sats=%d", recipient, sats)
	}
}

func TestParseDepositMemo_NoOpReturn(t *testing.T) {
	vouts := []TxVout{
		{
			ScriptPubKey: struct {
				ASM     string `json:"asm"`
				Hex     string `json:"hex"`
				Type    string `json:"type"`
				Address string `json:"address,omitempty"`
			}{
				Type: "pubkeyhash",
				ASM:  "OP_DUP OP_HASH160 aabb OP_EQUALVERIFY OP_CHECKSIG",
			},
		},
	}
	recipient, sats := ParseDepositMemo(vouts)
	if recipient != "" || sats != 0 {
		t.Errorf("expected empty result, got recipient=%q sats=%d", recipient, sats)
	}
}

func TestBTCToSatoshis(t *testing.T) {
	tests := []struct {
		btc  string
		sats uint64
	}{
		// Exact / trivial.
		{"1.0", 100_000_000},
		{"1", 100_000_000},
		{"0.5", 50_000_000},
		{"0.00000001", 1},
		{"21000000.0", 2_100_000_000_000_000},
		{"0", 0},
		// DEFECT E regression cases — these undercounted by 1 sat with the old
		// float64+big.Float path (0.29 → 28999999, 1.23456789 → 123456788).
		{"0.29", 29_000_000},
		{"1.23456789", 123_456_789},
		{"0.1", 10_000_000},
		{"0.07", 7_000_000},
		// Sub-satoshi precision → round-to-nearest.
		{"0.000000004", 0},           // rounds down
		{"0.000000005", 1},           // rounds up (half → up)
		{"0.000000006", 1},           // rounds up
		{"0.000000014", 1},           // rounds down
		{"0.000000015", 2},           // half → up
		{"1.234567894", 123_456_789}, // rounds down
		{"1.234567895", 123_456_790}, // half → up
		// Whitespace tolerated.
		{"  0.29  ", 29_000_000},
		// Malformed / out-of-range → 0 (never triggers a release).
		{"", 0},
		{"not-a-number", 0},
		{"0x1f", 0},
		{"-1.0", 0},
	}
	for _, tt := range tests {
		got := BTCToSatoshis(tt.btc)
		if got != tt.sats {
			t.Errorf("BTCToSatoshis(%q)=%d want %d", tt.btc, got, tt.sats)
		}
	}
}

func TestNetworkError(t *testing.T) {
	c := New("http://127.0.0.1:19993", "", "")
	_, err := c.GetBestBlockHash(context.Background())
	if err == nil {
		t.Error("expected error for unreachable endpoint")
	}
}

// X-3 (wBTX two-product reserve reconciliation): ValidateAddress is how
// reservereporter derives a scriptPubKey from the configured VaultAddress
// WITHOUT a wallet dependency.

func TestValidateAddress(t *testing.T) {
	srv := mockBtxd(t, map[string]interface{}{
		"validateaddress": map[string]interface{}{
			"isvalid":      true,
			"address":      "bcrt1qvault",
			"scriptPubKey": "51200102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20",
		},
	})
	defer srv.Close()

	c := New(srv.URL, "", "")
	info, err := c.ValidateAddress(context.Background(), "bcrt1qvault")
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if !info.IsValid || info.ScriptPubKey != "51200102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20" {
		t.Fatalf("unexpected result: %+v", info)
	}
}

// FAIL path: btxd reporting isvalid=false must surface as an error, never a
// silently-accepted empty/zero scriptPubKey.
func TestValidateAddress_RejectsInvalidAddress(t *testing.T) {
	srv := mockBtxd(t, map[string]interface{}{
		"validateaddress": map[string]interface{}{"isvalid": false, "address": "not-a-real-address"},
	})
	defer srv.Close()

	c := New(srv.URL, "", "")
	_, err := c.ValidateAddress(context.Background(), "not-a-real-address")
	if err == nil {
		t.Fatal("expected an error for an invalid address")
	}
	if !errors.Is(err, ErrInvalidAddress) {
		t.Fatalf("error = %v, want wrapping ErrInvalidAddress", err)
	}
}
