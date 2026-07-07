package settlementapi

import (
	"encoding/hex"
	"encoding/json"
	"fmt"
	"math/big"
	"net/http"
	"strings"
)

// StatusLookup abstracts the settlement-indexer's read side (Get returns
// an arbitrary JSON-marshalable agreement record) -- kept as a small
// interface rather than a hard dependency on internal/settlementindexer's
// concrete Store type, so this package builds and tests independently of
// it (the two are wired together only in cmd/settlement-api).
type StatusLookup interface {
	Get(agreementID string) (record interface{}, ok bool)
}

// Config configures the settlement API.
type Config struct {
	ChainID            uint64
	SettlementContract string
	Allowlist          *Allowlist
	Status             StatusLookup // optional; nil disables the status endpoint
}

// buildTermsRequest is the POST /v1/settlement/terms request body.
type buildTermsRequest struct {
	Maker                 string `json:"maker"`
	WbtxRecipient         string `json:"wbtxRecipient"`
	Counterparty          string `json:"counterparty"`
	CounterAssetSymbol    string `json:"counterAssetSymbol"` // "ETH","USDC",... resolved via the Allowlist
	CounterAssetRecipient string `json:"counterAssetRecipient"`
	WbtxAmount            string `json:"wbtxAmount"`    // decimal string
	CounterAmount         string `json:"counterAmount"` // decimal string
	Expiry                uint64 `json:"expiry"`
	Salt                  uint64 `json:"salt"`
	MetadataHash          string `json:"metadataHash,omitempty"`
}

// eip712TypedData is the standard eth_signTypedData_v4 JSON shape a
// wallet/frontend can pass straight through to request the maker's
// signature for fillWithPermit.
type eip712TypedData struct {
	Types struct {
		EIP712Domain   []eip712Field `json:"EIP712Domain"`
		AgreementTerms []eip712Field `json:"AgreementTerms"`
	} `json:"types"`
	PrimaryType string                 `json:"primaryType"`
	Domain      map[string]interface{} `json:"domain"`
	Message     map[string]interface{} `json:"message"`
}

type eip712Field struct {
	Name string `json:"name"`
	Type string `json:"type"`
}

// buildTermsResponse is the POST /v1/settlement/terms response body.
type buildTermsResponse struct {
	AgreementID string          `json:"agreementId"`
	TypedData   eip712TypedData `json:"typedData"`
	Terms       buildTermsEcho  `json:"terms"`
}

type buildTermsEcho struct {
	Maker                 string `json:"maker"`
	WbtxRecipient         string `json:"wbtxRecipient"`
	Counterparty          string `json:"counterparty"`
	CounterAsset          string `json:"counterAsset"`
	CounterAssetRecipient string `json:"counterAssetRecipient"`
	WbtxAmount            string `json:"wbtxAmount"`
	CounterAmount         string `json:"counterAmount"`
	Expiry                uint64 `json:"expiry"`
	Salt                  uint64 `json:"salt"`
	MetadataHash          string `json:"metadataHash"`
}

