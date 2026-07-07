// Package ethrpc is the lite bridge's Ethereum JSON-RPC client: B3
// (lite-redeem-watcher) needs eth_getLogs to watch RedeemRequested; B4/B8
// (lite-btx-releaser's Ethereum-facing bookkeeping, lite-checkpoint-emitter)
// need gas price + nonce management suitable for a public network, beyond
// what the dev-only eth_sendTransaction-from-an-unlocked-account flow
// services/proof-producer/internal/rpcclient uses.
//
// PORTED and EXTENDED (not cross-imported — proof-producer's rpcclient is
// an internal package, and this is a different module even with the
// go.mod replace directive) from
// services/proof-producer/internal/rpcclient/rpc.go:
// BlockNumber/Call/SendTransaction/TransactionReceipt are carried over
// verbatim (same minimal net/http + encoding/json JSON-RPC posture, no
// go-ethereum dependency), and this package adds GetLogs, GasPrice,
// EstimateGas, and NonceAt/PendingNonceAt.
package ethrpc

import (
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"math/big"
	"net/http"
	"strconv"
	"strings"
	"time"
)

// Client is the subset of Ethereum JSON-RPC the lite bridge daemons need.
// It is an interface so tests can inject a fully in-memory fake (no live
// chain).
type Client interface {
	BlockNumber(ctx context.Context) (uint64, error)
	ChainID(ctx context.Context) (uint64, error)
	Call(ctx context.Context, to string, data []byte) ([]byte, error)
	SendTransaction(ctx context.Context, from, to string, data []byte) (txHash string, err error)
	TransactionReceipt(ctx context.Context, txHash string) (status uint64, found bool, err error)
	GetLogs(ctx context.Context, filter LogFilter) ([]Log, error)
	GasPrice(ctx context.Context) (*big.Int, error)
	EstimateGas(ctx context.Context, from, to string, data []byte) (uint64, error)
	NonceAt(ctx context.Context, addr string, pending bool) (uint64, error)
}

// LogFilter is the eth_getLogs filter object (a strict subset: single
// address, arbitrary topics, an explicit block range — every lite-bridge
// watcher polls a bounded [fromBlock, toBlock] range rather than using a
// filter ID or subscription, so a restart never loses/duplicates a range).
type LogFilter struct {
	Address   string
	Topics    []string // topics[0] is the event signature hash; nil entries are wildcards
	FromBlock uint64
	ToBlock   uint64
}

// Log is one eth_getLogs result entry (the fields the redeem watcher needs:
// which block/tx/log index it came from, for confirmation-depth and
// exactly-once bookkeeping, plus the raw topics/data to decode
// RedeemRequested).
type Log struct {
	Address     string
	Topics      []string
	Data        []byte
	BlockNumber uint64
	BlockHash   string
	TxHash      string
	LogIndex    uint64
	Removed     bool
}

// HTTPClient is the live Client implementation, talking JSON-RPC over HTTP(S).
type HTTPClient struct {
	url        string
	httpClient *http.Client
	idSeq      int
}

// NewHTTPClient creates an HTTPClient against url.
func NewHTTPClient(url string) *HTTPClient {
	return &HTTPClient{url: url, httpClient: &http.Client{Timeout: 30 * time.Second}}
}

type rpcRequest struct {
	JSONRPC string        `json:"jsonrpc"`
	ID      int           `json:"id"`
	Method  string        `json:"method"`
	Params  []interface{} `json:"params"`
}

type rpcErr struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

type rpcResponse struct {
	Result json.RawMessage `json:"result"`
	Error  *rpcErr         `json:"error"`
}

func (c *HTTPClient) call(ctx context.Context, method string, params []interface{}) (json.RawMessage, error) {
	c.idSeq++
	reqBody, err := json.Marshal(rpcRequest{JSONRPC: "2.0", ID: c.idSeq, Method: method, Params: params})
	if err != nil {
		return nil, fmt.Errorf("ethrpc: marshal request %s: %w", method, err)
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.url, bytes.NewReader(reqBody))
	if err != nil {
		return nil, fmt.Errorf("ethrpc: build request %s: %w", method, err)
	}
	req.Header.Set("content-type", "application/json")
	resp, err := c.httpClient.Do(req)
	if err != nil {
		return nil, fmt.Errorf("ethrpc: %s: %w", method, err)
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		return nil, fmt.Errorf("ethrpc: read response %s: %w", method, err)
	}
	var rr rpcResponse
	if err := json.Unmarshal(body, &rr); err != nil {
		return nil, fmt.Errorf("ethrpc: decode response %s: %w (body=%s)", method, err, body)
	}
	if rr.Error != nil {
		return nil, fmt.Errorf("ethrpc: %s: rpc error %d: %s", method, rr.Error.Code, rr.Error.Message)
	}
	return rr.Result, nil
}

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

func hexToBigInt(s string) (*big.Int, error) {
	s = strings.TrimPrefix(s, "0x")
	if s == "" {
		return new(big.Int), nil
	}
	v, ok := new(big.Int).SetString(s, 16)
	if !ok {
		return nil, fmt.Errorf("ethrpc: invalid hex big.Int %q", s)
	}
	return v, nil
}

func toHex(data []byte) string { return "0x" + hex.EncodeToString(data) }

func toBlockTag(h uint64) string { return "0x" + strconv.FormatUint(h, 16) }

// BlockNumber implements Client.
func (c *HTTPClient) BlockNumber(ctx context.Context) (uint64, error) {
	raw, err := c.call(ctx, "eth_blockNumber", nil)
	if err != nil {
		return 0, err
	}
	var s string
	if err := json.Unmarshal(raw, &s); err != nil {
		return 0, fmt.Errorf("ethrpc: eth_blockNumber: decode %q: %w", raw, err)
	}
	return hexToUint64(s)
}

