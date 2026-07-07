// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {EthereumWBTXCommitteeVerifier} from "../contracts/verifiers/EthereumWBTXCommitteeVerifier.sol";

contract EthereumWBTXCommitteeVerifierTest is Test {
    using RecoverHelper for bytes32;

    EthereumWBTXCommitteeVerifier internal verifier;

    uint256 internal pk1 = 0x111;
    uint256 internal pk2 = 0x222;
    uint256 internal pk3 = 0x333;
    bytes32 internal digest = keccak256("digest");

    function setUp() public {
        address[] memory signers = new address[](3);
        signers[0] = vm.addr(pk1);
        signers[1] = vm.addr(pk2);
        signers[2] = vm.addr(pk3);
        _sort(signers);
        verifier = new EthereumWBTXCommitteeVerifier(address(this), 0, signers, 2);
    }

    function test_thresholdSignaturesVerify() public view {
        bytes memory proof = _proof(2);
        assertTrue(verifier.verifyMint(digest, proof));
        assertTrue(verifier.verifyRedeemFulfillment(digest, proof));
    }

    function test_belowThresholdReturnsFalse() public view {
        bytes memory proof = _proof(1);
        assertFalse(verifier.verifyMint(digest, proof));
    }

    function test_nonSignerThresholdProofReturnsFalse() public view {
        bytes[] memory sigs = new bytes[](2);
        sigs[0] = _sig(0x444);
        sigs[1] = _sig(0x555);
        _sortSigsBySigner(sigs);

        assertFalse(verifier.verifyMint(digest, abi.encode(sigs)));
    }

    function test_rotateSignersClearsOldSetAndRequiresAdmin() public {
        address[] memory replacement = new address[](2);
        replacement[0] = vm.addr(0x444);
        replacement[1] = vm.addr(0x555);
        _sort(replacement);

        vm.prank(address(0xBEEF));
        vm.expectRevert();
        verifier.rotateSigners(replacement, 2);

        verifier.rotateSigners(replacement, 2);
        assertFalse(verifier.isSigner(vm.addr(pk1)));
        assertTrue(verifier.isSigner(replacement[0]));
        assertTrue(verifier.isSigner(replacement[1]));
        assertEq(verifier.threshold(), 2);

        assertFalse(verifier.verifyMint(digest, _proof(2)));
    }

    function test_unorderedSignaturesRevert() public {
        bytes[] memory sigs = new bytes[](2);
        sigs[0] = _sig(pk3);
        sigs[1] = _sig(pk1);
        vm.expectRevert(EthereumWBTXCommitteeVerifier.NotOrdered.selector);
        verifier.verifyMint(digest, abi.encode(sigs));
    }

    function test_duplicateSignerReverts() public {
        bytes[] memory sigs = new bytes[](2);
        sigs[0] = _sig(pk1);
        sigs[1] = _sig(pk1);
        vm.expectRevert(EthereumWBTXCommitteeVerifier.NotOrdered.selector);
        verifier.verifyMint(digest, abi.encode(sigs));
    }

    function _proof(uint256 n) internal view returns (bytes memory) {
        bytes[] memory sigs = new bytes[](n);
        uint256[] memory pks = new uint256[](3);
        pks[0] = pk1;
        pks[1] = pk2;
        pks[2] = pk3;
        address[] memory addrs = new address[](3);
        for (uint256 i = 0; i < 3; i++) addrs[i] = vm.addr(pks[i]);
        for (uint256 i = 0; i < 3; i++) {
            for (uint256 j = i + 1; j < 3; j++) {
                if (addrs[j] < addrs[i]) {
                    (addrs[i], addrs[j]) = (addrs[j], addrs[i]);
                    (pks[i], pks[j]) = (pks[j], pks[i]);
                }
            }
        }
        for (uint256 i = 0; i < n; i++) sigs[i] = _sig(pks[i]);
        return abi.encode(sigs);
    }

    function _sig(uint256 pk) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _sort(address[] memory addrs) internal pure {
        for (uint256 i = 0; i < addrs.length; i++) {
            for (uint256 j = i + 1; j < addrs.length; j++) {
                if (addrs[j] < addrs[i]) (addrs[i], addrs[j]) = (addrs[j], addrs[i]);
            }
        }
    }

    function _sortSigsBySigner(bytes[] memory sigs) internal view {
        for (uint256 i = 0; i < sigs.length; i++) {
            for (uint256 j = i + 1; j < sigs.length; j++) {
                if (digest.recoverSigner(sigs[j]) < digest.recoverSigner(sigs[i])) {
                    (sigs[i], sigs[j]) = (sigs[j], sigs[i]);
                }
            }
        }
    }
}

library RecoverHelper {
    function recoverSigner(bytes32 digest, bytes memory sig) internal pure returns (address signer) {
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := mload(add(sig, 0x20))
            s := mload(add(sig, 0x40))
            v := byte(0, mload(add(sig, 0x60)))
        }
        signer = ecrecover(digest, v, r, s);
    }
}
