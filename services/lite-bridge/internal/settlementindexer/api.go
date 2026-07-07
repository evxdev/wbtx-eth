package settlementindexer

import (
	"encoding/json"
	"net/http"
	"strings"
)

// Handler serves settlement agreement status lookups:
//
//	GET /v1/settlement/agreements/{agreementId}
//	GET /v1/settlement/agreements                (list all, newest-scanned first is NOT guaranteed; sorted by id)
func Handler(st *Store) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/v1/settlement/agreements", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("content-type", "application/json")
		_ = json.NewEncoder(w).Encode(st.All())
	})
	mux.HandleFunc("/v1/settlement/agreements/", func(w http.ResponseWriter, r *http.Request) {
		id := strings.ToLower(strings.TrimPrefix(r.URL.Path, "/v1/settlement/agreements/"))
		if id == "" {
			http.Error(w, "missing agreementId", http.StatusBadRequest)
			return
		}
		a, ok := st.Get(id)
		if !ok {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("content-type", "application/json")
		_ = json.NewEncoder(w).Encode(a)
	})
	return mux
}
