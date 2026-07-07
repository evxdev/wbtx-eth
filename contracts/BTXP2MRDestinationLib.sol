// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title BTXP2MRDestinationLib
/// @notice ETH-WBTX-R5 (post-quantum): validates that a bridge redeem
///         destination is a BTX P2MR (Pay-to-Merkle-Root, witness v2)
///         scriptPubKey — the post-quantum output type on the BTX side of this
///         PQ->legacy bridge. Legacy secp256k1 scripts (P2PKH/P2SH/P2WPKH/
///         P2WSH) and Schnorr P2TR are intentionally REJECTED: paying a redeem
///         to a non-PQ output would defeat the bridge's post-quantum custody.
/// @dev A P2MR scriptPubKey is exactly `OP_2 (0x52) PUSH32 (0x20) <32-byte
///      merkle root>` = 34 bytes (BTX addresstype.cpp GetScriptForDestination
///      for WitnessV2P2MR; WITNESS_V2_P2MR_SIZE == 32).
library BTXP2MRDestinationLib {
    uint256 internal constant P2MR_SPK_LEN = 34;
    uint8 internal constant OP_2 = 0x52;
    uint8 internal constant PUSH_32 = 0x20;

    function validate(bytes calldata dest) internal pure returns (bool) {
        if (dest.length != P2MR_SPK_LEN) return false;
        if (uint8(dest[0]) != OP_2) return false;
        if (uint8(dest[1]) != PUSH_32) return false;
        // Reject an all-zero merkle root (unspendable dust-trap).
        for (uint256 i = 2; i < P2MR_SPK_LEN; i++) {
            if (dest[i] != 0) return true;
        }
        return false;
    }
}
