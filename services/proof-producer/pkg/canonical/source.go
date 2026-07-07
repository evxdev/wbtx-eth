// Package source abstracts where the producer's deposit/payout events come
// from: a durable engine (pkg/proof) must be able to drive against
// either a real BTX/EVX feed or a static JSON fixture (the simulator's
// production-proof lane) through the SAME interface, so its reorg/durability
// logic is exercised identically in both.
package canonical

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"math/big"
	"os"
	"sort"
	"strings"

	"github.com/evx/eth-wbtx-proof-producer/pkg/leaf"
)

// Kind distinguishes a deposit source object (feeds
// EthereumWBTXEVXVerifier.depositLeaf / EthereumWBTXBridge.mint) from a
// payout source object (feeds payoutLeaf / EthereumWBTXBridge.fulfillRedeem).
type Kind string

const (
	KindDeposit Kind = "deposit"
	KindPayout  Kind = "payout"
)

// SatToWei converts an 8-decimal satoshi amount to the 18-decimal wBTX
// amount EthereumWBTXBridge mints/burns (SAT_SCALE = 1e10 on-chain). It
// always uses big.Int arithmetic — a uint64 amountSat's wei value can exceed
// 2^64 (uint64 max sat * 1e10 ~= 1.8e29), so this MUST NOT be computed in a
// fixed-width Go integer type. This is the service-boundary decimals
// contract (R11-service): the producer's wire format and MintParams both
// carry the RAW satoshi count; only this helper (used for validation, never
// for what is actually broadcast — the contract itself does the real
// multiply) knows about the 1e10 scale factor.
func SatToWei(amountSat uint64) *big.Int {
	return new(big.Int).Mul(new(big.Int).SetUint64(amountSat), big.NewInt(1e10))
}

// Object is one BTX/EVX-side event the producer must prove + relay to
// Ethereum: a deposit (BTX -> mint wBTX) or a payout (an already-executed BTX
// payment fulfilling a pending Ethereum redeem). Fields not applicable to a
// Kind are left zero.
type Object struct {
	Kind Kind `json:"kind"`

	// BlockHeight/BlockHash locate the event on its SOURCE chain (BTX for a
	// deposit, or the chain that recorded the fulfilling payout) — used for
	// confirmation-depth and reorg checks. BlockHash is hex ("0x..." or
	// bare), opaque to this package.
	BlockHeight uint64 `json:"blockHeight"`
	BlockHash   string `json:"blockHash"`

	// Txid/Vout identify the source-chain transaction output. 32-byte hex
	// (with or without "0x").
	Txid string `json:"txid"`
	Vout uint32 `json:"vout"`

	// AmountSat is the RAW satoshi amount (8-decimal), NEVER pre-scaled to
	// wei — see SatToWei's doc comment (R11-service).
	AmountSat uint64 `json:"amountSat"`

	// Deposit-only fields.
	SourceChainID uint64 `json:"sourceChainId,omitempty"`
	Recipient     string `json:"recipient,omitempty"` // 0x address, MintParams.to

	// Payout-only fields.
	RedeemID uint64 `json:"redeemId,omitempty"`
	// DestinationScriptPubKey is the raw BTX payout scriptPubKey. Production
	// feeds MUST derive DestinationHash from this exact output script; fixtures
	// may still provide DestinationHash directly for older test vectors, but if
	// both fields are present they must agree. Only BTX P2MR witness-v2
	// scriptPubKeys are accepted here, matching EthereumWBTXBridge.requestRedeem.
	DestinationScriptPubKey string `json:"destinationScriptPubKey,omitempty"`
	DestinationHash         string `json:"destinationHash,omitempty"` // 32-byte hex, sha256(destinationScriptPubKey)

	// AmountWbtxHint, when non-empty, is an OPTIONAL decimal string the
	// source declares as "the wei amount I expect this to mint/burn". When
	// present the engine validates it against SatToWei(AmountSat) and
	// rejects (fail-closed, cursor NOT advanced) any object where they
	// disagree — catching a source that already pre-scaled amountSat (a unit
	// confusion at the service boundary) before it ever reaches a proof.
	AmountWbtxHint string `json:"amountWbtxHint,omitempty"`
}

// Hash returns the deterministic idempotency key the durable engine dedupes
// submissions on: a source object that reappears (e.g. re-read from the same
// fixture, or re-observed across a reorg-and-reconverge) hashes identically,
// so the engine's cursor store recognizes it as the same logical event.
func (o Object) Hash() [32]byte {
	// A plain length-prefixed field concatenation is enough here (this is an
	// internal dedup key, not a value any Solidity contract decodes), but we
	// reuse the abi tuple encoder anyway for a well-defined, order-sensitive
	// byte layout rather than hand-rolling string concatenation (which risks
	// field-boundary ambiguity, e.g. "ab"+"c" colliding with "a"+"bc").
	enc := leaf.EncodeTuple([]leaf.Arg{
		leaf.DynBytes([]byte(o.Kind)),
		leaf.StaticUint64(o.BlockHeight),
		leaf.DynBytes([]byte(o.BlockHash)),
		leaf.DynBytes([]byte(o.Txid)),
		leaf.StaticUint32(o.Vout),
		leaf.StaticUint64(o.AmountSat),
		leaf.StaticUint64(o.SourceChainID),
		leaf.DynBytes([]byte(o.Recipient)),
		leaf.StaticUint64(o.RedeemID),
		leaf.DynBytes([]byte(o.DestinationScriptPubKey)),
		leaf.DynBytes([]byte(o.DestinationHash)),
	})
	return leaf.Keccak256(enc)
}

