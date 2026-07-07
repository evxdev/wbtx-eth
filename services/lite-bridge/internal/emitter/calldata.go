package emitter

import (
	"encoding/binary"

	"github.com/evx/eth-wbtx-proof-producer/pkg/leaf"
)

// submitCheckpointSelector is keccak256("submitCheckpoint(uint64,bytes32,bytes[])")[:4]
// -- EVXValidatorLightClient.sol's exact function signature
// (`function submitCheckpoint(uint64 height, bytes32 commitmentRoot,
// bytes[] calldata sigs) external`).
var submitCheckpointSelector = leaf.Selector("submitCheckpoint(uint64,bytes32,bytes[])")

// EncodeSubmitCheckpointCalldata ABI-encodes the full calldata for
// EVXValidatorLightClient.submitCheckpoint(height, commitmentRoot, sigs).
//
// submitCheckpoint has exactly one dynamic parameter (sigs, the last one),
// so the standard ABI head/tail split is: head = [height, commitmentRoot,
// offset-to-sigs-tail], tail = the bytes[] encoding of sigs. pkg/leaf's
// EncodeTuple only exposes DynBytes/DynBytes32Array as dynamic-argument
// constructors (no bytes[]-of-dynamic-bytes helper), so this one-off
// encoding is hand-built here rather than extending that already-tested,
// narrowly-scoped package for a single call site.
func EncodeSubmitCheckpointCalldata(height uint64, commitmentRoot [32]byte, sigs [][]byte) []byte {
	head := make([]byte, 0, 96)
	head = append(head, word64(height)...)
	head = append(head, commitmentRoot[:]...)
	head = append(head, word64(96)...) // offset to sigs' tail: 3 head words * 32
	tail := encodeBytesArray(sigs)

	out := make([]byte, 0, 4+len(head)+len(tail))
	out = append(out, submitCheckpointSelector[:]...)
	out = append(out, head...)
	out = append(out, tail...)
	return out
}

// encodeBytesArray ABI-encodes a `bytes[]` value: length word, then one
// offset word per element (each relative to the position right after the
// last offset word, i.e. the start of this array's own tail region), then
// each element's own length-prefixed, 32-byte-padded bytes encoding, in
// order -- the standard "dynamic array of a dynamic type" ABI rule.
func encodeBytesArray(items [][]byte) []byte {
	n := len(items)
	headLen := 32 * n
	heads := make([]byte, 0, headLen)
	var tails []byte
	offset := headLen
	for _, item := range items {
		heads = append(heads, word64(uint64(offset))...)
		t := encodeBytesTail(item)
		tails = append(tails, t...)
		offset += len(t)
	}
	out := make([]byte, 0, 32+len(heads)+len(tails))
	out = append(out, word64(uint64(n))...)
	out = append(out, heads...)
	out = append(out, tails...)
	return out
}

// encodeBytesTail is one `bytes` value's own encoding: a 32-byte length
// word followed by the raw bytes, zero-padded to a 32-byte boundary --
// identical layout to pkg/leaf.DynBytes's tail (that field is unexported,
// so this is reimplemented locally for this one-off).
func encodeBytesTail(data []byte) []byte {
	out := make([]byte, 0, 32+ceil32(len(data)))
	out = append(out, word64(uint64(len(data)))...)
	out = append(out, data...)
	if pad := ceil32(len(data)) - len(data); pad > 0 {
		out = append(out, make([]byte, pad)...)
	}
	return out
}

func word64(v uint64) []byte {
	w := make([]byte, 32)
	binary.BigEndian.PutUint64(w[24:], v)
	return w
}

func ceil32(n int) int { return (n + 31) / 32 * 32 }
