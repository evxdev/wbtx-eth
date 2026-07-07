package reservereporter

import (
	"context"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"

	"github.com/evx/eth-wbtx-lite-bridge/internal/btxrpc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/ethrpc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/store"
	"github.com/evx/eth-wbtx-proof-producer/pkg/leaf"
)

// defaultVaultScriptHex is the fixed (fake) BTX P2MR-shaped scriptPubKey
// `fakeBtxdServer`'s validateaddress response derives for "bcrt1qvault" (every
// existing test's VaultAddress) unless a test overrides it.
const defaultVaultScriptHex = "51200102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20"

func fakeBtxdServer(t *testing.T, unspentBTC []string) *httptest.Server {
	t.Helper()
	return fakeBtxdServerWithScript(t, unspentBTC, defaultVaultScriptHex)
}

func fakeBtxdServerWithScript(t *testing.T, unspentBTC []string, vaultScriptHex string) *httptest.Server {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Method string        `json:"method"`
			Params []interface{} `json:"params"`
		}
		_ = json.NewDecoder(r.Body).Decode(&req)
		var result interface{}
		switch req.Method {
		case "scantxoutset":
			unspents := make([]map[string]interface{}, len(unspentBTC))
			for i, amt := range unspentBTC {
				unspents[i] = map[string]interface{}{"txid": fmt.Sprintf("tx%d", i), "vout": 0, "amount": json.Number(amt), "height": 100, "confirmations": 12}
			}
			result = map[string]interface{}{"success": true, "height": 100, "unspents": unspents}
		case "validateaddress":
			result = map[string]interface{}{"isvalid": true, "address": req.Params[0], "scriptPubKey": vaultScriptHex}
		default:
			resp := map[string]interface{}{"error": map[string]interface{}{"code": -32601, "message": "not found"}}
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

// expectedCommitmentHex reproduces WBTXCustodyCensus's single-claim commitment
// formula over vaultScriptHex via the PRODUCTION DeriveVaultCommitment
// function (reused, not reimplemented) — the fake eth server's
// custodyCommitment() response for tests that want ReportOnce to succeed.
func expectedCommitmentHex(t *testing.T, vaultScriptHex string) string {
	t.Helper()
	scriptBytes, err := hex.DecodeString(vaultScriptHex)
	if err != nil {
		t.Fatalf("expectedCommitmentHex: bad hex: %v", err)
	}
	commitment := DeriveVaultCommitment(scriptBytes)
	return "0x" + hex.EncodeToString(commitment[:])
}

func word256(v uint64) string {
	w := make([]byte, 32)
	binary.BigEndian.PutUint64(w[24:], v)
	return "0x" + hex.EncodeToString(w)
}

func fakeEthServer(t *testing.T, totalSupplySat uint64, operationalBufferSat uint64, lastFinalizedRound, maxStaleness, lastUpdatedAt uint64) (*httptest.Server, *int) {
	t.Helper()
	// Default: the pin matches defaultVaultScriptHex's derived commitment, so
	// existing ReportOnce-succeeds tests keep working unchanged.
	return fakeEthServerWithCommitment(
		t, totalSupplySat, operationalBufferSat, lastFinalizedRound, maxStaleness, lastUpdatedAt,
		expectedCommitmentHex(t, defaultVaultScriptHex),
	)
}

func fakeEthServerWithCommitment(
	t *testing.T,
	totalSupplySat uint64,
	operationalBufferSat uint64,
	lastFinalizedRound, maxStaleness, lastUpdatedAt uint64,
	custodyCommitmentHex string,
) (*httptest.Server, *int) {
	t.Helper()
	sendCount := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Method string        `json:"method"`
			Params []interface{} `json:"params"`
		}
		_ = json.NewDecoder(r.Body).Decode(&req)
		var result interface{}
		switch req.Method {
		case "eth_call":
			data := req.Params[0].(map[string]interface{})["data"].(string)
			sel := data[:10]
			switch sel {
			case selHex("totalSupply()"):
				result = word256WeiFromSat(totalSupplySat)
			case selHex("operationalBufferWbtx()"):
				result = word256WeiFromSat(operationalBufferSat)
			case selHex("lastFinalizedRound()"):
				result = word256(lastFinalizedRound)
			case selHex("maxStaleness()"):
				result = word256(maxStaleness)
			case selHex("lastUpdatedAt()"):
				result = word256(lastUpdatedAt)
			case selHex("custodyCommitment()"):
				result = custodyCommitmentHex
			default:
				result = word256(0)
			}
		case "eth_sendTransaction":
			sendCount++
			result = fmt.Sprintf("0xtx%d", sendCount)
		default:
			resp := map[string]interface{}{"error": map[string]interface{}{"code": -32601, "message": "not found"}}
			_ = json.NewEncoder(w).Encode(resp)
			return
		}
		raw, _ := json.Marshal(result)
		resp := map[string]interface{}{"result": json.RawMessage(raw)}
		w.Header().Set("content-type", "application/json")
		_ = json.NewEncoder(w).Encode(resp)
	}))
	t.Cleanup(srv.Close)
	return srv, &sendCount
}

