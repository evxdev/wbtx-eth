// Package btxrpc provides a minimal JSON-RPC client for btxd, used by the
// lite bridge's B2 (lite-btx-watcher) and B4 (lite-btx-releaser) daemons.
//
// PORTED (not cross-imported — services/btx-indexer/internal is not
// importable outside that module) from services/btx-indexer/internal/btxrpc,
// which itself reuses the same HTTP basic-auth / JSON-RPC 1.1 approach as
// services/bridge-relayer/internal/depositsource/source.go (BTXRPCSource).
// ParseFirstDepositMemo below decodes the EXACT same canonical 49-byte
// memo LITE-STANDALONE-BRIDGE-SPEC.md §7.3 specifies (tag=0x01, 32-byte
// left-padded recipient, amountSat u64 LE, destinationChainId u64 LE) —
// this is byte-identical to BTXDepositVerifier._parseMemo on-chain.
//
// Methods used:
//   - getbestblockhash  → current tip hash
//   - getblockcount     → tip height
//   - getblockheader    → height, prevhash, merkleroot, time, chainwork
//   - getblock          → block details including txids
//   - getrawtransaction → transaction details for OP_RETURN parsing
//   - scantxoutset      → find UTXOs at the bridge vault address (deposit detection)
package btxrpc

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"math/big"
	"net/http"
	"strings"
	"time"
)

// Client is a minimal btxd JSON-RPC client (HTTP basic-auth, JSON-RPC 1.1).
type Client struct {
	rpcURL     string
	rpcUser    string
	rpcPass    string
	httpClient *http.Client
}

// New creates a Client.
func New(rpcURL, rpcUser, rpcPass string) *Client {
	return &Client{
		rpcURL:     rpcURL,
		rpcUser:    rpcUser,
		rpcPass:    rpcPass,
		httpClient: &http.Client{Timeout: 30 * time.Second},
	}
}

// RPCURL returns the btxd RPC URL (for logging).
func (c *Client) RPCURL() string { return c.rpcURL }

// rpcRequest is a JSON-RPC 1.1 request.
type rpcRequest struct {
	JSONRPC string        `json:"jsonrpc"`
	ID      int           `json:"id"`
	Method  string        `json:"method"`
	Params  []interface{} `json:"params"`
}

// rpcResponse is a JSON-RPC 1.1 response.
type rpcResponse struct {
	Result json.RawMessage `json:"result"`
	Error  *rpcError       `json:"error"`
	ID     int             `json:"id"`
}

type rpcError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

func (e *rpcError) Error() string {
	return fmt.Sprintf("btxd RPC error %d: %s", e.Code, e.Message)
}

// Call sends a JSON-RPC request to btxd's configured (base) URL.
func (c *Client) Call(ctx context.Context, method string, params []interface{}, out interface{}) error {
	return c.callURL(ctx, c.rpcURL, method, params, out)
}

// callURL sends a JSON-RPC request to an explicit URL — the primitive
// CallWallet uses to target a specific wallet's endpoint without mutating
// shared Client state (safe for concurrent use, unlike swapping c.rpcURL
// in place).
func (c *Client) callURL(ctx context.Context, url, method string, params []interface{}, out interface{}) error {
	req := rpcRequest{
		JSONRPC: "1.1",
		ID:      1,
		Method:  method,
		Params:  params,
	}
	body, err := json.Marshal(req)
	if err != nil {
		return fmt.Errorf("btxrpc: marshal %s: %w", method, err)
	}

	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(body))
	if err != nil {
		return fmt.Errorf("btxrpc: build request %s: %w", method, err)
	}
	httpReq.Header.Set("Content-Type", "application/json")
	if c.rpcUser != "" {
		httpReq.SetBasicAuth(c.rpcUser, c.rpcPass)
	}

	resp, err := c.httpClient.Do(httpReq)
	if err != nil {
		return fmt.Errorf("btxrpc: HTTP %s: %w", method, err)
	}
	defer resp.Body.Close() //nolint:errcheck

	respBody, err := io.ReadAll(resp.Body)
	if err != nil {
		return fmt.Errorf("btxrpc: read body %s: %w", method, err)
	}
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("btxrpc: HTTP %d for %s: %.200s", resp.StatusCode, method, string(respBody))
	}

	var rpcResp rpcResponse
	if err := json.Unmarshal(respBody, &rpcResp); err != nil {
		return fmt.Errorf("btxrpc: unmarshal response for %s: %w", method, err)
	}
	if rpcResp.Error != nil {
		return rpcResp.Error
	}
	if out != nil && rpcResp.Result != nil {
		if err := json.Unmarshal(rpcResp.Result, out); err != nil {
			return fmt.Errorf("btxrpc: unmarshal result for %s: %w", method, err)
		}
	}
	return nil
}