// HashHex returns Hash as a lowercase hex string without a 0x prefix. The
// producer uses this as the stable within-height cursor key.
func (o Object) HashHex() string {
	h := o.Hash()
	return hex.EncodeToString(h[:])
}

// Validate fail-closes on a malformed source object: a missing/zero
// identifying field, a zero amount, or (R11-service) an AmountWbtxHint that
// disagrees with SatToWei(AmountSat).
func (o Object) Validate() error {
	if o.Kind != KindDeposit && o.Kind != KindPayout {
		return fmt.Errorf("source: unknown kind %q", o.Kind)
	}
	if o.Txid == "" {
		return fmt.Errorf("source: empty txid")
	}
	if o.BlockHash == "" {
		return fmt.Errorf("source: empty blockHash")
	}
	if o.AmountSat == 0 {
		return fmt.Errorf("source: amountSat is zero")
	}
	switch o.Kind {
	case KindDeposit:
		if o.Recipient == "" {
			return fmt.Errorf("source: deposit missing recipient")
		}
		if o.SourceChainID == 0 {
			return fmt.Errorf("source: deposit missing sourceChainId")
		}
	case KindPayout:
		if o.RedeemID == 0 {
			return fmt.Errorf("source: payout missing redeemId")
		}
		if o.DestinationScriptPubKey == "" && o.DestinationHash == "" {
			return fmt.Errorf("source: payout missing destinationScriptPubKey")
		}
		if o.DestinationScriptPubKey != "" {
			gotHash, err := DestinationHashFromScriptPubKey(o.DestinationScriptPubKey)
			if err != nil {
				return err
			}
			if o.DestinationHash != "" && !equalHex32(o.DestinationHash, gotHash) {
				return fmt.Errorf("source: payout destinationHash does not match sha256(destinationScriptPubKey)")
			}
		}
	}
	if o.AmountWbtxHint != "" {
		hint, ok := new(big.Int).SetString(o.AmountWbtxHint, 10)
		if !ok {
			return fmt.Errorf("source: amountWbtxHint %q is not a base-10 integer", o.AmountWbtxHint)
		}
		want := SatToWei(o.AmountSat)
		if hint.Cmp(want) != 0 {
			return fmt.Errorf(
				"source: amountWbtxHint %s does not equal amountSat(%d)*1e10=%s (decimals/unit mismatch)",
				hint, o.AmountSat, want,
			)
		}
	}
	return nil
}

// ResolvedDestinationHash returns the canonical payout destination hash for a payout
// object. If a raw BTX scriptPubKey is present, the hash is derived from it and
// its P2MR shape is validated. Legacy fixture-only objects without the raw
// script retain their explicit DestinationHash.
func (o Object) ResolvedDestinationHash() (string, error) {
	if o.DestinationScriptPubKey != "" {
		gotHash, err := DestinationHashFromScriptPubKey(o.DestinationScriptPubKey)
		if err != nil {
			return "", err
		}
		if o.DestinationHash != "" && !equalHex32(o.DestinationHash, gotHash) {
			return "", fmt.Errorf("source: payout destinationHash does not match sha256(destinationScriptPubKey)")
		}
		return gotHash, nil
	}
	if o.DestinationHash == "" {
		return "", fmt.Errorf("source: payout missing destinationScriptPubKey")
	}
	if _, err := decodeHexFixed(o.DestinationHash, 32); err != nil {
		return "", fmt.Errorf("source: destinationHash: %w", err)
	}
	return canonicalHex(o.DestinationHash), nil
}

// DestinationHashFromScriptPubKey validates a BTX P2MR scriptPubKey and returns
// sha256(scriptPubKey), the value EthereumWBTXBridge stores for redeem
// fulfillment binding.
func DestinationHashFromScriptPubKey(scriptPubKey string) (string, error) {
	spk, err := decodeHexFixed(scriptPubKey, 34)
	if err != nil {
		return "", fmt.Errorf("source: destinationScriptPubKey: %w", err)
	}
	if spk[0] != 0x52 || spk[1] != 0x20 {
		return "", fmt.Errorf("source: destinationScriptPubKey is not BTX P2MR witness-v2")
	}
	allZero := true
	for _, b := range spk[2:] {
		if b != 0 {
			allZero = false
			break
		}
	}
	if allZero {
		return "", fmt.Errorf("source: destinationScriptPubKey has zero P2MR root")
	}
	h := sha256.Sum256(spk)
	return "0x" + hex.EncodeToString(h[:]), nil
}

