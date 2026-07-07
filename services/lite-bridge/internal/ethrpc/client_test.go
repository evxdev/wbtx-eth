package ethrpc

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
)

func mockEth(t *testing.T, handlers map[string]interface{}) *httptest.Server {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req rpcRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, "bad request", http.StatusBadRequest)
			return
		}
		result, ok := handlers[req.Method]
		if !ok {
			resp := rpcResponse{Error: &rpcErr{Code: -32601, Message: "method not found: " + req.Method}}
			w.Header().Set("content-type", "application/json")
			_ = json.NewEncoder(w).Encode(resp)
			return
		}
		raw, _ := json.Marshal(result)
		resp := rpcResponse{Result: json.RawMessage(raw)}
		w.Header().Set("content-type", "application/json")
		_ = json.NewEncoder(w).Encode(resp)
	}))
	t.Cleanup(srv.Close)
	return srv
}

func TestBlockNumberAndChainID(t *testing.T) {
	srv := mockEth(t, map[string]interface{}{
		"eth_blockNumber": "0x64",
		"eth_chainId":     "0x7a69",
	})
	c := NewHTTPClient(srv.URL)
	bn, err := c.BlockNumber(context.Background())
	if err != nil || bn != 100 {
		t.Fatalf("BlockNumber = %d, err=%v", bn, err)
	}
	cid, err := c.ChainID(context.Background())
	if err != nil || cid != 31337 {
		t.Fatalf("ChainID = %d, err=%v", cid, err)
	}
}

func TestGasPrice(t *testing.T) {
	srv := mockEth(t, map[string]interface{}{"eth_gasPrice": "0x3b9aca00"}) // 1 gwei
	c := NewHTTPClient(srv.URL)
	gp, err := c.GasPrice(context.Background())
	if err != nil {
		t.Fatalf("GasPrice: %v", err)
	}
	if gp.Uint64() != 1_000_000_000 {
		t.Fatalf("GasPrice = %s, want 1000000000", gp.String())
	}
}

func TestEstimateGas(t *testing.T) {
	srv := mockEth(t, map[string]interface{}{"eth_estimateGas": "0x5208"})
	c := NewHTTPClient(srv.URL)
	g, err := c.EstimateGas(context.Background(), "0xFrom", "0xTo", []byte{0x01, 0x02})
	if err != nil || g != 21000 {
		t.Fatalf("EstimateGas = %d, err=%v", g, err)
	}
}

func TestNonceAt(t *testing.T) {
	srv := mockEth(t, map[string]interface{}{"eth_getTransactionCount": "0x7"})
	c := NewHTTPClient(srv.URL)
	n, err := c.NonceAt(context.Background(), "0xAddr", true)
	if err != nil || n != 7 {
		t.Fatalf("NonceAt = %d, err=%v", n, err)
	}
}

func TestGetLogs(t *testing.T) {
	srv := mockEth(t, map[string]interface{}{
		"eth_getLogs": []map[string]interface{}{
			{
				"address":         "0xBridge",
				"topics":          []string{"0xtopic0", "0xtopic1"},
				"data":            "0xdeadbeef",
				"blockNumber":     "0x64",
				"blockHash":       "0xblockhash",
				"transactionHash": "0xtxhash",
				"logIndex":        "0x2",
				"removed":         false,
			},
		},
	})
	c := NewHTTPClient(srv.URL)
	logs, err := c.GetLogs(context.Background(), LogFilter{
		Address:   "0xBridge",
		Topics:    []string{"0xtopic0"},
		FromBlock: 90,
		ToBlock:   100,
	})
	if err != nil {
		t.Fatalf("GetLogs: %v", err)
	}
	if len(logs) != 1 {
		t.Fatalf("GetLogs: got %d logs, want 1", len(logs))
	}
	l := logs[0]
	if l.BlockNumber != 100 || l.LogIndex != 2 || l.TxHash != "0xtxhash" || len(l.Data) != 4 {
		t.Fatalf("GetLogs: decoded log = %+v", l)
	}
}

func TestTransactionReceipt_NotFound(t *testing.T) {
	srv := mockEth(t, map[string]interface{}{})
	c := NewHTTPClient(srv.URL)
	// eth_getTransactionReceipt is unregistered in the handler map, so the
	// server returns an RPC error, which TransactionReceipt must surface
	// rather than silently treating as "not found".
	_, _, err := c.TransactionReceipt(context.Background(), "0xtx")
	if err == nil {
		t.Fatalf("TransactionReceipt: expected an rpc error to propagate")
	}
}

func TestNetworkError(t *testing.T) {
	c := NewHTTPClient("http://127.0.0.1:19994")
	if _, err := c.BlockNumber(context.Background()); err == nil {
		t.Fatal("expected error for unreachable endpoint")
	}
}