func word256WeiFromSat(sat uint64) string {
	wei := SatToWei(sat)
	b := wei.Bytes()
	w := make([]byte, 32)
	copy(w[32-len(b):], b)
	return "0x" + hex.EncodeToString(w)
}

// selHex computes the 4-byte selector hex for sig using the exact same
// pkg/leaf.Selector the production code path uses.
func selHex(sig string) string {
	sel := leaf.Selector(sig)
	return "0x" + hex.EncodeToString(sel[:])
}

func TestGatherAndReportOnce_NoDeficit(t *testing.T) {
	btxSrv := fakeBtxdServer(t, []string{"1.0"}) // 1 BTX = 1e8 sat reserve
	ethSrv, sendCount := fakeEthServer(t, 50_000_000, 0, 5, 3600, 1000)

	btxRPC := btxrpc.New(btxSrv.URL, "", "")
	ethRPC := ethrpc.NewHTTPClient(ethSrv.URL)
	dir := t.TempDir()
	jobs, _ := store.NewRedeemJobStore(filepath.Join(dir, "jobs.json"))
	rel, _ := store.NewReleaseStore(filepath.Join(dir, "released.json"))

	r := New(btxRPC, ethRPC, Config{VaultAddress: "bcrt1qvault", TokenAddress: "0xToken", ReserveGate: "0xGate", From: "0xFrom"}, jobs, rel, nil)
	backing, deficit, err := r.ReportOnce(context.Background())
	if err != nil {
		t.Fatalf("ReportOnce: %v", err)
	}
	if deficit {
		t.Fatalf("expected no deficit (1 BTX reserve >> 0.5 BTX supply)")
	}
	if backing.Cmp(SatToWei(100_000_000)) != 0 {
		t.Fatalf("backing = %s", backing)
	}
	if *sendCount != 1 {
		t.Fatalf("expected exactly one reportReserve submission, got %d", *sendCount)
	}
}

func TestGatherAndReportOnce_DeficitStillReportsHonestly(t *testing.T) {
	btxSrv := fakeBtxdServer(t, []string{"0.1"})                         // only 0.1 BTX reserve
	ethSrv, sendCount := fakeEthServer(t, 100_000_000, 0, 5, 3600, 1000) // 1 BTX outstanding supply
	btxRPC := btxrpc.New(btxSrv.URL, "", "")
	ethRPC := ethrpc.NewHTTPClient(ethSrv.URL)
	dir := t.TempDir()
	jobs, _ := store.NewRedeemJobStore(filepath.Join(dir, "jobs.json"))
	rel, _ := store.NewReleaseStore(filepath.Join(dir, "released.json"))

	r := New(btxRPC, ethRPC, Config{VaultAddress: "bcrt1qvault", TokenAddress: "0xToken", ReserveGate: "0xGate", From: "0xFrom"}, jobs, rel, nil)
	backing, deficit, err := r.ReportOnce(context.Background())
	if err != nil {
		t.Fatalf("ReportOnce: %v", err)
	}
	if !deficit {
		t.Fatalf("expected a deficit to be detected")
	}
	if backing.Cmp(SatToWei(10_000_000)) != 0 {
		t.Fatalf("reported figure must still be the HONEST reserve reading, got %s", backing)
	}
	if *sendCount != 1 {
		t.Fatalf("a deficit must still be reported (honest reporting, gate enforces health), sendCount=%d", *sendCount)
	}
}

// X-3 (wBTX two-product reserve reconciliation): ReportOnce must refuse --
// and never submit a transaction -- when the commitment derived from the
// configured VaultAddress does not match the on-chain QuorumReserveGate pin.

