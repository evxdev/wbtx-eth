package validator

import (
	"github.com/evx/eth-wbtx-proof-producer/pkg/leaf"
)

// EIP-712 constants matching
// contracts/verifiers/EVXValidatorLightClient.sol EXACTLY
// (name/version in the EIP712(...) base constructor call, and
// CHECKPOINT_TYPEHASH): a validator signature that does not verify against
// this contract's own checkpointDigest/_hashTypedDataV4 would be rejected
// by submitCheckpoint, so this MUST byte-match the Solidity source.
var (
	eip712DomainTypeHash = leaf.Keccak256([]byte("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"))
	checkpointTypeHash   = leaf.Keccak256([]byte("EVXCheckpoint(uint64 evxChainId,uint64 setId,uint64 height,bytes32 commitmentRoot)"))
	nameHash             = leaf.Keccak256([]byte("EVXValidatorLightClient"))
	versionHash          = leaf.Keccak256([]byte("1"))
)

// CheckpointDigest reproduces
// EVXValidatorLightClient.checkpointDigest(height, commitmentRoot) exactly:
// an EIP-712 typed-data digest over EVXCheckpoint{evxChainId, setId, height,
// commitmentRoot}, domain-separated by (name="EVXValidatorLightClient",
// version="1", chainId=ethereumChainID, verifyingContract=lightClientAddress).
func CheckpointDigest(ethereumChainID uint64, lightClientAddress [20]byte, evxChainID, setID, height uint64, commitmentRoot [32]byte) [32]byte {
	domainSeparator := leaf.Keccak256(leaf.EncodeTuple([]leaf.Arg{
		leaf.StaticBytes32(eip712DomainTypeHash),
		leaf.StaticBytes32(nameHash),
		leaf.StaticBytes32(versionHash),
		leaf.StaticUint64(ethereumChainID),
		leaf.StaticAddress(lightClientAddress),
	}))
	structHash := leaf.Keccak256(leaf.EncodeTuple([]leaf.Arg{
		leaf.StaticBytes32(checkpointTypeHash),
		leaf.StaticUint64(evxChainID),
		leaf.StaticUint64(setID),
		leaf.StaticUint64(height),
		leaf.StaticBytes32(commitmentRoot),
	}))
	return leaf.Keccak256([]byte{0x19, 0x01}, domainSeparator[:], structHash[:])
}