// ──────────────────────────────────────────────────────────────────────────────
// Typed RPC methods
// ──────────────────────────────────────────────────────────────────────────────

// GetBestBlockHash returns the hash of the current best block.
func (c *Client) GetBestBlockHash(ctx context.Context) (string, error) {
	var hash string
	if err := c.Call(ctx, "getbestblockhash", nil, &hash); err != nil {
		return "", fmt.Errorf("getbestblockhash: %w", err)
	}
	return hash, nil
}

// GetBlockHash returns the block hash at height (the "getblockhash" RPC) —
// EXTENSION beyond the ported btx-indexer client, needed by the lite
// bridge's B2/B5 watchers to fill canonical.Object.BlockHash (and their
// scan cursor's per-height hash, for reorg detection) since scantxoutset
// results only carry a height, not a hash.
func (c *Client) GetBlockHash(ctx context.Context, height uint64) (string, error) {
	var hash string
	if err := c.Call(ctx, "getblockhash", []interface{}{height}, &hash); err != nil {
		return "", fmt.Errorf("getblockhash(%d): %w", height, err)
	}
	return hash, nil
}

// GetBlockCount returns the block height of the current tip.
func (c *Client) GetBlockCount(ctx context.Context) (uint64, error) {
	var count uint64
	if err := c.Call(ctx, "getblockcount", nil, &count); err != nil {
		return 0, fmt.Errorf("getblockcount: %w", err)
	}
	return count, nil
}

// BlockHeaderResult is the parsed result of getblockheader (verbose=true).
type BlockHeaderResult struct {
	Hash              string `json:"hash"`
	Height            uint64 `json:"height"`
	PreviousBlockHash string `json:"previousblockhash"`
	MerkleRoot        string `json:"merkleroot"`
	Time              int64  `json:"time"`
	ChainWork         string `json:"chainwork"`
	Confirmations     int64  `json:"confirmations"`
}

// GetBlockHeader fetches the block header for the given hash.
func (c *Client) GetBlockHeader(ctx context.Context, hash string) (*BlockHeaderResult, error) {
	var result BlockHeaderResult
	if err := c.Call(ctx, "getblockheader", []interface{}{hash, true}, &result); err != nil {
		return nil, fmt.Errorf("getblockheader(%s): %w", hash, err)
	}
	return &result, nil
}

// TipInfo is the combined tip information from GetChainTip.
type TipInfo struct {
	Height     uint64
	Hash       string
	PrevHash   string
	MerkleRoot string
	Timestamp  time.Time
	ChainWork  *big.Int
}

// GetChainTip returns the current BTX chain tip (height + hash + metadata).
func (c *Client) GetChainTip(ctx context.Context) (*TipInfo, error) {
	hash, err := c.GetBestBlockHash(ctx)
	if err != nil {
		return nil, err
	}
	hdr, err := c.GetBlockHeader(ctx, hash)
	if err != nil {
		return nil, err
	}
	return &TipInfo{
		Height:     hdr.Height,
		Hash:       hdr.Hash,
		PrevHash:   hdr.PreviousBlockHash,
		MerkleRoot: hdr.MerkleRoot,
		Timestamp:  time.Unix(hdr.Time, 0).UTC(),
		ChainWork:  parseChainWork(hdr.ChainWork),
	}, nil
}

// ──────────────────────────────────────────────────────────────────────────────
// validateaddress (X-3: derive a scriptPubKey from a bare address, no wallet)
// ──────────────────────────────────────────────────────────────────────────────

// ValidateAddressResult is validateaddress's response (the fields X-3's
// custody-commitment derivation needs). `validateaddress` is a NODE-level
// (non-wallet) RPC that derives `scriptPubKey` for ANY syntactically valid
// address, whether or not it is imported into any wallet -- exactly what the
// reservereporter needs to turn a configured `VaultAddress` into the raw
// output script WBTXCustodyCensus hashes, without depending on wallet import.
type ValidateAddressResult struct {
	IsValid      bool   `json:"isvalid"`
	Address      string `json:"address"`
	ScriptPubKey string `json:"scriptPubKey"` // hex-encoded output script
}

