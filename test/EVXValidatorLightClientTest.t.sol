// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {EVXValidatorLightClient} from "../contracts/verifiers/EVXValidatorLightClient.sol";

contract EVXValidatorLightClientTest is Test {
    EVXValidatorLightClient internal lc;

    address internal admin = address(0xA11CE);

    uint64 internal constant EVX_CHAIN_ID = 94212;
    uint64 internal constant INITIAL_SET_ID = 1;

    uint256[] internal pks;
    address[] internal addrs;

    function setUp() public {
        (pks, addrs) = _validatorSet(4, "v");
        lc = new EVXValidatorLightClient(admin, 0, EVX_CHAIN_ID, INITIAL_SET_ID, addrs, 1);
    }

    // ---------------------------------------------------------------------
    // Quorum boundary
    // ---------------------------------------------------------------------

    function test_quorumIsThreeOfFourAndExactQuorumSigsAccepted() public {
        assertEq(lc.quorum(), 3);

        bytes32 root = keccak256("checkpoint-root-1");
        bytes[] memory sigs = _sign(lc.checkpointDigest(1, root), 3);

        lc.submitCheckpoint(1, root, sigs);

        assertEq(lc.latestHeight(), 1);
        assertEq(lc.checkpointRoot(1), root);
    }

    function test_belowQuorumReverts_stateUnchanged() public {
        bytes32 root = keccak256("checkpoint-root-2");
        bytes[] memory sigs = _sign(lc.checkpointDigest(1, root), 2);

        vm.expectRevert(EVXValidatorLightClient.QuorumNotMet.selector);
        lc.submitCheckpoint(1, root, sigs);

        assertEq(lc.latestHeight(), 0);
        assertEq(lc.checkpointRoot(1), bytes32(0));
    }

    function test_nonValidatorSignatureDoesNotCountTowardQuorum_stateUnchanged() public {
        bytes32 root = keccak256("checkpoint-root-3");
        // Two real validators plus one signature from a non-validator key; the
        // non-validator signature does not count, so only 2 of 3 are valid.
        (uint256[] memory foreignPks,) = _validatorSet(1, "foreign");
        uint256[] memory mixedPks = new uint256[](3);
        mixedPks[0] = pks[0];
        mixedPks[1] = pks[1];
        mixedPks[2] = foreignPks[0];
        bytes32 digest = lc.checkpointDigest(1, root);
        bytes[] memory sigs = _signSorted(digest, mixedPks);

        vm.expectRevert(EVXValidatorLightClient.QuorumNotMet.selector);
        lc.submitCheckpoint(1, root, sigs);

        assertEq(lc.latestHeight(), 0);
    }

    function test_duplicateOrUnsortedSignerReverts() public {
        bytes32 root = keccak256("checkpoint-root-4");
        bytes32 digest = lc.checkpointDigest(1, root);

        // Unsorted: signer[1] then signer[0].
        bytes[] memory unsorted = new bytes[](2);
        unsorted[0] = _sig(_pkFor(addrs[1]), digest);
        unsorted[1] = _sig(_pkFor(addrs[0]), digest);
        vm.expectRevert(EVXValidatorLightClient.NotOrdered.selector);
        lc.submitCheckpoint(1, root, unsorted);

        // Duplicate signer.
        bytes[] memory dup = new bytes[](2);
        dup[0] = _sig(_pkFor(addrs[0]), digest);
        dup[1] = _sig(_pkFor(addrs[0]), digest);
        vm.expectRevert(EVXValidatorLightClient.NotOrdered.selector);
        lc.submitCheckpoint(1, root, dup);
    }

    // ---------------------------------------------------------------------
    // Monotonic height
    // ---------------------------------------------------------------------

    function test_staleOrEqualHeightReverts_stateUnchanged() public {
        bytes32 root1 = keccak256("checkpoint-root-5");
        lc.submitCheckpoint(5, root1, _sign(lc.checkpointDigest(5, root1), 3));
        assertEq(lc.latestHeight(), 5);

        bytes32 root2 = keccak256("checkpoint-root-6");
        // `vm.expectRevert` arms only for the very next call, so digests/sigs
        // must be computed (view calls) BEFORE arming it, not inline as an
        // argument to the call under test.
        bytes[] memory sigsAtSameHeight = _sign(lc.checkpointDigest(5, root2), 3);
        vm.expectRevert(EVXValidatorLightClient.StaleCheckpoint.selector);
        lc.submitCheckpoint(5, root2, sigsAtSameHeight);
        assertEq(lc.latestHeight(), 5);
        assertEq(lc.checkpointRoot(5), root1);

        bytes[] memory sigsBelowHeight = _sign(lc.checkpointDigest(4, root2), 3);
        vm.expectRevert(EVXValidatorLightClient.StaleCheckpoint.selector);
        lc.submitCheckpoint(4, root2, sigsBelowHeight);
        assertEq(lc.latestHeight(), 5);
    }

    function test_zeroCommitmentRootReverts_stateUnchanged() public {
        bytes[] memory sigs = _sign(lc.checkpointDigest(1, bytes32(0)), 3);
        vm.expectRevert(EVXValidatorLightClient.ZeroCommitmentRoot.selector);
        lc.submitCheckpoint(1, bytes32(0), sigs);

        assertEq(lc.latestHeight(), 0);
    }

    // ---------------------------------------------------------------------
    // Rotation
    // ---------------------------------------------------------------------

    function test_rotationInstallsNewSetAndOldValidatorsLoseAccess() public {
        (uint256[] memory newPks, address[] memory newAddrs) = _validatorSet(4, "rotated");
        bytes32 digest = lc.rotationDigest(2, newAddrs);
        bytes[] memory sigs = _signSorted(digest, pks);

        lc.rotateValidators(2, newAddrs, sigs);

        assertEq(lc.setId(), 2);
        for (uint256 i = 0; i < addrs.length; i++) {
            assertFalse(lc.isValidator(addrs[i]));
        }
        for (uint256 i = 0; i < newAddrs.length; i++) {
            assertTrue(lc.isValidator(newAddrs[i]));
        }
        assertEq(lc.quorum(), 3);

        // Old validators can no longer authorize a checkpoint.
        bytes32 root = keccak256("post-rotation-root");
        bytes32 checkpointDigest2 = lc.checkpointDigest(1, root);
        bytes[] memory oldSigs = _signSorted(checkpointDigest2, pks);
        vm.expectRevert(EVXValidatorLightClient.QuorumNotMet.selector);
        lc.submitCheckpoint(1, root, oldSigs);

        // New validators can.
        bytes[] memory newSigs = _signSorted(checkpointDigest2, newPks);
        lc.submitCheckpoint(1, root, newSigs);
        assertEq(lc.latestHeight(), 1);
    }

    function test_rotationWrongNewSetIdReverts_stateUnchanged() public {
        (, address[] memory newAddrs) = _validatorSet(4, "rotated2");
        bytes32 digest = lc.rotationDigest(3, newAddrs);
        bytes[] memory sigs = _signSorted(digest, pks);

        vm.expectRevert(EVXValidatorLightClient.BadSetId.selector);
        lc.rotateValidators(3, newAddrs, sigs);

        assertEq(lc.setId(), INITIAL_SET_ID);
    }

    function test_rotationInsufficientSigsReverts_stateUnchanged() public {
        (, address[] memory newAddrs) = _validatorSet(4, "rotated3");
        bytes32 digest = lc.rotationDigest(2, newAddrs);
        bytes[] memory sigs = _signSorted(digest, pks);
        bytes[] memory shortSigs = new bytes[](2);
        shortSigs[0] = sigs[0];
        shortSigs[1] = sigs[1];

        vm.expectRevert(EVXValidatorLightClient.QuorumNotMet.selector);
        lc.rotateValidators(2, newAddrs, shortSigs);

        assertEq(lc.setId(), INITIAL_SET_ID);
        assertTrue(lc.isValidator(addrs[0]));
    }

    function test_rotationSignatureOverDifferentValidatorsHashFails() public {
        (, address[] memory newAddrs) = _validatorSet(4, "rotated4");
        (, address[] memory decoyAddrs) = _validatorSet(4, "decoy");
        assertTrue(lc.rotationDigest(2, decoyAddrs) != lc.rotationDigest(2, newAddrs));

        // Sign the digest for `decoyAddrs` but submit `newAddrs` — the
        // newValidatorsHash embedded in the digest binds the exact set, so
        // recovering the (mismatched) signatures against the REAL digest for
        // `newAddrs` yields signers that are not the real validators and this
        // must revert (either NotOrdered from garbage-ordered recovered
        // addresses, or QuorumNotMet if none happen to collide).
        bytes32 decoyDigest = lc.rotationDigest(2, decoyAddrs);
        bytes[] memory sigsForDecoy = _signSorted(decoyDigest, pks);

        vm.expectRevert();
        lc.rotateValidators(2, newAddrs, sigsForDecoy);

        assertEq(lc.setId(), INITIAL_SET_ID);
    }

    // ---------------------------------------------------------------------
    // Emergency rotation
    // ---------------------------------------------------------------------

    function test_emergencyRotateOnlyAdmin() public {
        (, address[] memory newAddrs) = _validatorSet(4, "emergency");

        vm.prank(address(0xBEEF));
        vm.expectRevert();
        lc.emergencyRotate(2, newAddrs);

        vm.prank(admin);
        lc.emergencyRotate(2, newAddrs);
        assertEq(lc.setId(), 2);
        assertTrue(lc.isValidator(newAddrs[0]));
        assertFalse(lc.isValidator(addrs[0]));
    }

    function test_emergencyRotateRequiresStrictlyIncreasingSetId_stateUnchanged() public {
        (, address[] memory newAddrs) = _validatorSet(4, "emergency2");

        vm.prank(admin);
        vm.expectRevert(EVXValidatorLightClient.BadSetId.selector);
        lc.emergencyRotate(INITIAL_SET_ID, newAddrs);

        assertEq(lc.setId(), INITIAL_SET_ID);
    }

    // ---------------------------------------------------------------------
    // Checkpoint digest binds evxChainId and setId
    // ---------------------------------------------------------------------

    function test_checkpointDigestBindsEvxChainIdAndSetId() public {
        // A signature produced for a different evxChainId (i.e. a different
        // light client's digest for the same height/root) must not satisfy
        // quorum here: the digests differ, so recovering the mismatched
        // signature against THIS contract's real digest yields a signer that
        // is not (in general) an ordered, valid quorum.
        address[] memory sameAddrs = addrs;
        EVXValidatorLightClient otherChainLc =
            new EVXValidatorLightClient(admin, 0, EVX_CHAIN_ID + 1, INITIAL_SET_ID, sameAddrs, 1);

        bytes32 root = keccak256("cross-chain-root");
        assertTrue(lc.checkpointDigest(1, root) != otherChainLc.checkpointDigest(1, root));

        bytes32 foreignDigest = otherChainLc.checkpointDigest(1, root);
        bytes[] memory sigs = _signSorted(foreignDigest, pks);

        vm.expectRevert();
        lc.submitCheckpoint(1, root, sigs);
        assertEq(lc.latestHeight(), 0);
    }

    function test_checkpointDigestBindsSetId_signingWrongSetIdFailsQuorum() public {
        // Manually construct a checkpoint digest with an INCORRECT setId
        // embedded (bypassing `checkpointDigest`, which always uses the
        // contract's current setId). Validators signing that wrong-setId
        // digest must not satisfy quorum for a submission at the real setId.
        bytes32 root = keccak256("wrong-setid-root");
        assertTrue(_checkpointDigestWithSetId(lc, INITIAL_SET_ID + 1, 1, root) != lc.checkpointDigest(1, root));

        bytes32 wrongDigest = _checkpointDigestWithSetId(lc, INITIAL_SET_ID + 1, 1, root);
        bytes[] memory sigs = _signSorted(wrongDigest, pks);

        vm.expectRevert();
        lc.submitCheckpoint(1, root, sigs);

        assertEq(lc.latestHeight(), 0);
    }

    // ---------------------------------------------------------------------
    // Constructor validation
    // ---------------------------------------------------------------------

    function test_constructorRejectsUnorderedOrZeroValidators() public {
        address[] memory bad = new address[](2);
        bad[0] = address(0x2);
        bad[1] = address(0x1);
        vm.expectRevert(EVXValidatorLightClient.NotOrdered.selector);
        new EVXValidatorLightClient(admin, 0, EVX_CHAIN_ID, 1, bad, 1);

        address[] memory withZero = new address[](2);
        withZero[0] = address(0);
        withZero[1] = address(0x1);
        vm.expectRevert(EVXValidatorLightClient.NotOrdered.selector);
        new EVXValidatorLightClient(admin, 0, EVX_CHAIN_ID, 1, withZero, 1);
    }

    function test_constructorRejectsTooFewValidators() public {
        address[] memory tooFew = new address[](1);
        tooFew[0] = address(0x1);
        vm.expectRevert(EVXValidatorLightClient.TooFewValidators.selector);
        new EVXValidatorLightClient(admin, 0, EVX_CHAIN_ID, 1, tooFew, 2);
    }

    function test_constructorRejectsZeroMinSigners() public {
        vm.expectRevert(EVXValidatorLightClient.ZeroMinSigners.selector);
        new EVXValidatorLightClient(admin, 0, EVX_CHAIN_ID, 1, addrs, 0);
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    function test_checkpointAgeRevertsForUnknownHeight() public {
        vm.expectRevert(EVXValidatorLightClient.UnknownCheckpoint.selector);
        lc.checkpointAge(1);
    }

    function test_checkpointAgeGrowsWithTime() public {
        bytes32 root = keccak256("age-root");
        lc.submitCheckpoint(1, root, _sign(lc.checkpointDigest(1, root), 3));
        assertEq(lc.checkpointAge(1), 0);
        vm.warp(block.timestamp + 100);
        assertEq(lc.checkpointAge(1), 100);
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    function _validatorSet(uint256 n, string memory salt)
        internal
        pure
        returns (uint256[] memory sortedPks, address[] memory sortedAddrs)
    {
        sortedPks = new uint256[](n);
        sortedAddrs = new address[](n);
        for (uint256 i = 0; i < n; i++) {
            sortedPks[i] = uint256(keccak256(abi.encode("evx-lc-test-validator", salt, i)));
            sortedAddrs[i] = vm.addr(sortedPks[i]);
        }
        for (uint256 i = 0; i < n; i++) {
            for (uint256 j = i + 1; j < n; j++) {
                if (sortedAddrs[j] < sortedAddrs[i]) {
                    (sortedAddrs[i], sortedAddrs[j]) = (sortedAddrs[j], sortedAddrs[i]);
                    (sortedPks[i], sortedPks[j]) = (sortedPks[j], sortedPks[i]);
                }
            }
        }
    }

    function _pkFor(address a) internal view returns (uint256) {
        for (uint256 i = 0; i < addrs.length; i++) {
            if (addrs[i] == a) return pks[i];
        }
        revert("unknown address");
    }

    function _sign(bytes32 digest, uint256 n) internal view returns (bytes[] memory sigs) {
        sigs = new bytes[](n);
        for (uint256 i = 0; i < n; i++) {
            sigs[i] = _sig(pks[i], digest);
        }
    }

    function _signSorted(bytes32 digest, uint256[] memory signerPks) internal pure returns (bytes[] memory sigs) {
        uint256 n = signerPks.length;
        uint256[] memory sortedPks = new uint256[](n);
        for (uint256 i = 0; i < n; i++) sortedPks[i] = signerPks[i];
        address[] memory sortedAddrs = new address[](n);
        for (uint256 i = 0; i < n; i++) sortedAddrs[i] = vm.addr(sortedPks[i]);
        for (uint256 i = 0; i < n; i++) {
            for (uint256 j = i + 1; j < n; j++) {
                if (sortedAddrs[j] < sortedAddrs[i]) {
                    (sortedAddrs[i], sortedAddrs[j]) = (sortedAddrs[j], sortedAddrs[i]);
                    (sortedPks[i], sortedPks[j]) = (sortedPks[j], sortedPks[i]);
                }
            }
        }
        sigs = new bytes[](n);
        for (uint256 i = 0; i < n; i++) {
            sigs[i] = _sig(sortedPks[i], digest);
        }
    }

    function _sig(uint256 pk, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    /// @dev Manually reconstructs the EIP-712 domain separator via the
    ///      standard ERC-5267 `eip712Domain()` getter, so a test can build a
    ///      checkpoint digest with a caller-chosen (possibly wrong) setId
    ///      instead of the contract's own current setId.
    function _domainSeparator(EVXValidatorLightClient target) internal view returns (bytes32) {
        (, string memory name, string memory version, uint256 chainId, address verifyingContract,,) =
            target.eip712Domain();
        return keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes(name)),
                keccak256(bytes(version)),
                chainId,
                verifyingContract
            )
        );
    }

    function _checkpointDigestWithSetId(EVXValidatorLightClient target, uint64 setId, uint64 height, bytes32 root)
        internal
        view
        returns (bytes32)
    {
        bytes32 structHash =
            keccak256(abi.encode(target.CHECKPOINT_TYPEHASH(), target.evxChainId(), setId, height, root));
        return keccak256(abi.encodePacked("\x19\x01", _domainSeparator(target), structHash));
    }
}