// Handler serves:
//
//	POST /v1/settlement/terms   -- build unsigned terms + agreementId + EIP-712 typed data
func Handler(cfg Config) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/v1/settlement/terms", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		var req buildTermsRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, "malformed body: "+err.Error(), http.StatusBadRequest)
			return
		}

		counterAssetAddr, ok := cfg.Allowlist.ResolveSymbol(req.CounterAssetSymbol)
		if !ok {
			http.Error(w, fmt.Sprintf("counter asset symbol %q is not configured", req.CounterAssetSymbol), http.StatusBadRequest)
			return
		}
		if !cfg.Allowlist.IsAllowedAddress(counterAssetAddr) {
			http.Error(w, fmt.Sprintf("counter asset %q (%s) is not allowlisted", req.CounterAssetSymbol, counterAssetAddr), http.StatusBadRequest)
			return
		}

		wbtxAmount, ok := new(big.Int).SetString(req.WbtxAmount, 10)
		if !ok {
			http.Error(w, "wbtxAmount must be a base-10 integer string", http.StatusBadRequest)
			return
		}
		counterAmount, ok := new(big.Int).SetString(req.CounterAmount, 10)
		if !ok {
			http.Error(w, "counterAmount must be a base-10 integer string", http.StatusBadRequest)
			return
		}

		terms := AgreementTerms{
			Maker: req.Maker, WbtxRecipient: req.WbtxRecipient, Counterparty: req.Counterparty,
			CounterAsset: counterAssetAddr, CounterAssetRecipient: req.CounterAssetRecipient,
			WbtxAmount: wbtxAmount, CounterAmount: counterAmount,
			Expiry: req.Expiry, Salt: req.Salt, MetadataHash: req.MetadataHash,
		}

		agreementID, err := ComputeAgreementID(cfg.ChainID, cfg.SettlementContract, terms)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}

		typedData := BuildTypedData(cfg.ChainID, cfg.SettlementContract, terms)

		resp := buildTermsResponse{
			AgreementID: "0x" + hex.EncodeToString(agreementID[:]),
			TypedData:   typedData,
			Terms: buildTermsEcho{
				Maker: terms.Maker, WbtxRecipient: terms.WbtxRecipient, Counterparty: terms.Counterparty,
				CounterAsset: terms.CounterAsset, CounterAssetRecipient: terms.CounterAssetRecipient,
				WbtxAmount: terms.WbtxAmount.String(), CounterAmount: terms.CounterAmount.String(),
				Expiry: terms.Expiry, Salt: terms.Salt, MetadataHash: zeroIfEmpty(terms.MetadataHash),
			},
		}
		w.Header().Set("content-type", "application/json")
		_ = json.NewEncoder(w).Encode(resp)
	})
	if cfg.Status != nil {
		mux.HandleFunc("/v1/settlement/status/", func(w http.ResponseWriter, r *http.Request) {
			id := strings.ToLower(strings.TrimPrefix(r.URL.Path, "/v1/settlement/status/"))
			rec, ok := cfg.Status.Get(id)
			if !ok {
				http.NotFound(w, r)
				return
			}
			w.Header().Set("content-type", "application/json")
			_ = json.NewEncoder(w).Encode(rec)
		})
	}
	return mux
}

// BuildTypedData constructs the standard eth_signTypedData_v4 payload for
// an AgreementTerms value against WBTXSettlement's EIP-712 domain
// (name="WBTXSettlement", version="1"). A maker's wallet signs this
// directly to produce fillWithPermit's makerSignature.
func BuildTypedData(chainID uint64, settlementContract string, t AgreementTerms) eip712TypedData {
	var td eip712TypedData
	td.Types.EIP712Domain = []eip712Field{
		{"name", "string"}, {"version", "string"}, {"chainId", "uint256"}, {"verifyingContract", "address"},
	}
	td.Types.AgreementTerms = []eip712Field{
		{"maker", "address"}, {"wbtxRecipient", "address"}, {"counterparty", "address"},
		{"counterAsset", "address"}, {"counterAssetRecipient", "address"},
		{"wbtxAmount", "uint256"}, {"counterAmount", "uint256"},
		{"expiry", "uint64"}, {"salt", "uint64"}, {"metadataHash", "bytes32"},
	}
	td.PrimaryType = "AgreementTerms"
	td.Domain = map[string]interface{}{
		"name": "WBTXSettlement", "version": "1", "chainId": chainID, "verifyingContract": settlementContract,
	}
	td.Message = map[string]interface{}{
		"maker": t.Maker, "wbtxRecipient": t.WbtxRecipient, "counterparty": zeroIfEmpty(t.Counterparty),
		"counterAsset": zeroIfEmpty(t.CounterAsset), "counterAssetRecipient": t.CounterAssetRecipient,
		"wbtxAmount": t.WbtxAmount.String(), "counterAmount": t.CounterAmount.String(),
		"expiry": t.Expiry, "salt": t.Salt, "metadataHash": zeroBytes32IfEmpty(t.MetadataHash),
	}
	return td
}

func zeroIfEmpty(s string) string {
	if s == "" {
		return "0x0000000000000000000000000000000000000000"
	}
	return s
}

func zeroBytes32IfEmpty(s string) string {
	if s == "" {
		return "0x" + strings.Repeat("0", 64)
	}
	return s
}