// ErrInvalidAddress is returned when btxd reports the address as invalid.
var ErrInvalidAddress = fmt.Errorf("btxrpc: address is not valid")

// ValidateAddress derives the scriptPubKey (and validity) for a bare BTX
// address, with no wallet dependency.
func (c *Client) ValidateAddress(ctx context.Context, address string) (*ValidateAddressResult, error) {
	var result ValidateAddressResult
	if err := c.Call(ctx, "validateaddress", []interface{}{address}, &result); err != nil {
		return nil, fmt.Errorf("validateaddress(%s): %w", address, err)
	}
	if !result.IsValid {
		return nil, fmt.Errorf("validateaddress(%s): %w", address, ErrInvalidAddress)
	}
	return &result, nil
}

// ──────────────────────────────────────────────────────────────────────────────
// scantxoutset / deposit scanning
// ──────────────────────────────────────────────────────────────────────────────

// UnspentOutput is one entry from scantxoutset.
type UnspentOutput struct {
	TxID          string      `json:"txid"`
	Vout          uint32      `json:"vout"`
	Amount        json.Number `json:"amount"` // BTC decimal token (authoritative on-chain value; kept as a string to avoid binary-float loss)
	Height        uint64      `json:"height"`
	Confirmations uint32      `json:"confirmations"`
}

// ScanResult is the full result of scantxoutset.
type ScanResult struct {
	Success  bool            `json:"success"`
	Height   uint64          `json:"height"`
	Unspents []UnspentOutput `json:"unspents"`
}

// ScanTxOutSet scans the UTXO set for UTXOs matching the given descriptor.
// descriptor is e.g. "addr(<btx_address>)".
func (c *Client) ScanTxOutSet(ctx context.Context, descriptor string) (*ScanResult, error) {
	var result ScanResult
	if err := c.Call(ctx, "scantxoutset", []interface{}{
		"start",
		[]interface{}{map[string]string{"desc": descriptor}},
	}, &result); err != nil {
		return nil, fmt.Errorf("scantxoutset: %w", err)
	}
	if !result.Success {
		return nil, fmt.Errorf("scantxoutset returned success=false")
	}
	return &result, nil
}

// ──────────────────────────────────────────────────────────────────────────────
// getrawtransaction (for OP_RETURN parsing)
// ──────────────────────────────────────────────────────────────────────────────

// TxVout is one output in a raw transaction.
type TxVout struct {
	Value        float64 `json:"value"`
	N            uint32  `json:"n"`
	ScriptPubKey struct {
		ASM     string `json:"asm"`
		Hex     string `json:"hex"`
		Type    string `json:"type"`
		Address string `json:"address,omitempty"`
	} `json:"scriptPubKey"`
}

// RawTransaction is the relevant fields from getrawtransaction (verbose=true).
type RawTransaction struct {
	TxID          string   `json:"txid"`
	Confirmations uint32   `json:"confirmations"`
	BlockHeight   uint64   `json:"blockheight,omitempty"` // not all btxd versions
	BlockHash     string   `json:"blockhash,omitempty"`
	Vout          []TxVout `json:"vout"`
}

// GetRawTransaction fetches a transaction by txid (verbose mode).
func (c *Client) GetRawTransaction(ctx context.Context, txid string) (*RawTransaction, error) {
	var result RawTransaction
	if err := c.Call(ctx, "getrawtransaction", []interface{}{txid, true}, &result); err != nil {
		return nil, fmt.Errorf("getrawtransaction(%s): %w", txid, err)
	}
	return &result, nil
}

// ──────────────────────────────────────────────────────────────────────────────
// Wallet transaction construction (B4 lite-btx-releaser) -- EXTENSION
// beyond the ported btx-indexer client, mirroring the exact
// createrawtransaction -> fundrawtransaction -> signrawtransactionwithwallet
// -> decoderawtransaction -> sendrawtransaction sequence
// services/bridge-relayer/internal/emergency/disbursal.go already uses.
// ──────────────────────────────────────────────────────────────────────────────

