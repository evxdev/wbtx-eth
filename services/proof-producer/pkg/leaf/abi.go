// Package abi implements the minimal subset of Solidity ABI encoding the
// EVX_LC proof-producer needs to (a) compute deposit/payout leaves exactly as
// EthereumWBTXEVXVerifier.depositLeaf/payoutLeaf do, and (b) build calldata
// for EthereumWBTXBridge.mint / fulfillRedeem so the producer can broadcast a
// live tx without any external ABI/RLP library (no go-ethereum dependency —
// see the module's go.mod: the only third-party dep is golang.org/x/crypto,
// used here for Keccak256).
//
// Every value this package encodes is either a STATIC word (uint64/uint32/
// uint256/address/bytes32 — all fixed-size, 32-byte left-padded per the ABI
// spec) or a DYNAMIC tail (string/bytes/bytes32[] — variable-size, referenced
// from the head by a 32-byte byte-offset into the tail region). A Solidity
// struct whose fields are ALL static (e.g. EthereumWBTXBridge.MintParams) is
// itself static and encodes IDENTICALLY to just splicing its fields in as
// separate head words — so callers needing to encode a static struct simply
// append its fields' Args directly into the parent argument list; this
// package has no special "tuple" arg kind because none is needed for the two
// call sites the producer builds (mint / fulfillRedeem and their embedded
// proof blobs).
package leaf

import (
	"encoding/binary"

	"golang.org/x/crypto/sha3"
)

// Keccak256 hashes the concatenation of all inputs with legacy (pre-standard)
// Keccak-256 — the SAME hash Solidity's `keccak256` builtin uses (NOT
// NIST SHA3-256, which uses different padding).
func Keccak256(data ...[]byte) [32]byte {
	h := sha3.NewLegacyKeccak256()
	for _, d := range data {
		h.Write(d)
	}
	var out [32]byte
	copy(out[:], h.Sum(nil))
	return out
}

// Selector returns the 4-byte function selector keccak256(signature)[:4],
// e.g. Selector("mint((uint64,bytes32,uint32,address,uint64,uint64,uint256,bytes32),bytes)").
func Selector(signature string) [4]byte {
	h := Keccak256([]byte(signature))
	var sel [4]byte
	copy(sel[:], h[:4])
	return sel
}

// Arg is one element of an abi.encode(...) argument list: either a single
// static 32-byte word, or a dynamic value whose already-ABI-formatted tail
// (length-prefixed + 32-byte padded for bytes/string, or length-prefixed
// element list for an array) is appended after every head word, in argument
// order — exactly matching Solidity's head/tail ABI layout.
type Arg struct {
	dynamic bool
	static  [32]byte
	tail    []byte
}

// StaticWord wraps a pre-built 32-byte word (used for uint256/bytes32, or any
// value the caller has already left-padded).
func StaticWord(w [32]byte) Arg { return Arg{static: w} }

// StaticUint64 right-aligns v into a 32-byte word.
func StaticUint64(v uint64) Arg {
	var w [32]byte
	binary.BigEndian.PutUint64(w[24:], v)
	return Arg{static: w}
}

// StaticUint32 right-aligns v into a 32-byte word.
func StaticUint32(v uint32) Arg {
	var w [32]byte
	binary.BigEndian.PutUint32(w[28:], v)
	return Arg{static: w}
}

// StaticBytes32 wraps a 32-byte value verbatim — bytes32 is already
// word-sized, so it needs no padding.
func StaticBytes32(b [32]byte) Arg { return Arg{static: b} }

// StaticAddress left-pads a 20-byte address into a 32-byte word.
func StaticAddress(addr [20]byte) Arg {
	var w [32]byte
	copy(w[12:], addr[:])
	return Arg{static: w}
}

// StaticUint256 encodes a big-endian value (already reduced mod 2^256, MSB
// first) right-aligned into a 32-byte word. v may be shorter than 32 bytes.
func StaticUint256(v []byte) Arg {
	var w [32]byte
	if len(v) > 32 {
		v = v[len(v)-32:]
	}
	copy(w[32-len(v):], v)
	return Arg{static: w}
}

// DynBytes wraps a dynamic `bytes`/`string` value: a 32-byte length word
// followed by the raw data, zero-padded up to a 32-byte boundary. Solidity
// abi.encode uses the identical layout for `string` (UTF-8 bytes) and
// `bytes`, so one constructor covers both leaf tags (string literals) and
// mint/redeem proof payloads (bytes).
func DynBytes(data []byte) Arg {
	var lenWord [32]byte
	binary.BigEndian.PutUint64(lenWord[24:], uint64(len(data)))
	tail := make([]byte, 0, 32+ceil32(len(data)))
	tail = append(tail, lenWord[:]...)
	tail = append(tail, data...)
	if pad := ceil32(len(data)) - len(data); pad > 0 {
		tail = append(tail, make([]byte, pad)...)
	}
	return Arg{dynamic: true, tail: tail}
}

// DynBytes32Array wraps a dynamic `bytes32[]` value: a 32-byte length word
// followed by each element as a 32-byte word (bytes32 elements need no
// padding — they already are word-sized).
func DynBytes32Array(items [][32]byte) Arg {
	var lenWord [32]byte
	binary.BigEndian.PutUint64(lenWord[24:], uint64(len(items)))
	tail := make([]byte, 0, 32+32*len(items))
	tail = append(tail, lenWord[:]...)
	for _, it := range items {
		tail = append(tail, it[:]...)
	}
	return Arg{dynamic: true, tail: tail}
}

// EncodeTuple ABI-encodes args as Solidity's abi.encode(...) would: a head of
// one 32-byte word per argument (static args inline; dynamic args hold a
// byte-offset into the tail), followed by the tail — each dynamic arg's
// already-built tail bytes, concatenated in argument order. This is the exact
// layout `abi.decode` on the Solidity side expects, and matches
// `EthereumWBTXEVXVerifier.depositLeaf`/`payoutLeaf` (single dynamic string
// tag) and the mint/redeem proof blobs (one dynamic bytes32[] each).
func EncodeTuple(args []Arg) []byte {
	headLen := 32 * len(args)
	head := make([]byte, 0, headLen)
	tail := make([]byte, 0, 64)
	for _, a := range args {
		if !a.dynamic {
			head = append(head, a.static[:]...)
			continue
		}
		var offset [32]byte
		binary.BigEndian.PutUint64(offset[24:], uint64(headLen+len(tail)))
		head = append(head, offset[:]...)
		tail = append(tail, a.tail...)
	}
	return append(head, tail...)
}

// EncodeCall prepends a 4-byte function selector to EncodeTuple(args) — the
// full calldata for a state-changing/view call.
func EncodeCall(selector [4]byte, args []Arg) []byte {
	out := make([]byte, 0, 4+32*len(args))
	out = append(out, selector[:]...)
	out = append(out, EncodeTuple(args)...)
	return out
}

func ceil32(n int) int { return (n + 31) / 32 * 32 }
