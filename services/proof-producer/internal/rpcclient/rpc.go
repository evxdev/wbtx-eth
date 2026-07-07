// Package rpcclient is a minimal JSON-RPC client for the EVX_LC
// proof-producer, deliberately built on net/http + encoding/json (stdlib
// only) instead of go-ethereum: the module's write scope forbids adding any
// dependency beyond golang.org/x/crypto (see the package's go.mod).
//
// The producer never signs a raw Ethereum transaction itself — it always
// calls eth_sendTransaction with a `from` address the target node already
// controls (e.g. one of Anvil's default unlocked dev accounts in the
// simulator). That sidesteps needing secp256k1 signing + RLP encoding here,
// which this deliberately small module has no business reimplementing.
package rpcclient

import (
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"
)

// Client is the subset of Ethereum JSON-RPC the producer needs. It is an
// interface so producer_test.go can inject a fully in-memory fake (no live
// chain) per the Wave-C spec.
type Client interface {
	// BlockNumber returns the current Ethereum chain tip (used to read
	// e.g. the light client's latestHeight via Call, or for diagnostics).
	BlockNumber(ctx context.Context) (uint64, error)
	// Call performs an eth_call against the latest block (a view/pure
	// function invocation) and returns the raw ABI-encoded return data.
	Call(ctx context.Context, to string, data []byte) ([]byte, error)
	// SendTransaction submits an eth_sendTransaction from an
	// already-unlocked account and returns the resulting tx hash.
	SendTransaction(ctx context.Context, from, to string, data []byte) (txHash string, err error)
	// TransactionReceipt returns the receipt status (1 = success, 0 =
	// reverted) for txHash, and found=false if the tx has not mined yet.
	TransactionReceipt(ctx context.Context, txHash string) (status uint64, found bool, err error)
}

// HTTPClient is the live Client implementation, talking JSON-RPC over HTTP(S).
type HTTPClient struct {
	url        string
	httpClient *http.Client
	idSeq      int
}

// NewHTTPClient creates an HTTPClient against url (e.g.
// http://127.0.0.1:21645, the simulator's Anvil RPC).
func NewHTTPClient(url string) *HTTPClient {
	return &HTTPClient{url: url, httpClient: &http.Client{Timeout: 30 * time.Second}}
}

type rpcRequest struct {
	JSONRPC string        `json:"jsonrpc"`
	ID      int           `json:"id"`
	Method  string        `json:"method"`
	Params  []interface{} `json:"params"`
}

type rpcError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

type rpcResponse struct {
	Result json.RawMessage `json:"result"`
	Error  *rpcError       `json:"error"`
}

func (c *HTTPClient) call(ctx context.Context, method string, params []interface{}) (json.RawMessage, error) {
	c.idSeq++
	reqBody, err := json.Marshal(rpcRequest{JSONRPC: "2.0", ID: c.idSeq, Method: method, Params: params})
	if err != nil {
		return nil, fmt.Errorf("rpcclient: marshal request %s: %w", method, err)
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.url, bytes.NewReader(reqBody))
	if err != nil {
		return nil, fmt.Errorf("rpcclient: build request %s: %w", method, err)
	}
	req.Header.Set("content-type", "application/json")
	resp, err := c.httpClient.Do(req)
	if err != nil {
		return nil, fmt.Errorf("rpcclient: %s: %w", method, err)
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		return nil, fmt.Errorf("rpcclient: read response %s: %w", method, err)
	}
	var rr rpcResponse
	if err := json.Unmarshal(body, &rr); err != nil {
		return nil, fmt.Errorf("rpcclient: decode response %s: %w (body=%s)", method, err, body)
	}
	if rr.Error != nil {
		return nil, fmt.Errorf("rpcclient: %s: rpc error %d: %s", method, rr.Error.Code, rr.Error.Message)
	}
	return rr.Result, nil
}

// hexToBytes decodes a "0x"-prefixed (or bare) hex string, tolerating an odd
// digit count the way Ethereum RPC responses sometimes emit it.
func hexToBytes(s string) ([]byte, error) {
	s = strings.TrimPrefix(s, "0x")
	if len(s)%2 != 0 {
		s = "0" + s
	}
	return hex.DecodeString(s)
}

func hexToUint64(s string) (uint64, error) {
	s = strings.TrimPrefix(s, "0x")
	if s == "" {
		return 0, nil
	}
	return strconv.ParseUint(s, 16, 64)
}

func toHex(data []byte) string { return "0x" + hex.EncodeToString(data) }

// BlockNumber implements Client.
func (c *HTTPClient) BlockNumber(ctx context.Context) (uint64, error) {
	raw, err := c.call(ctx, "eth_blockNumber", nil)
	if err != nil {
		return 0, err
	}
	var s string
	if err := json.Unmarshal(raw, &s); err != nil {
		return 0, fmt.Errorf("rpcclient: eth_blockNumber: decode %q: %w", raw, err)
	}
	return hexToUint64(s)
}

// ChainID returns the EIP-155 chain id reported by the connected Ethereum RPC.
func (c *HTTPClient) ChainID(ctx context.Context) (uint64, error) {
	raw, err := c.call(ctx, "eth_chainId", nil)
	if err != nil {
		return 0, err
	}
	var s string
	if err := json.Unmarshal(raw, &s); err != nil {
		return 0, fmt.Errorf("rpcclient: eth_chainId: decode %q: %w", raw, err)
	}
	return hexToUint64(s)
}

// Call implements Client.
func (c *HTTPClient) Call(ctx context.Context, to string, data []byte) ([]byte, error) {
	raw, err := c.call(ctx, "eth_call", []interface{}{
		map[string]string{"to": to, "data": toHex(data)},
		"latest",
	})
	if err != nil {
		return nil, err
	}
	var s string
	if err := json.Unmarshal(raw, &s); err != nil {
		return nil, fmt.Errorf("rpcclient: eth_call: decode %q: %w", raw, err)
	}
	out, err := hexToBytes(s)
	if err != nil {
		return nil, fmt.Errorf("rpcclient: eth_call: decode return data %q: %w", s, err)
	}
	return out, nil
}

// SendTransaction implements Client.
func (c *HTTPClient) SendTransaction(ctx context.Context, from, to string, data []byte) (string, error) {
	raw, err := c.call(ctx, "eth_sendTransaction", []interface{}{
		map[string]string{"from": from, "to": to, "data": toHex(data)},
	})
	if err != nil {
		return "", err
	}
	var s string
	if err := json.Unmarshal(raw, &s); err != nil {
		return "", fmt.Errorf("rpcclient: eth_sendTransaction: decode %q: %w", raw, err)
	}
	return s, nil
}

// TransactionReceipt implements Client.
func (c *HTTPClient) TransactionReceipt(ctx context.Context, txHash string) (uint64, bool, error) {
	raw, err := c.call(ctx, "eth_getTransactionReceipt", []interface{}{txHash})
	if err != nil {
		return 0, false, err
	}
	if string(raw) == "null" {
		return 0, false, nil
	}
	var receipt struct {
		Status string `json:"status"`
	}
	if err := json.Unmarshal(raw, &receipt); err != nil {
		return 0, false, fmt.Errorf("rpcclient: eth_getTransactionReceipt: decode %q: %w", raw, err)
	}
	status, err := hexToUint64(receipt.Status)
	if err != nil {
		return 0, false, fmt.Errorf("rpcclient: eth_getTransactionReceipt: bad status %q: %w", receipt.Status, err)
	}
	return status, true, nil
}
