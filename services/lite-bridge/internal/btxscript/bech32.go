// Package btxscript encodes a BTX P2MR scriptPubKey (0x52 0x20 <32-byte
// root> -- witness version 2, a 32-byte witness program) as a spendable
// bech32m segwit address, so B4 (lite-btx-releaser) can pay a redeem's raw
// destination script via the SAME createrawtransaction({address: amount})
// -> fundrawtransaction -> signrawtransactionwithwallet -> sendrawtransaction
// flow services/bridge-relayer/internal/emergency/disbursal.go already uses
// (stable btxd/Bitcoin-Core-compatible RPC only accepts an address or an
// OP_RETURN "data" output -- there is no raw-scriptPubKey output field).
//
// This is a from-scratch, stdlib-only implementation of BIP-173 (bech32,
// witness v0) / BIP-350 (bech32m, witness v1+) segwit address encoding --
// deterministic, no external dependency, and the witness-v2 case
// (BTX P2MR) uses the bech32m checksum constant per BIP-350.
package btxscript

import (
	"fmt"
	"strings"
)

const bech32Charset = "qpzry9x8gf2tvdw0s3jn54khce6mua7l"

// bech32mConst is the BIP-350 bech32m checksum XOR constant (differs from
// bech32's 1, used only for witness version 0).
const bech32mConst = 0x2bc830a3

func bech32Polymod(values []int) int {
	generators := [5]int{0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3}
	chk := 1
	for _, v := range values {
		top := chk >> 25
		chk = (chk&0x1ffffff)<<5 ^ v
		for i := 0; i < 5; i++ {
			if (top>>uint(i))&1 == 1 {
				chk ^= generators[i]
			}
		}
	}
	return chk
}

func bech32HRPExpand(hrp string) []int {
	out := make([]int, 0, len(hrp)*2+1)
	for _, c := range hrp {
		out = append(out, int(c)>>5)
	}
	out = append(out, 0)
	for _, c := range hrp {
		out = append(out, int(c)&31)
	}
	return out
}

func bech32CreateChecksum(hrp string, data []int, isBech32m bool) []int {
	constant := 1
	if isBech32m {
		constant = bech32mConst
	}
	values := append(bech32HRPExpand(hrp), data...)
	values = append(values, 0, 0, 0, 0, 0, 0)
	mod := bech32Polymod(values) ^ constant
	out := make([]int, 6)
	for i := 0; i < 6; i++ {
		out[i] = (mod >> uint(5*(5-i))) & 31
	}
	return out
}

// convertBits regroups a slice of `fromBits`-wide integers into
// `toBits`-wide integers (the 8-bit -> 5-bit repacking bech32 needs). pad
// controls whether a short trailing group is zero-padded (true, for
// encoding) or must have already been zero (false, for decoding).
func convertBits(data []byte, fromBits, toBits uint, pad bool) ([]int, error) {
	acc := 0
	bits := uint(0)
	var out []int
	maxv := (1 << toBits) - 1
	for _, b := range data {
		acc = (acc << fromBits) | int(b)
		bits += fromBits
		for bits >= toBits {
			bits -= toBits
			out = append(out, (acc>>bits)&maxv)
		}
	}
	if pad {
		if bits > 0 {
			out = append(out, (acc<<(toBits-bits))&maxv)
		}
	} else if bits >= fromBits || ((acc<<(toBits-bits))&maxv) != 0 {
		return nil, fmt.Errorf("btxscript: invalid padding in bit conversion")
	}
	return out, nil
}

// EncodeSegwitAddress encodes a segwit witness program (witnessVersion 0-16,
// program 2-40 bytes) as a bech32 (version 0) or bech32m (version 1+)
// address with the given human-readable prefix (e.g. "bc"/"tb"/"bcrt" for
// Bitcoin-compatible mainnet/testnet/regtest -- BTX reuses the same
// encoding, see internal/manifest's BTX.HRP field).
func EncodeSegwitAddress(hrp string, witnessVersion byte, program []byte) (string, error) {
	if witnessVersion > 16 {
		return "", fmt.Errorf("btxscript: witness version %d out of range 0-16", witnessVersion)
	}
	if len(program) < 2 || len(program) > 40 {
		return "", fmt.Errorf("btxscript: witness program length %d out of range 2-40", len(program))
	}
	converted, err := convertBits(program, 8, 5, true)
	if err != nil {
		return "", fmt.Errorf("btxscript: convert program bits: %w", err)
	}
	data := append([]int{int(witnessVersion)}, converted...)

	isBech32m := witnessVersion != 0
	checksum := bech32CreateChecksum(hrp, data, isBech32m)
	combined := append(data, checksum...)

	var sb strings.Builder
	sb.WriteString(hrp)
	sb.WriteString("1")
	for _, d := range combined {
		sb.WriteByte(bech32Charset[d])
	}
	return sb.String(), nil
}

