// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { MerkleProof } from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import { IRobinhoodWBTXProofVerifier } from "../interfaces/IRobinhoodWBTXProofVerifier.sol";
import { IRobinhoodWBTXBridgeReader } from "../interfaces/IRobinhoodWBTXBridgeReader.sol";
import { EVXValidatorLightClient } from "./EVXValidatorLightClient.sol";

/// @title RobinhoodWBTXEVXVerifier
/// @notice Phase-2 Robinhood Chain WBTX proof verifier ("EVX_LC_V1"): binds a bridge
///         mint/redeem digest to a Merkle inclusion proof against an
///         EVXValidatorLightClient quorum-signed checkpoint root. See
///         EVXValidatorLightClient for why direct BTX SPV is rejected on
///         an EVM chain (Freivalds/matmul check is gas-infeasible).
contract RobinhoodWBTXEVXVerifier is IRobinhoodWBTXProofVerifier {
    bytes32 public constant PROOF_MODE_EVX_LC = keccak256("EVX_LC_V1");

    /// @notice RH-WBTX-R7: this verifier's trust class, checked by the bridge
    ///         against the required class of whatever proof mode it is
    ///         set/staged into.
    bytes32 public constant PROOF_TRUST_CLASS = keccak256("EVX_VALIDATOR_LC");

    IRobinhoodWBTXBridgeReader public immutable bridge;
    EVXValidatorLightClient public immutable lightClient;
    uint64 public immutable maxCheckpointAge;
    uint64 public immutable btxChainId;

    constructor(
        IRobinhoodWBTXBridgeReader bridge_,
        EVXValidatorLightClient lightClient_,
        uint64 maxCheckpointAge_,
        uint64 btxChainId_
    ) {
        bridge = bridge_;
        lightClient = lightClient_;
        maxCheckpointAge = maxCheckpointAge_;
        btxChainId = btxChainId_;
    }

    /// @notice `msg.sender == bridge` is required so this verifier cannot be
    ///         called directly as a signature oracle with foreign digests.
    function verifyMint(bytes32 digest, bytes calldata proof) external view returns (bool) {
        if (msg.sender != address(bridge)) return false;

        (IRobinhoodWBTXBridgeReader.MintParams memory p, uint64 checkpointHeight, bytes32[] memory merkleProof) =
            abi.decode(proof, (IRobinhoodWBTXBridgeReader.MintParams, uint64, bytes32[]));

        if (p.proofMode != PROOF_MODE_EVX_LC) return false;
        if (p.sourceChainId != btxChainId) return false;
        if (bridge.mintDigest(p) != digest) return false;

        bytes32 root = lightClient.checkpointRoot(checkpointHeight);
        if (root == bytes32(0)) return false;
        if (maxCheckpointAge != 0 && lightClient.checkpointAge(checkpointHeight) > maxCheckpointAge) return false;

        return MerkleProof.verify(merkleProof, root, depositLeaf(p));
    }

    function verifyRedeemFulfillment(bytes32 digest, bytes calldata proof) external view returns (bool) {
        if (msg.sender != address(bridge)) return false;

        (
            uint256 redeemId,
            bytes32 btxTxid,
            uint32 vout,
            uint64 expiry,
            uint64 checkpointHeight,
            bytes32[] memory merkleProof
        ) = abi.decode(proof, (uint256, bytes32, uint32, uint64, uint64, bytes32[]));

        if (bridge.redeemFulfillmentDigest(redeemId, btxTxid, vout, expiry, PROOF_MODE_EVX_LC) != digest) {
            return false;
        }

        (,, uint64 amountSat, bytes32 destinationHash,,,,) = bridge.redeems(redeemId);

        bytes32 root = lightClient.checkpointRoot(checkpointHeight);
        if (root == bytes32(0)) return false;
        if (maxCheckpointAge != 0 && lightClient.checkpointAge(checkpointHeight) > maxCheckpointAge) return false;

        return MerkleProof.verify(
            merkleProof, root, payoutLeaf(redeemId, btxTxid, vout, destinationHash, amountSat, PROOF_MODE_EVX_LC)
        );
    }

    function proofTrustClass() external pure returns (bytes32) {
        return PROOF_TRUST_CLASS;
    }

    /// @dev Scalar-argument overload so callers holding a bridge-declared
    ///      (rather than interface-declared) MintParams struct — a distinct
    ///      Solidity type even though the layout matches — can still reuse this
    ///      canonical leaf-hash implementation via its plain-value fields.
    function depositLeaf(
        uint64 sourceChainId,
        bytes32 sourceTxid,
        uint32 sourceVout,
        address to,
        uint64 amountSat,
        uint256 destinationChainId,
        bytes32 proofMode
    ) public view returns (bytes32) {
        return keccak256(
            abi.encode(
                "EVX_RH_WBTX_DEPOSIT_LEAF_V2",
                sourceChainId,
                sourceTxid,
                sourceVout,
                to,
                amountSat,
                destinationChainId,
                bridge.bridgeId(),
                address(bridge),
                bridge.token(),
                bridge.verifiers(proofMode),
                proofMode
            )
        );
    }

    function depositLeaf(IRobinhoodWBTXBridgeReader.MintParams memory p) public view returns (bytes32) {
        return depositLeaf(
            p.sourceChainId, p.sourceTxid, p.sourceVout, p.to, p.amountSat, p.destinationChainId, p.proofMode
        );
    }

    function payoutLeaf(
        uint256 redeemId,
        bytes32 btxTxid,
        uint32 vout,
        bytes32 destinationHash,
        uint64 amountSat,
        bytes32 proofMode
    ) public view returns (bytes32) {
        return keccak256(
            abi.encode(
                "EVX_RH_WBTX_PAYOUT_LEAF_V2",
                redeemId,
                btxTxid,
                vout,
                destinationHash,
                amountSat,
                bridge.btxChainId(),
                block.chainid,
                bridge.bridgeId(),
                address(bridge),
                bridge.token(),
                bridge.verifiers(proofMode),
                proofMode
            )
        );
    }
}