// CallWallet is like Call but targets a specific wallet's RPC endpoint
// (btxd's multi-wallet "/wallet/<name>" URL path convention) — needed for
// fundrawtransaction/signrawtransactionwithwallet, which operate on a
// specific loaded wallet.
func (c *Client) CallWallet(ctx context.Context, walletName, method string, params []interface{}, out interface{}) error {
	if walletName == "" {
		return c.Call(ctx, method, params, out)
	}
	url := strings.TrimSuffix(c.rpcURL, "/") + "/wallet/" + walletName
	return c.callURL(ctx, url, method, params, out)
}

// CreateRawTransaction builds an unsigned transaction with ZERO inputs
// (fundrawtransaction adds them) and exactly one output paying amountBTC
// (a decimal BTC string, e.g. from BTCFromSatoshis) to address. This is a
// node-level call (not wallet-specific).
func (c *Client) CreateRawTransaction(ctx context.Context, address, amountBTC string) (rawHex string, err error) {
	outputs := map[string]interface{}{address: amountBTC}
	if err := c.Call(ctx, "createrawtransaction", []interface{}{[]interface{}{}, outputs, 0}, &rawHex); err != nil {
		return "", fmt.Errorf("createrawtransaction: %w", err)
	}
	return rawHex, nil
}

// FundRawTransactionResult is fundrawtransaction's response.
type FundRawTransactionResult struct {
	Hex       string  `json:"hex"`
	Fee       float64 `json:"fee"`
	ChangePos int     `json:"changepos"`
}

// FundRawTransaction adds inputs (and a change output, if needed) to
// rawHex, using walletName's UTXOs.
func (c *Client) FundRawTransaction(ctx context.Context, walletName, rawHex string) (FundRawTransactionResult, error) {
	var result FundRawTransactionResult
	if err := c.CallWallet(ctx, walletName, "fundrawtransaction", []interface{}{
		rawHex,
		map[string]interface{}{"lockUnspents": true, "feeRate": 0.0001},
	}, &result); err != nil {
		return FundRawTransactionResult{}, fmt.Errorf("fundrawtransaction: %w", err)
	}
	return result, nil
}

// SignRawTransactionWithWalletResult is signrawtransactionwithwallet's response.
type SignRawTransactionWithWalletResult struct {
	Hex      string `json:"hex"`
	Complete bool   `json:"complete"`
}

// SignRawTransactionWithWallet signs fundedHex with walletName's keys.
func (c *Client) SignRawTransactionWithWallet(ctx context.Context, walletName, fundedHex string) (SignRawTransactionWithWalletResult, error) {
	var result SignRawTransactionWithWalletResult
	if err := c.CallWallet(ctx, walletName, "signrawtransactionwithwallet", []interface{}{fundedHex}, &result); err != nil {
		return SignRawTransactionWithWalletResult{}, fmt.Errorf("signrawtransactionwithwallet: %w", err)
	}
	return result, nil
}

// DecodeRawTransaction decodes signedHex without broadcasting it, used
// solely to recover its deterministic txid BEFORE broadcast (the
// no-double-pay design's core idempotency primitive — see
// internal/releaser).
func (c *Client) DecodeRawTransaction(ctx context.Context, signedHex string) (txid string, err error) {
	var result struct {
		TxID string `json:"txid"`
	}
	if err := c.Call(ctx, "decoderawtransaction", []interface{}{signedHex}, &result); err != nil {
		return "", fmt.Errorf("decoderawtransaction: %w", err)
	}
	return result.TxID, nil
}

// SendRawTransaction broadcasts signedHex. Re-broadcasting a tx the node
// already has (mempool or confirmed) is expected to be idempotent at the
// RPC level (btxd/Bitcoin-Core-compatible nodes return the same txid, or
// an "already in mempool"/"already in block chain" style error) — callers
// (internal/releaser) treat that specific error class as success, never
// as a reason to build and sign a NEW transaction.
func (c *Client) SendRawTransaction(ctx context.Context, signedHex string) (txid string, err error) {
	if err := c.Call(ctx, "sendrawtransaction", []interface{}{signedHex}, &txid); err != nil {
		return "", fmt.Errorf("sendrawtransaction: %w", err)
	}
	return txid, nil
}

// BTCFromSatoshis converts a satoshi amount to a decimal BTC string with
// exactly 8 decimal places, the inverse of BTCToSatoshis.
func BTCFromSatoshis(sat uint64) string {
	whole := sat / 100_000_000
	frac := sat % 100_000_000
	return fmt.Sprintf("%d.%08d", whole, frac)
}