func TestReportOnce_RefusesOnCustodyCommitmentMismatch(t *testing.T) {
	btxSrv := fakeBtxdServer(t, []string{"1.0"})
	// Pin a DIFFERENT commitment than the one defaultVaultScriptHex derives to.
	wrongCommitment := "0x" + strings.Repeat("ab", 32)
	ethSrv, sendCount := fakeEthServerWithCommitment(t, 50_000_000, 0, 5, 3600, 1000, wrongCommitment)

	btxRPC := btxrpc.New(btxSrv.URL, "", "")
	ethRPC := ethrpc.NewHTTPClient(ethSrv.URL)
	dir := t.TempDir()
	jobs, _ := store.NewRedeemJobStore(filepath.Join(dir, "jobs.json"))
	rel, _ := store.NewReleaseStore(filepath.Join(dir, "released.json"))

	r := New(btxRPC, ethRPC, Config{VaultAddress: "bcrt1qvault", TokenAddress: "0xToken", ReserveGate: "0xGate", From: "0xFrom"}, jobs, rel, nil)
	_, _, err := r.ReportOnce(context.Background())
	if err == nil {
		t.Fatalf("ReportOnce: expected a custody-commitment mismatch error")
	}
	if !errors.Is(err, ErrCustodyCommitmentMismatch) {
		t.Fatalf("ReportOnce error = %v, want wrapping ErrCustodyCommitmentMismatch", err)
	}
	if *sendCount != 0 {
		t.Fatalf("a mismatched report must NEVER be submitted, sendCount=%d", *sendCount)
	}
}

func TestReportOnce_RefusesWhenGateCommitmentUnpinned(t *testing.T) {
	btxSrv := fakeBtxdServer(t, []string{"1.0"})
	// bytes32(0) -- QuorumReserveGate has never been pinned.
	ethSrv, sendCount := fakeEthServerWithCommitment(t, 50_000_000, 0, 5, 3600, 1000, "0x"+strings.Repeat("00", 32))

	btxRPC := btxrpc.New(btxSrv.URL, "", "")
	ethRPC := ethrpc.NewHTTPClient(ethSrv.URL)
	dir := t.TempDir()
	jobs, _ := store.NewRedeemJobStore(filepath.Join(dir, "jobs.json"))
	rel, _ := store.NewReleaseStore(filepath.Join(dir, "released.json"))

	r := New(btxRPC, ethRPC, Config{VaultAddress: "bcrt1qvault", TokenAddress: "0xToken", ReserveGate: "0xGate", From: "0xFrom"}, jobs, rel, nil)
	_, _, err := r.ReportOnce(context.Background())
	if !errors.Is(err, ErrCustodyCommitmentMismatch) {
		t.Fatalf("ReportOnce error = %v, want wrapping ErrCustodyCommitmentMismatch (unpinned gate)", err)
	}
	if *sendCount != 0 {
		t.Fatalf("no report may land against an unpinned gate, sendCount=%d", *sendCount)
	}
}

func TestGather_CountsUnsettledRedeemJobsAsPendingLiability(t *testing.T) {
	btxSrv := fakeBtxdServer(t, []string{"1.0"})
	ethSrv, _ := fakeEthServer(t, 0, 0, 1, 3600, 1000)
	btxRPC := btxrpc.New(btxSrv.URL, "", "")
	ethRPC := ethrpc.NewHTTPClient(ethSrv.URL)
	dir := t.TempDir()
	jobs, _ := store.NewRedeemJobStore(filepath.Join(dir, "jobs.json"))
	rel, _ := store.NewReleaseStore(filepath.Join(dir, "released.json"))
	if _, err := jobs.Put(store.RedeemJob{RedeemID: 1, AmountSat: 20_000_000}); err != nil {
		t.Fatalf("Put: %v", err)
	}

	r := New(btxRPC, ethRPC, Config{VaultAddress: "bcrt1qvault", TokenAddress: "0xToken", ReserveGate: "0xGate", From: "0xFrom"}, jobs, rel, nil)
	reading, err := r.Gather(context.Background())
	if err != nil {
		t.Fatalf("Gather: %v", err)
	}
	if reading.PendingRedeemSat != 20_000_000 {
		t.Fatalf("PendingRedeemSat = %d, want 20000000", reading.PendingRedeemSat)
	}

	// Once settled, it must drop out of pending.
	if err := rel.Finalize(store.ReleaseEntry{RedeemIDHex: fmt.Sprintf("%016x", uint64(1)), BTXTxID: "tx"}); err != nil {
		t.Fatalf("Finalize: %v", err)
	}
	reading2, err := r.Gather(context.Background())
	if err != nil {
		t.Fatalf("Gather 2: %v", err)
	}
	if reading2.PendingRedeemSat != 0 {
		t.Fatalf("PendingRedeemSat after settlement = %d, want 0", reading2.PendingRedeemSat)
	}
}