func decodeHexFixed(s string, want int) ([]byte, error) {
	s = strings.TrimPrefix(strings.TrimPrefix(s, "0x"), "0X")
	b, err := hex.DecodeString(s)
	if err != nil {
		return nil, err
	}
	if len(b) != want {
		return nil, fmt.Errorf("expected %d bytes, got %d", want, len(b))
	}
	return b, nil
}

func canonicalHex(s string) string {
	s = strings.TrimPrefix(strings.TrimPrefix(s, "0x"), "0X")
	return "0x" + strings.ToLower(s)
}

func equalHex32(a string, b string) bool {
	aa, err := decodeHexFixed(a, 32)
	if err != nil {
		return false
	}
	bb, err := decodeHexFixed(b, 32)
	if err != nil {
		return false
	}
	return string(aa) == string(bb)
}

// Feed is the durable engine's source-chain abstraction. Tip/BlockHashAt
// describe the SOURCE chain's current view (used for confirmation-depth and
// reorg checks); Next returns source objects strictly ordered by
// BlockHeight, one at a time, so the engine can process/commit them
// one-by-one (deliver-then-commit).
type Feed interface {
	// Tip returns the source chain's current height.
	Tip() (uint64, error)
	// BlockHashAt returns the CURRENT hash the feed sees at height h. A
	// value that changes between two calls for the same h (with no
	// intervening advance past h) signals a reorg.
	BlockHashAt(h uint64) (string, error)
	// Next returns the earliest object after the `(afterHeight,
	// afterObjectHash)` cursor, or ok=false if none is available yet. The object
	// hash component is required because a real source block can contain multiple
	// deposits/payouts at the same height.
	Next(afterHeight uint64, afterObjectHash string) (obj Object, ok bool, err error)
}

// FileSourceFeed is a fixed, in-memory feed backed by a JSON fixture file —
// the simulator's production-proof lane input. Real feeds (a BTX/EVX
// indexer) implement the same Feed interface directly; this type intentionally
// carries no reorg simulation (a static fixture cannot reorg) — reorg
// handling is instead exercised in producer_test.go against a purpose-built
// fake feed that CAN mutate block hashes.
type FileSourceFeed struct {
	objects []Object
	hashes  map[uint64]string
	tip     uint64
}

// fixtureFile is the on-disk JSON shape: a plain array of source objects,
// each carrying its own blockHeight/blockHash.
type fixtureFile = []Object

// LoadFileSourceFeed reads a JSON fixture (an array of source.Object) from
// path and sorts it by (BlockHeight, ObjectHash) (Next() requires a stable
// total order). Tip is the highest BlockHeight present, so every fixture
// object is immediately "confirmed" — the caller supplies MinConfirmations
// separately at the engine level to require additional simulated maturity if
// desired.
func LoadFileSourceFeed(path string) (*FileSourceFeed, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("source: read fixture %q: %w", path, err)
	}
	var objs fixtureFile
	if err := json.Unmarshal(raw, &objs); err != nil {
		return nil, fmt.Errorf("source: parse fixture %q: %w", path, err)
	}
	return NewFileSourceFeed(objs), nil
}

// NewFileSourceFeed builds a FileSourceFeed directly from a slice (used by
// LoadFileSourceFeed and by tests that don't want to round-trip JSON).
func NewFileSourceFeed(objs []Object) *FileSourceFeed {
	sorted := append([]Object(nil), objs...)
	sort.SliceStable(sorted, func(i, j int) bool {
		if sorted[i].BlockHeight != sorted[j].BlockHeight {
			return sorted[i].BlockHeight < sorted[j].BlockHeight
		}
		return sorted[i].HashHex() < sorted[j].HashHex()
	})
	hashes := make(map[uint64]string, len(sorted))
	var tip uint64
	for _, o := range sorted {
		hashes[o.BlockHeight] = o.BlockHash
		if o.BlockHeight > tip {
			tip = o.BlockHeight
		}
	}
	return &FileSourceFeed{objects: sorted, hashes: hashes, tip: tip}
}

// Tip implements Feed.
func (f *FileSourceFeed) Tip() (uint64, error) { return f.tip, nil }

// BlockHashAt implements Feed.
func (f *FileSourceFeed) BlockHashAt(h uint64) (string, error) {
	hash, ok := f.hashes[h]
	if !ok {
		return "", fmt.Errorf("source: no fixture object at height %d", h)
	}
	return hash, nil
}

// Next implements Feed.
func (f *FileSourceFeed) Next(afterHeight uint64, afterObjectHash string) (Object, bool, error) {
	pastSameHeightCursor := afterObjectHash == ""
	for _, o := range f.objects {
		if o.BlockHeight > afterHeight {
			return o, true, nil
		}
		if o.BlockHeight == afterHeight && afterObjectHash != "" {
			if pastSameHeightCursor {
				return o, true, nil
			}
			if o.HashHex() == afterObjectHash {
				pastSameHeightCursor = true
			}
		}
	}
	return Object{}, false, nil
}

// Objects returns every object in the fixture, sorted by BlockHeight — used
// by callers (e.g. the CLI's `plan` subcommand) that need the FULL batch
// rather than the Feed's one-at-a-time Next() cursor traversal.
func (f *FileSourceFeed) Objects() []Object { return append([]Object(nil), f.objects...) }