// ──────────────────────────────────────────────────────────────────────────────
// OP_RETURN memo parsing
// ──────────────────────────────────────────────────────────────────────────────

// canonicalMemoLen is the fixed length of an EVX deposit memo payload, identical
// to BTXDepositVerifier.MEMO_LEN and watcher.memoLen.
const canonicalMemoLen = 49

// canonicalMemoTag is the only accepted EVX deposit-memo version/tag (v1),
// identical to BTXDepositVerifier.MEMO_TAG.
const canonicalMemoTag = 0x01

// DepositMemo is the canonical EVX deposit memo parsed from the first OP_RETURN
// output, matching the output BTXDepositVerifier binds to on-chain.
type DepositMemo struct {
	EVXRecipient string
	AmountSats   uint64
	ChainID      uint64
}

// ParseDepositMemo returns the canonical memo from the transaction's FIRST
// OP_RETURN output, if that first OP_RETURN carries a valid EVX deposit memo.
// It is a compatibility wrapper for callers that only need recipient+amount.
// Use ParseFirstDepositMemo when the caller must distinguish "no OP_RETURN"
// from "first OP_RETURN exists but is not verifier-equivalent".
func ParseDepositMemo(vouts []TxVout) (evxRecipient string, amountSats uint64) {
	memo, _, ok := ParseFirstDepositMemo(vouts)
	if !ok {
		return "", 0
	}
	return memo.EVXRecipient, memo.AmountSats
}

// ParseFirstDepositMemo binds to the transaction's FIRST OP_RETURN output,
// exactly like the on-chain BTXTxParser.findOpReturnMemo path. It never scans
// past an invalid first OP_RETURN to find a later valid-looking memo.
//
// Canonical memo (49 bytes) — byte-identical to BTXDepositVerifier._parseMemo and
// services/btx-deposit-prover/internal/watcher.ParseDepositMemo:
//
//	byte  0      tag       = 0x01
//	bytes 1..33  recipient   32-byte left-padded EVM address (low 20 = addr; high 12 = 0)
//	bytes 33..41 amount      u64 little-endian (8-dec sats)
//	bytes 41..49 chain_id    u64 little-endian (non-zero)
//
// A memo the on-chain verifier would REJECT (wrong length/tag, non-zero high
// padding, zero amount/chain_id, or the legacy "EVX:"||..||session_id form) is
// NOT a valid deposit. The recipient is returned 0x-prefixed.
func ParseFirstDepositMemo(vouts []TxVout) (memo DepositMemo, foundOpReturn bool, ok bool) {
	for _, v := range vouts {
		payload, found := opReturnPayload(v)
		if !found {
			continue
		}
		recip, amount, chainID, ok := parseCanonicalMemo(payload)
		if !ok {
			return DepositMemo{}, true, false
		}
		return DepositMemo{
			EVXRecipient: "0x" + hex.EncodeToString(recip[:]),
			AmountSats:   amount,
			ChainID:      chainID,
		}, true, true
	}
	return DepositMemo{}, false, false
}

func opReturnPayload(v TxVout) ([]byte, bool) {
	if scriptHex := strings.TrimSpace(v.ScriptPubKey.Hex); scriptHex != "" {
		script, err := hex.DecodeString(scriptHex)
		if err == nil && len(script) > 0 && script[0] == 0x6a {
			return opReturnScriptPayload(script), true
		}
	}

	parts := strings.Fields(v.ScriptPubKey.ASM)
	if len(parts) > 0 && parts[0] == "OP_RETURN" {
		if len(parts) < 2 {
			return nil, true
		}
		data, err := hex.DecodeString(parts[1])
		if err != nil {
			return nil, true
		}
		return data, true
	}

	if v.ScriptPubKey.Type == "nulldata" {
		return nil, true
	}
	return nil, false
}

func opReturnScriptPayload(script []byte) []byte {
	s := script[1:]
	if len(s) == 0 {
		return nil
	}
	push := s[0]
	if push <= 75 {
		if len(s) < 1+int(push) {
			return nil
		}
		return s[1 : 1+int(push)]
	}
	if push == 0x4c {
		if len(s) < 2 {
			return nil
		}
		n := int(s[1])
		if len(s) < 2+n {
			return nil
		}
		return s[2 : 2+n]
	}
	return nil
}

