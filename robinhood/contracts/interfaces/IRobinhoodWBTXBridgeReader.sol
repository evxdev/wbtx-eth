// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IRobinhoodWBTXBridgeReader
/// @notice Minimal read interface a proof verifier needs from RobinhoodWBTXBridge
///         to recompute digests and read redeem records. `MintParams` layout
///         MUST match `RobinhoodWBTXBridge.MintParams` exactly (ABI-compatible
///         field order/types); Solidity structs with identical layout decode
///         and encode identically across contract boundaries even when the
///         declared struct types differ.
interface IRobinhoodWBTXBridgeReader {
    struct MintParams {
        uint64 sourceChainId;
        bytes32 sourceTxid;
        uint32 sourceVout;
        address to;
        uint64 amountSat;
        uint64 expiry;
        uint256 destinationChainId;
        bytes32 proofMode;
    }

    function mintDigest(MintParams memory params) external view returns (bytes32);

    function token() external view returns (address);

    function bridgeId() external view returns (uint256);

    function btxChainId() external view returns (uint64);

    function verifiers(bytes32 proofMode) external view returns (address);

    function redeemFulfillmentDigest(uint256 redeemId, bytes32 btxTxid, uint32 vout, uint64 expiry, bytes32 proofMode)
        external
        view
        returns (bytes32);

    function redeems(uint256 redeemId)
        external
        view
        returns (
            address from,
            uint256 amountWbtx,
            uint64 amountSat,
            bytes32 destinationHash,
            uint64 requestedAt,
            uint64 refundAfter,
            bool fulfilled,
            bool refunded
        );
}
