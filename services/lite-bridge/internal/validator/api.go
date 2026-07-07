package validator

import (
	"encoding/json"
	"net/http"

	"github.com/evx/eth-wbtx-proof-producer/pkg/canonical"
)

type signRequestBody struct {
	Checkpoint struct {
		CheckpointHeight uint64 `json:"checkpointHeight"`
		Root             string `json:"root"`
	} `json:"checkpoint"`
	Objects []canonical.Object `json:"objects"`
}

type signResponseBody struct {
	Validator string `json:"validator"`
	Approved  bool   `json:"approved"`
	Signature string `json:"signature,omitempty"`
	Reason    string `json:"reason,omitempty"`
}

// Handler serves LITE-STANDALONE-BRIDGE-SPEC.md §12.3's
// POST /v1/checkpoints/validate-and-sign.
func Handler(v *Validator) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/v1/checkpoints/validate-and-sign", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		var body signRequestBody
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			http.Error(w, "malformed body: "+err.Error(), http.StatusBadRequest)
			return
		}
		approved, sig, reason, err := v.ValidateAndSign(r.Context(), body.Checkpoint.CheckpointHeight, body.Checkpoint.Root, body.Objects)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		w.Header().Set("content-type", "application/json")
		_ = json.NewEncoder(w).Encode(signResponseBody{
			Validator: v.Address(), Approved: approved, Signature: sig, Reason: reason,
		})
	})
	return mux
}