// DecodeSegwitAddress reverses EncodeSegwitAddress: given a bech32/bech32m
// address, it returns the human-readable prefix, witness version, and
// witness program, verifying the checksum against whichever encoding
// (bech32 for witness v0, bech32m for v1+) the decoded witness version
// implies -- exactly as BIP-350 requires (a witness-v0 address MUST use
// plain bech32; a witness-v1+ address MUST use bech32m; using the wrong
// one is invalid even if the checksum "would" verify under the other
// constant).
func DecodeSegwitAddress(addr string) (hrp string, witnessVersion byte, program []byte, err error) {
	lower := strings.ToLower(addr)
	if lower != addr && strings.ToUpper(addr) != addr {
		return "", 0, nil, fmt.Errorf("btxscript: address must be all lowercase or all uppercase")
	}
	addr = lower
	sep := strings.LastIndexByte(addr, '1')
	if sep < 1 || sep+7 > len(addr) {
		return "", 0, nil, fmt.Errorf("btxscript: malformed address (no separator)")
	}
	hrp = addr[:sep]
	dataPart := addr[sep+1:]
	data := make([]int, len(dataPart))
	for i, c := range dataPart {
		idx := strings.IndexRune(bech32Charset, c)
		if idx < 0 {
			return "", 0, nil, fmt.Errorf("btxscript: invalid bech32 character %q", c)
		}
		data[i] = idx
	}
	if len(data) < 6 {
		return "", 0, nil, fmt.Errorf("btxscript: data too short for checksum")
	}
	payload := data[:len(data)-6]
	if len(payload) == 0 {
		return "", 0, nil, fmt.Errorf("btxscript: missing witness version")
	}
	wv := byte(payload[0])

	isBech32m := wv != 0
	if !verifyChecksum(hrp, data, isBech32m) {
		return "", 0, nil, fmt.Errorf("btxscript: checksum verification failed for witness version %d encoding", wv)
	}
	prog, err := convertBits(intsToBytes5(payload[1:]), 5, 8, false)
	if err != nil {
		return "", 0, nil, fmt.Errorf("btxscript: convert program bits: %w", err)
	}
	program = ints5ToBytes(prog)
	return hrp, wv, program, nil
}

func verifyChecksum(hrp string, data []int, isBech32m bool) bool {
	constant := 1
	if isBech32m {
		constant = bech32mConst
	}
	values := append(bech32HRPExpand(hrp), data...)
	return bech32Polymod(values) == constant
}

// intsToBytes5 packs 5-bit values (0-31) back into a []byte for
// convertBits' fromBits=5 input, one value per byte (convertBits reads the
// low `fromBits` bits of each input byte).
func intsToBytes5(vals []int) []byte {
	out := make([]byte, len(vals))
	for i, v := range vals {
		out[i] = byte(v)
	}
	return out
}

// ints5ToBytes converts convertBits' []int output (each 0-255) into
// []byte.
func ints5ToBytes(vals []int) []byte {
	out := make([]byte, len(vals))
	for i, v := range vals {
		out[i] = byte(v)
	}
	return out
}

// P2MRAddress encodes a BTX P2MR scriptPubKey (0x52 0x20 <32-byte root>,
// witness version 2) as its spendable bech32m address. Rejects anything
// that is not exactly that shape (mirrors the on-chain
// BTXP2MRDestinationLib / EthereumWBTXBridge.requestRedeem validation, so a
// script this package would refuse to encode could never have been a valid
// redeem destination in the first place).
func P2MRAddress(hrp string, script []byte) (string, error) {
	if len(script) != 34 {
		return "", fmt.Errorf("btxscript: P2MR script is %d bytes, want 34", len(script))
	}
	if script[0] != 0x52 || script[1] != 0x20 {
		return "", fmt.Errorf("btxscript: script is not BTX P2MR witness-v2 (0x52 0x20 prefix)")
	}
	program := script[2:]
	allZero := true
	for _, b := range program {
		if b != 0 {
			allZero = false
			break
		}
	}
	if allZero {
		return "", fmt.Errorf("btxscript: P2MR script has zero root")
	}
	return EncodeSegwitAddress(hrp, 2, program)
}