// parseCanonicalMemo decodes a canonical 49-byte EVX deposit memo payload,
// mirroring BTXDepositVerifier._parseMemo (length/tag/padding) plus the
// off-chain zero-amount/zero-chain_id rejection used by the reference watcher
// parser. Returns ok=false for any non-canonical payload (including the legacy
// "EVX:"||recipient(20)||amount(8 BE)||session_id(32) form the on-chain verifier
// rejects).
func parseCanonicalMemo(data []byte) (recipient [20]byte, amountSats uint64, chainID uint64, ok bool) {
	if len(data) != canonicalMemoLen {
		return recipient, 0, 0, false
	}
	if data[0] != canonicalMemoTag {
		return recipient, 0, 0, false
	}
	// recipient: bytes [1..33). High 12 bytes (the left padding) MUST be zero so
	// only a clean 20-byte address is accepted; low 20 bytes are the address.
	for i := 1; i < 13; i++ {
		if data[i] != 0 {
			return recipient, 0, 0, false
		}
	}
	copy(recipient[:], data[13:33])
	// amount: bytes [33..41) little-endian.
	amount := binary.LittleEndian.Uint64(data[33:41])
	// chain_id: bytes [41..49) little-endian.
	chainID = binary.LittleEndian.Uint64(data[41:49])
	if amount == 0 || chainID == 0 {
		return recipient, 0, 0, false
	}
	return recipient, amount, chainID, true
}

// BTCToSatoshis converts a BTC amount expressed as a decimal STRING (the raw
// JSON token, e.g. "1.23456789") to satoshis (uint64) with EXACT rounding.
//
// DEFECT E fix: the previous implementation parsed the amount into a float64 and
// multiplied by 1e8 via big.Float, which inherited the binary-float error of the
// float64 and truncated — undercounting by 1 sat for common values
// (0.29 → 28999999, 1.23456789 → 123456788). Parsing the decimal STRING and
// scaling by 1e8 with round-to-nearest avoids binary-float error entirely and
// matches the conversion used by bridge-relayer's depositsource.btcToSatoshis
// and btxindexer.btcToSatoshis (which delegates here), so they can never drift.
//
// On a malformed/empty input it returns 0 (the caller treats a zero amount as a
// skip, never as a release).
func BTCToSatoshis(btc string) uint64 {
	btc = strings.TrimSpace(btc)
	if btc == "" {
		return 0
	}
	// A BTC amount is a plain non-negative decimal (e.g. "1.23456789"). Reject
	// anything else — big.Rat.SetString would otherwise also accept hex ("0x1f"),
	// fractions ("1/2") and exponents, none of which are valid btxd amounts.
	if !isPlainDecimal(btc) {
		return 0
	}
	// Parse as an exact rational, then scale by 1e8 and round to nearest.
	r, ok := new(big.Rat).SetString(btc)
	if !ok {
		return 0
	}
	// satoshis = round(btc * 1e8)
	r.Mul(r, big.NewRat(100_000_000, 1))
	// round-to-nearest: add 1/2 then floor (amounts are non-negative).
	r.Add(r, big.NewRat(1, 2))
	num := new(big.Int).Quo(r.Num(), r.Denom()) // floor for non-negative
	if num.Sign() < 0 {
		return 0
	}
	if !num.IsUint64() {
		// Out of range — clamp to 0 so a corrupt value never triggers a release.
		return 0
	}
	return num.Uint64()
}

// isPlainDecimal reports whether s is a non-negative plain decimal number
// (digits with at most one '.'), e.g. "1", "1.0", "0.29". It rejects signs,
// hex (0x...), fractions (a/b), exponents and any other non-amount token.
func isPlainDecimal(s string) bool {
	if s == "" {
		return false
	}
	dot := false
	digit := false
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch {
		case c >= '0' && c <= '9':
			digit = true
		case c == '.':
			if dot {
				return false // more than one decimal point
			}
			dot = true
		default:
			return false
		}
	}
	return digit
}

// parseChainWork parses the hex-encoded chainwork string from btxd.
func parseChainWork(hexStr string) *big.Int {
	hexStr = strings.TrimPrefix(hexStr, "0x")
	if hexStr == "" {
		return new(big.Int)
	}
	b, err := hex.DecodeString(hexStr)
	if err != nil {
		return new(big.Int)
	}
	return new(big.Int).SetBytes(b)
}
