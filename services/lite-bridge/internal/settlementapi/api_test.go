package settlementapi

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"math/big"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestHandler_BuildTermsSuccess(t *testing.T) {
	cfg := Config{ChainID: 31337, SettlementContract: "0x6666666666666666666666666666666666666666", Allowlist: testAllowlist()}
	srv := httptest.NewServer(Handler(cfg))
	defer srv.Close()

	body, _ := json.Marshal(buildTermsRequest{
		Maker: "0x1111111111111111111111111111111111111111", WbtxRecipient: "0x1111111111111111111111111111111111111111",
		CounterAssetSymbol: "USDC", CounterAssetRecipient: "0x9999999999999999999999999999999999999999",
		WbtxAmount: "1000000000000000000", CounterAmount: "1000000", Expiry: 9999999999, Salt: 1,
	})
	resp, err := http.Post(srv.URL+"/v1/settlement/terms", "application/json", bytes.NewReader(body))
	if err != nil {
		t.Fatalf("POST: %v", err)
	}
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status = %d", resp.StatusCode)
	}
	var out buildTermsResponse
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		t.Fatalf("decode: %v", err)
	}
	if out.AgreementID == "" || len(out.AgreementID) != 66 {
		t.Fatalf("agreementId = %q", out.AgreementID)
	}
	if out.Terms.CounterAsset != "0x1111111111111111111111111111111111111111" {
		t.Fatalf("resolved counterAsset = %q, want USDC's address", out.Terms.CounterAsset)
	}

	// Cross-check: independently recompute the agreementId from the echoed
	// terms and confirm it matches what the handler returned.
	wbtxAmount, _ := new(big.Int).SetString(out.Terms.WbtxAmount, 10)
	counterAmount, _ := new(big.Int).SetString(out.Terms.CounterAmount, 10)
	independentID, err := ComputeAgreementID(cfg.ChainID, cfg.SettlementContract, AgreementTerms{
		Maker: out.Terms.Maker, WbtxRecipient: out.Terms.WbtxRecipient, Counterparty: out.Terms.Counterparty,
		CounterAsset: out.Terms.CounterAsset, CounterAssetRecipient: out.Terms.CounterAssetRecipient,
		WbtxAmount: wbtxAmount, CounterAmount: counterAmount, Expiry: out.Terms.Expiry, Salt: out.Terms.Salt,
	})
	if err != nil {
		t.Fatalf("independent ComputeAgreementID: %v", err)
	}
	wantHex := "0x" + hex.EncodeToString(independentID[:])
	if out.AgreementID != wantHex {
		t.Fatalf("handler agreementId %s does not match independently recomputed %s", out.AgreementID, wantHex)
	}
}

func TestHandler_RejectsUnallowlistedCounterAsset(t *testing.T) {
	cfg := Config{ChainID: 31337, SettlementContract: "0x6666666666666666666666666666666666666666", Allowlist: testAllowlist()}
	srv := httptest.NewServer(Handler(cfg))
	defer srv.Close()

	body, _ := json.Marshal(buildTermsRequest{
		Maker: "0x1111111111111111111111111111111111111111", WbtxRecipient: "0x1111111111111111111111111111111111111111",
		CounterAssetSymbol: "DOGE", CounterAssetRecipient: "0x9999999999999999999999999999999999999999",
		WbtxAmount: "1000000000000000000", CounterAmount: "1000000", Expiry: 9999999999, Salt: 1,
	})
	resp, err := http.Post(srv.URL+"/v1/settlement/terms", "application/json", bytes.NewReader(body))
	if err != nil {
		t.Fatalf("POST: %v", err)
	}
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("status = %d, want 400 for an unconfigured counter asset symbol", resp.StatusCode)
	}
}

type fakeStatusLookup struct{ found bool }

func (f fakeStatusLookup) Get(agreementID string) (interface{}, bool) {
	if !f.found {
		return nil, false
	}
	return map[string]string{"agreementId": agreementID, "status": "funded"}, true
}

func TestHandler_StatusEndpoint(t *testing.T) {
	cfg := Config{ChainID: 31337, SettlementContract: "0x6666666666666666666666666666666666666666", Allowlist: testAllowlist(), Status: fakeStatusLookup{found: true}}
	srv := httptest.NewServer(Handler(cfg))
	defer srv.Close()

	resp, err := http.Get(srv.URL + "/v1/settlement/status/0xabc")
	if err != nil {
		t.Fatalf("GET: %v", err)
	}
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status = %d", resp.StatusCode)
	}
}

func TestHandler_StatusEndpointDisabledWithoutLookup(t *testing.T) {
	cfg := Config{ChainID: 31337, SettlementContract: "0x6666666666666666666666666666666666666666", Allowlist: testAllowlist()}
	srv := httptest.NewServer(Handler(cfg))
	defer srv.Close()

	resp, err := http.Get(srv.URL + "/v1/settlement/status/0xabc")
	if err != nil {
		t.Fatalf("GET: %v", err)
	}
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("status = %d, want 404 (no mux route registered) when Status is nil", resp.StatusCode)
	}
}
