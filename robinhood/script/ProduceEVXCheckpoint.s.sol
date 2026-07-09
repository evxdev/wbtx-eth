// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script } from "forge-std/Script.sol";
import { console } from "forge-std/console.sol";
import { EVXValidatorLightClient } from "../contracts/verifiers/EVXValidatorLightClient.sol";

/// @title ProduceEVXCheckpoint
/// @notice Submits an EVX_LC checkpoint (height + Merkle root) signed by the
///         configured local validator keys. If no
///         `RH_WBTX_CHECKPOINT_SIGNER_KEY_N` values are supplied, it falls
///         back to the deterministic dev keys used by SmokeRobinhoodWBTX.
/// @dev This exists so the Go proof-producer (services/
///      proof-producer) never has to implement ECDSA signing itself (its
///      go.mod deliberately carries no dependency beyond golang.org/x/crypto)
///      — the producer computes the checkpoint's root+height, and this forge
///      script (reusing forge-std's vm.sign, exactly like SmokeRobinhoodWBTX)
///      is what actually authorizes it on-chain. This is a DEV-ONLY helper:
///      a real deployment's validators sign checkpoints off-chain with their
///      own bonded keys, never via a script holding hardcoded private keys.
contract ProduceEVXCheckpoint is Script {
    function run() external {
        EVXValidatorLightClient lightClient = EVXValidatorLightClient(vm.envAddress("RH_WBTX_EVX_LC"));
        uint64 height = uint64(vm.envUint("RH_WBTX_CHECKPOINT_HEIGHT"));
        bytes32 root = vm.envBytes32("RH_WBTX_CHECKPOINT_ROOT");
        uint256 signerCount = vm.envOr("RH_WBTX_CHECKPOINT_SIGNERS", uint256(3));

        bytes32 digest = lightClient.checkpointDigest(height, root);
        bytes[] memory sigs = _evxValidatorProof(digest, signerCount);

        vm.startBroadcast();
        lightClient.submitCheckpoint(height, root, sigs);
        vm.stopBroadcast();

        console.log("EVXCheckpointSubmitted height", height);
        console.log("EVXCheckpointSubmitted root");
        console.logBytes32(root);
    }

    /// @dev Uses explicit RH_WBTX_CHECKPOINT_SIGNER_KEY_N values when set, or
    ///      the legacy 4 dev keys otherwise, then sorts by recovered signer
    ///      address because EVXValidatorLightClient requires strict ordering.
    function _evxValidatorProof(bytes32 digest, uint256 n) internal view returns (bytes[] memory) {
        uint256[] memory pks = new uint256[](4);
        pks[0] = _checkpointSignerKey(0);
        pks[1] = _checkpointSignerKey(1);
        pks[2] = _checkpointSignerKey(2);
        pks[3] = _checkpointSignerKey(3);
        address[] memory addrs = new address[](4);
        for (uint256 i = 0; i < 4; i++) {
            addrs[i] = vm.addr(pks[i]);
        }
        for (uint256 i = 0; i < 4; i++) {
            for (uint256 j = i + 1; j < 4; j++) {
                if (addrs[j] < addrs[i]) {
                    (addrs[i], addrs[j]) = (addrs[j], addrs[i]);
                    (pks[i], pks[j]) = (pks[j], pks[i]);
                }
            }
        }
        bytes[] memory sigs = new bytes[](n);
        for (uint256 i = 0; i < n; i++) {
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(pks[i], digest);
            sigs[i] = abi.encodePacked(r, s, v);
        }
        return sigs;
    }

    function _checkpointSignerKey(uint256 index) internal view returns (uint256) {
        string memory envName = string.concat("RH_WBTX_CHECKPOINT_SIGNER_KEY_", vm.toString(index));
        return
            vm.envOr(
                envName, uint256(keccak256(abi.encodePacked("rh-wbtx-dev-evx-validator-", vm.toString(index + 1))))
            );
    }
}
