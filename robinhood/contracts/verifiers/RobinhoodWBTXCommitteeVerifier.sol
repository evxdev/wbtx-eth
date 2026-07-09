// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    AccessControlDefaultAdminRules
} from "@openzeppelin/contracts/access/extensions/AccessControlDefaultAdminRules.sol";
import { ECDSA } from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import { IRobinhoodWBTXProofVerifier } from "../interfaces/IRobinhoodWBTXProofVerifier.sol";

/// @title RobinhoodWBTXCommitteeVerifier
/// @notice M-of-N ECDSA verifier for a phase-1 Robinhood Chain WBTX deployment. This is
///         an explicitly documented committee proof mode, not the final
///         trust-minimized BTX SPV/zk verifier.
contract RobinhoodWBTXCommitteeVerifier is IRobinhoodWBTXProofVerifier, AccessControlDefaultAdminRules {
    using ECDSA for bytes32;

    /// @notice RH-WBTX-R7: this verifier's trust class, checked by the bridge
    ///         against the required class of whatever proof mode it is
    ///         set/staged into.
    bytes32 public constant PROOF_TRUST_CLASS = keccak256("COMMITTEE");

    address[] private _signers;
    mapping(address => bool) public isSigner;
    uint256 public threshold;

    event SignersRotated(address[] signers, uint256 threshold);

    error BadThreshold();
    error DupOrZeroSigner();
    error TooManySigs();
    error NotOrdered();

    constructor(address admin, uint48 adminDelay, address[] memory signers_, uint256 threshold_)
        AccessControlDefaultAdminRules(adminDelay, admin)
    {
        _rotate(signers_, threshold_);
    }

    function rotateSigners(address[] calldata signers_, uint256 threshold_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _rotate(signers_, threshold_);
    }

    function signers() external view returns (address[] memory) {
        return _signers;
    }

    function verifyMint(bytes32 digest, bytes calldata proof) external view returns (bool) {
        return _verify(digest, proof);
    }

    function verifyRedeemFulfillment(bytes32 digest, bytes calldata proof) external view returns (bool) {
        return _verify(digest, proof);
    }

    function proofTrustClass() external pure returns (bytes32) {
        return PROOF_TRUST_CLASS;
    }

    function _verify(bytes32 digest, bytes calldata proof) private view returns (bool) {
        bytes[] memory sigs = abi.decode(proof, (bytes[]));
        if (sigs.length > _signers.length) revert TooManySigs();
        if (sigs.length < threshold) return false;
        address last = address(0);
        uint256 valid;
        for (uint256 i = 0; i < sigs.length; i++) {
            address signer = digest.recover(sigs[i]);
            if (signer <= last) revert NotOrdered();
            last = signer;
            if (isSigner[signer]) valid++;
        }
        return valid >= threshold;
    }

    function _rotate(address[] memory signers_, uint256 threshold_) private {
        if (threshold_ == 0 || threshold_ > signers_.length) revert BadThreshold();
        for (uint256 i = 0; i < _signers.length; i++) {
            isSigner[_signers[i]] = false;
        }
        delete _signers;
        for (uint256 i = 0; i < signers_.length; i++) {
            address signer = signers_[i];
            if (signer == address(0) || isSigner[signer]) revert DupOrZeroSigner();
            isSigner[signer] = true;
            _signers.push(signer);
        }
        threshold = threshold_;
        emit SignersRotated(signers_, threshold_);
    }
}
