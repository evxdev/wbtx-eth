package aggregator

import (
	"encoding/json"
	"fmt"
	"net/http"
	"strconv"
	"strings"

	"github.com/evx/eth-wbtx-proof-producer/pkg/canonical"
)

// Handler returns the aggregator's HTTP API (LITE-STANDALONE-BRIDGE-SPEC.md
// §12.1/§12.2/§12.4, plus the pkg/feed.LiveFeed checkpoint-fetch contract
// this module's proof-producer B9 extension documents):
//
//	POST /v1/deposits                                  -- §12.1 ingestion
//	POST /v1/payouts                                   -- §12.2 ingestion
//	GET  /v1/proofs/deposit/{sourceChainId}/{txid}/{vout} -- §12.4 lookup
//	GET  /v1/proofs/payout/{redeemId}                     -- §12.4 lookup
//	GET  /v1/checkpoints/{height}                         -- full checkpoint (B9)
func Handler(a *Aggregator) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/v1/deposits", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		handleIngest(w, r, a, canonical.KindDeposit)
	})
	mux.HandleFunc("/v1/payouts", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		handleIngest(w, r, a, canonical.KindPayout)
	})
	mux.HandleFunc("/v1/proofs/deposit/", func(w http.ResponseWriter, r *http.Request) {
		parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/v1/proofs/deposit/"), "/")
		if len(parts) != 3 {
			http.Error(w, "expected /v1/proofs/deposit/{sourceChainId}/{txid}/{vout}", http.StatusBadRequest)
			return
		}
		sourceChainID, err1 := strconv.ParseUint(parts[0], 10, 64)
		vout, err2 := strconv.ParseUint(parts[2], 10, 32)
		if err1 != nil || err2 != nil {
			http.Error(w, "malformed sourceChainId/vout", http.StatusBadRequest)
			return
		}
		resp, ok, err := a.FindDepositProof(sourceChainID, parts[1], uint32(vout))
		writeProofResponse(w, resp, ok, err)
	})
	mux.HandleFunc("/v1/proofs/payout/", func(w http.ResponseWriter, r *http.Request) {
		idStr := strings.TrimPrefix(r.URL.Path, "/v1/proofs/payout/")
		redeemID, err := strconv.ParseUint(idStr, 10, 64)
		if err != nil {
			http.Error(w, "malformed redeemId", http.StatusBadRequest)
			return
		}
		resp, ok, err := a.FindPayoutProof(redeemID)
		writeProofResponse(w, resp, ok, err)
	})
	mux.HandleFunc("/v1/checkpoints/", func(w http.ResponseWriter, r *http.Request) {
		heightStr := strings.TrimPrefix(r.URL.Path, "/v1/checkpoints/")
		height, err := strconv.ParseUint(heightStr, 10, 64)
		if err != nil {
			http.Error(w, "malformed height", http.StatusBadRequest)
			return
		}
		rec, ok := a.Checkpoint(height)
		if !ok {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("content-type", "application/json")
		_ = json.NewEncoder(w).Encode(rec)
	})
	return mux
}

func handleIngest(w http.ResponseWriter, r *http.Request, a *Aggregator, wantKind canonical.Kind) {
	var obj canonical.Object
	if err := json.NewDecoder(r.Body).Decode(&obj); err != nil {
		http.Error(w, fmt.Sprintf("malformed body: %v", err), http.StatusBadRequest)
		return
	}
	if obj.Kind != wantKind {
		http.Error(w, fmt.Sprintf("expected kind=%q, got %q", wantKind, obj.Kind), http.StatusBadRequest)
		return
	}
	if _, err := a.Ingest(obj); err != nil {
		http.Error(w, fmt.Sprintf("ingest rejected: %v", err), http.StatusBadRequest)
		return
	}
	w.WriteHeader(http.StatusAccepted)
}

func writeProofResponse(w http.ResponseWriter, resp ProofResponse, ok bool, err error) {
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	if !ok {
		http.NotFound(w, nil)
		return
	}
	w.Header().Set("content-type", "application/json")
	_ = json.NewEncoder(w).Encode(resp)
}
