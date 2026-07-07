package proof

import (
	"encoding/hex"
	"fmt"
	"strings"

	"github.com/evx/eth-wbtx-proof-producer/pkg/leaf"
)

// mintSelector / fulfillRedeemSelector / latestHeightSelector are
// keccak256(signature)[:4] for EthereumWBTXBridge.mint / fulfillRedeem, and
// EVXValidatorLightClient.latestHeight() (contracts/...).
// MintParams is a plain tuple of 8 static fields, so its canonical ABI type
// signature is the parenthesized list of those field types.
//
// Submitting the quorum-signed checkpoint itself
// (EVXValidatorLightClient.submitCheckpoint) is deliberately NOT built here:
// it requires ECDSA-signing an EIP-712 digest, which this module does not
// implement (no dependency beyond golang.org/x/crypto — see go.mod). The
// simulator's production-proof lane instead submits checkpoints via the
// ProduceEVXCheckpoint.s.sol forge helper, reusing forge-std's vm.sign with
// the same dev EVX validator keys SmokeEthereumWBTX.s.sol uses.
var (
	mintSelector           = leaf.Selector("mint((uint64,bytes32,uint32,address,uint64,uint64,uint256,bytes32),bytes)")
	fulfillRedeemSelector  = leaf.Selector("fulfillRedeem(uint256,bytes32,uint32,uint64,bytes32,bytes)")
	latestHeightSelector   = leaf.Selector("latestHeight()")
	bridgeIDSelector       = leaf.Selector("bridgeId()")
	btxChainIDSelector     = leaf.Selector("btxChainId()")
	tokenSelector          = leaf.Selector("token()")
	verifiersSelector      = leaf.Selector("verifiers(bytes32)")
	verifierBridgeSelector = leaf.Selector("bridge()")
	lightClientSelector    = leaf.Selector("lightClient()")
	checkpointRootSelector = leaf.Selector("checkpointRoot(uint64)")
)

// MintParams mirrors EthereumWBTXBridge.MintParams exactly (field order and
// widths matter — this is what gets ABI-encoded).
type MintParams struct {
	SourceChainID      uint64
	SourceTxid         [32]byte
	SourceVout         uint32
	To                 [20]byte
	AmountSat          uint64
	Expiry             uint64
	DestinationChainID uint64 // uint256 on-chain; producer only ever targets chain ids that fit uint64
	ProofMode          [32]byte
}

func (p MintParams) fields() []leaf.Arg {
	return []leaf.Arg{
		leaf.StaticUint64(p.SourceChainID),
		leaf.StaticBytes32(p.SourceTxid),
		leaf.StaticUint32(p.SourceVout),
		leaf.StaticAddress(p.To),
		leaf.StaticUint64(p.AmountSat),
		leaf.StaticUint64(p.Expiry),
		leaf.StaticUint64(p.DestinationChainID),
		leaf.StaticBytes32(p.ProofMode),
	}
}

// EncodeMintProof ABI-encodes the `proof` bytes EthereumWBTXEVXVerifier.verifyMint
// leaf.decodes: (MintParams, uint64 checkpointHeight, bytes32[] merkleProof).
func EncodeMintProof(p MintParams, checkpointHeight uint64, merkleProof [][32]byte) []byte {
	args := append(p.fields(), leaf.StaticUint64(checkpointHeight), leaf.DynBytes32Array(merkleProof))
	return leaf.EncodeTuple(args)
}

// EncodeMintCalldata ABI-encodes the full calldata for
// EthereumWBTXBridge.mint(MintParams, bytes proof).
func EncodeMintCalldata(p MintParams, checkpointHeight uint64, merkleProof [][32]byte) []byte {
	proof := EncodeMintProof(p, checkpointHeight, merkleProof)
	args := append(p.fields(), leaf.DynBytes(proof))
	return leaf.EncodeCall(mintSelector, args)
}