// ChainID returns the EIP-155 chain id.
func (c *HTTPClient) ChainID(ctx context.Context) (uint64, error) {
	raw, err := c.call(ctx, "eth_chainId", nil)
	if err != nil {
		return 0, err
	}
	var s string
	if err := json.Unmarshal(raw, &s); err != nil {
		return 0, fmt.Errorf("ethrpc: eth_chainId: decode %q: %w", raw, err)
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
		return nil, fmt.Errorf("ethrpc: eth_call: decode %q: %w", raw, err)
	}
	return hexToBytes(s)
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
		return "", fmt.Errorf("ethrpc: eth_sendTransaction: decode %q: %w", raw, err)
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
		return 0, false, fmt.Errorf("ethrpc: eth_getTransactionReceipt: decode %q: %w", raw, err)
	}
	status, err := hexToUint64(receipt.Status)
	if err != nil {
		return 0, false, fmt.Errorf("ethrpc: eth_getTransactionReceipt: bad status %q: %w", receipt.Status, err)
	}
	return status, true, nil
}

// rawLog is the JSON-RPC eth_getLogs entry shape.
type rawLog struct {
	Address         string   `json:"address"`
	Topics          []string `json:"topics"`
	Data            string   `json:"data"`
	BlockNumber     string   `json:"blockNumber"`
	BlockHash       string   `json:"blockHash"`
	TransactionHash string   `json:"transactionHash"`
	LogIndex        string   `json:"logIndex"`
	Removed         bool     `json:"removed"`
}

// GetLogs implements Client. It always queries an explicit
// [FromBlock, ToBlock] range (never "latest"/"pending"), so a caller
// polling a bounded window gets a reproducible, restart-safe result.
func (c *HTTPClient) GetLogs(ctx context.Context, filter LogFilter) ([]Log, error) {
	params := map[string]interface{}{
		"fromBlock": toBlockTag(filter.FromBlock),
		"toBlock":   toBlockTag(filter.ToBlock),
	}
	if filter.Address != "" {
		params["address"] = filter.Address
	}
	if len(filter.Topics) > 0 {
		topics := make([]interface{}, len(filter.Topics))
		for i, t := range filter.Topics {
			if t == "" {
				topics[i] = nil
			} else {
				topics[i] = t
			}
		}
		params["topics"] = topics
	}
	raw, err := c.call(ctx, "eth_getLogs", []interface{}{params})
	if err != nil {
		return nil, err
	}
	var rawLogs []rawLog
	if err := json.Unmarshal(raw, &rawLogs); err != nil {
		return nil, fmt.Errorf("ethrpc: eth_getLogs: decode %q: %w", raw, err)
	}
	out := make([]Log, 0, len(rawLogs))
	for _, rl := range rawLogs {
		blockNum, err := hexToUint64(rl.BlockNumber)
		if err != nil {
			return nil, fmt.Errorf("ethrpc: eth_getLogs: bad blockNumber %q: %w", rl.BlockNumber, err)
		}
		logIdx, err := hexToUint64(rl.LogIndex)
		if err != nil {
			return nil, fmt.Errorf("ethrpc: eth_getLogs: bad logIndex %q: %w", rl.LogIndex, err)
		}
		data, err := hexToBytes(rl.Data)
		if err != nil {
			return nil, fmt.Errorf("ethrpc: eth_getLogs: bad data %q: %w", rl.Data, err)
		}
		out = append(out, Log{
			Address:     rl.Address,
			Topics:      rl.Topics,
			Data:        data,
			BlockNumber: blockNum,
			BlockHash:   rl.BlockHash,
			TxHash:      rl.TransactionHash,
			LogIndex:    logIdx,
			Removed:     rl.Removed,
		})
	}
	return out, nil
}

// GasPrice implements Client (eth_gasPrice).
func (c *HTTPClient) GasPrice(ctx context.Context) (*big.Int, error) {
	raw, err := c.call(ctx, "eth_gasPrice", nil)
	if err != nil {
		return nil, err
	}
	var s string
	if err := json.Unmarshal(raw, &s); err != nil {
		return nil, fmt.Errorf("ethrpc: eth_gasPrice: decode %q: %w", raw, err)
	}
	return hexToBigInt(s)
}

// EstimateGas implements Client (eth_estimateGas).
func (c *HTTPClient) EstimateGas(ctx context.Context, from, to string, data []byte) (uint64, error) {
	call := map[string]string{"to": to, "data": toHex(data)}
	if from != "" {
		call["from"] = from
	}
	raw, err := c.call(ctx, "eth_estimateGas", []interface{}{call})
	if err != nil {
		return 0, err
	}
	var s string
	if err := json.Unmarshal(raw, &s); err != nil {
		return 0, fmt.Errorf("ethrpc: eth_estimateGas: decode %q: %w", raw, err)
	}
	return hexToUint64(s)
}

// NonceAt implements Client (eth_getTransactionCount). pending=true queries
// the "pending" block tag (includes the node's own mempool — needed to
// chain multiple not-yet-mined submissions from the same sender without a
// nonce collision); pending=false queries "latest" (the confirmed nonce,
// used for reconciliation after a restart).
func (c *HTTPClient) NonceAt(ctx context.Context, addr string, pending bool) (uint64, error) {
	tag := "latest"
	if pending {
		tag = "pending"
	}
	raw, err := c.call(ctx, "eth_getTransactionCount", []interface{}{addr, tag})
	if err != nil {
		return 0, err
	}
	var s string
	if err := json.Unmarshal(raw, &s); err != nil {
		return 0, fmt.Errorf("ethrpc: eth_getTransactionCount: decode %q: %w", raw, err)
	}
	return hexToUint64(s)
}
