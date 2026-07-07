// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IEthereumWBTXProofVerifier {
    /// @notice Verify a bridge mint digest. Implementations may be committee,
    ///         light-client, zk, or other explicitly documented proof modes.
    function verifyMint(bytes32 digest, bytes calldata proof) external view returns (bool);

    /// @notice Verify a bridge redeem fulfillment digest. Implementations should
    ///         bind the source payout object, requester, destination hash, amount,
    ///         bridge id, token, verifier, chain ids, and expiry.
    function verifyRedeemFulfillment(bytes32 digest, bytes calldata proof) external view returns (bool);

    /// @notice ETH-WBTX-R7: a static tag identifying this verifier's trust
    ///         class. The bridge pins a required class per proof mode when a
    ///         verifier is set/staged, so a wrong or wrongly-typed contract
    ///         cannot be selected for a mode it was never designed to secure.
    function proofTrustClass() external view returns (bytes32);
}
