package leaf

// DepositLeafTag / PayoutLeafTag are the exact string literals
// EthereumWBTXEVXVerifier.sol hashes as the first (dynamic) abi.encode
// argument of depositLeaf/payoutLeaf. They MUST byte-match the Solidity
// source (contracts/verifiers/EthereumWBTXEVXVerifier.sol)
// or every leaf this package produces would silently diverge from what the
// on-chain verifier recomputes.
const (
	DepositLeafTag = "EVX_ETH_WBTX_DEPOSIT_LEAF_V2"
	PayoutLeafTag  = "EVX_ETH_WBTX_PAYOUT_LEAF_V2"
)

// DepositLeaf reproduces EthereumWBTXEVXVerifier.depositLeaf:
//
//	keccak256(abi.encode("EVX_ETH_WBTX_DEPOSIT_LEAF_V2", sourceChainId, sourceTxid, sourceVout, to, amountSat,
//	    destinationChainId, bridgeId, bridge, token, verifier, proofMode))
func DepositLeaf(
	sourceChainID uint64,
	sourceTxid [32]byte,
	sourceVout uint32,
	to [20]byte,
	amountSat uint64,
	destinationChainID uint64,
	bridgeID uint64,
	bridge [20]byte,
	token [20]byte,
	verifier [20]byte,
	proofMode [32]byte,
) [32]byte {
	enc := EncodeTuple([]Arg{
		DynBytes([]byte(DepositLeafTag)),
		StaticUint64(sourceChainID),
		StaticBytes32(sourceTxid),
		StaticUint32(sourceVout),
		StaticAddress(to),
		StaticUint64(amountSat),
		StaticUint64(destinationChainID),
		StaticUint64(bridgeID),
		StaticAddress(bridge),
		StaticAddress(token),
		StaticAddress(verifier),
		StaticBytes32(proofMode),
	})
	return Keccak256(enc)
}

// PayoutLeaf reproduces EthereumWBTXEVXVerifier.payoutLeaf:
//
//	keccak256(abi.encode("EVX_ETH_WBTX_PAYOUT_LEAF_V2", redeemId, btxTxid, vout, destinationHash, amountSat,
//	    btxChainId, destinationChainId, bridgeId, bridge, token, verifier, proofMode))
func PayoutLeaf(
	redeemID uint64,
	btxTxid [32]byte,
	vout uint32,
	destinationHash [32]byte,
	amountSat uint64,
	btxChainID uint64,
	destinationChainID uint64,
	bridgeID uint64,
	bridge [20]byte,
	token [20]byte,
	verifier [20]byte,
	proofMode [32]byte,
) [32]byte {
	enc := EncodeTuple([]Arg{
		DynBytes([]byte(PayoutLeafTag)),
		StaticUint64(redeemID),
		StaticBytes32(btxTxid),
		StaticUint32(vout),
		StaticBytes32(destinationHash),
		StaticUint64(amountSat),
		StaticUint64(btxChainID),
		StaticUint64(destinationChainID),
		StaticUint64(bridgeID),
		StaticAddress(bridge),
		StaticAddress(token),
		StaticAddress(verifier),
		StaticBytes32(proofMode),
	})
	return Keccak256(enc)
}