// EncodeRedeemFulfillmentProof ABI-encodes the `proof` bytes
// EthereumWBTXEVXVerifier.verifyRedeemFulfillment leaf.decodes: (uint256 redeemId,
// bytes32 btxTxid, uint32 vout, uint64 expiry, uint64 checkpointHeight, bytes32[] merkleProof).
func EncodeRedeemFulfillmentProof(
	redeemID uint64, btxTxid [32]byte, vout uint32, expiry uint64, checkpointHeight uint64, merkleProof [][32]byte,
) []byte {
	return leaf.EncodeTuple([]leaf.Arg{
		leaf.StaticUint64(redeemID),
		leaf.StaticBytes32(btxTxid),
		leaf.StaticUint32(vout),
		leaf.StaticUint64(expiry),
		leaf.StaticUint64(checkpointHeight),
		leaf.DynBytes32Array(merkleProof),
	})
}

// EncodeFulfillRedeemCalldata ABI-encodes the full calldata for
// EthereumWBTXBridge.fulfillRedeem(uint256 redeemId, bytes32 btxTxid, uint32 vout,
// uint64 expiry, bytes32 proofMode, bytes proof).
func EncodeFulfillRedeemCalldata(
	redeemID uint64, btxTxid [32]byte, vout uint32, expiry uint64, proofMode [32]byte,
	checkpointHeight uint64, merkleProof [][32]byte,
) []byte {
	proof := EncodeRedeemFulfillmentProof(redeemID, btxTxid, vout, expiry, checkpointHeight, merkleProof)
	return leaf.EncodeCall(fulfillRedeemSelector, []leaf.Arg{
		leaf.StaticUint64(redeemID),
		leaf.StaticBytes32(btxTxid),
		leaf.StaticUint32(vout),
		leaf.StaticUint64(expiry),
		leaf.StaticBytes32(proofMode),
		leaf.DynBytes(proof),
	})
}

// EncodeLatestHeightCall ABI-encodes EVXValidatorLightClient.latestHeight()
// (a zero-arg view), used by the CLI to fetch the next checkpoint height.
func EncodeLatestHeightCall() []byte { return leaf.EncodeCall(latestHeightSelector, nil) }

func EncodeBridgeIDCall() []byte { return leaf.EncodeCall(bridgeIDSelector, nil) }

func EncodeBtxChainIDCall() []byte { return leaf.EncodeCall(btxChainIDSelector, nil) }

func EncodeTokenCall() []byte { return leaf.EncodeCall(tokenSelector, nil) }

func EncodeVerifierCall(proofMode [32]byte) []byte {
	return leaf.EncodeCall(verifiersSelector, []leaf.Arg{leaf.StaticBytes32(proofMode)})
}

func EncodeVerifierBridgeCall() []byte { return leaf.EncodeCall(verifierBridgeSelector, nil) }

func EncodeLightClientCall() []byte { return leaf.EncodeCall(lightClientSelector, nil) }

func EncodeCheckpointRootCall(height uint64) []byte {
	return leaf.EncodeCall(checkpointRootSelector, []leaf.Arg{leaf.StaticUint64(height)})
}

// parseBytes32 decodes a "0x"-prefixed or bare 64-hex-char string.
func parseBytes32(s string) ([32]byte, error) {
	var out [32]byte
	b, err := decodeFixedHex(s, 32)
	if err != nil {
		return out, err
	}
	copy(out[:], b)
	return out, nil
}

// parseAddress decodes a "0x"-prefixed or bare 40-hex-char string.
func parseAddress(s string) ([20]byte, error) {
	var out [20]byte
	b, err := decodeFixedHex(s, 20)
	if err != nil {
		return out, err
	}
	copy(out[:], b)
	return out, nil
}

func decodeFixedHex(s string, wantLen int) ([]byte, error) {
	s = strings.TrimPrefix(s, "0x")
	s = strings.TrimPrefix(s, "0X")
	b, err := hex.DecodeString(s)
	if err != nil {
		return nil, fmt.Errorf("decode hex %q: %w", s, err)
	}
	if len(b) != wantLen {
		return nil, fmt.Errorf("hex %q decodes to %d bytes, want %d", s, len(b), wantLen)
	}
	return b, nil
}
