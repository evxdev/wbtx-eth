// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {BTXOutpointRegistry} from "../contracts/BTXOutpointRegistry.sol";

/// @notice Exercises the generic source-object replay lane added by
///         ETH-WBTX-R4, plus domain-separation and proof-mode-independence
///         regressions against the pre-existing outpoint lane.
contract BTXOutpointRegistryTest is Test {
    BTXOutpointRegistry internal registry;

    address internal admin = address(0xA11CE);
    address internal claimerA = address(0xC1A1);
    address internal claimerB = address(0xC1A2);
    address internal stranger = address(0x5713A);

    uint64 internal constant CHAIN_ID = 1001;
    bytes32 internal constant OBJ_HASH = keccak256("some-non-outpoint-source-object");
    bytes32 internal constant PROOF_MODE_A = keccak256("COMMITTEE_V1");
    bytes32 internal constant PROOF_MODE_B = keccak256("PRODUCTION_V1");

    // Cached so role-gating tests never call back into `registry` while
    // building `vm.expectRevert` args — such a call would itself consume the
    // pending `vm.prank`, before the mutating call under test ever runs.
    bytes32 internal claimerRole;

    function setUp() public {
        registry = new BTXOutpointRegistry(admin, 0);
        claimerRole = registry.CLAIMER_ROLE();
        vm.startPrank(admin);
        registry.grantRole(claimerRole, claimerA);
        registry.grantRole(claimerRole, claimerB);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------
    // Object-lane state machine
    // ---------------------------------------------------------------

    function test_objectLane_reserveThenConsume() public {
        bytes32 key = registry.mintObjectKey(CHAIN_ID, OBJ_HASH);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));

        vm.prank(claimerA);
        registry.reserveMintObject(CHAIN_ID, OBJ_HASH);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.Reserved));
        assertEq(registry.reservedBy(key), claimerA);

        vm.prank(claimerA);
        registry.consumeMintObject(CHAIN_ID, OBJ_HASH);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.Consumed));
        assertEq(registry.reservedBy(key), address(0));
    }

    function test_objectLane_directConsumeWithoutReservation() public {
        bytes32 key = registry.mintObjectKey(CHAIN_ID, OBJ_HASH);

        vm.prank(claimerA);
        registry.consumeMintObject(CHAIN_ID, OBJ_HASH);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.Consumed));
    }

    function test_objectLane_consumedIsTerminal_reserveReverts() public {
        vm.prank(claimerA);
        registry.consumeMintObject(CHAIN_ID, OBJ_HASH);
        bytes32 key = registry.mintObjectKey(CHAIN_ID, OBJ_HASH);

        vm.prank(claimerA);
        vm.expectRevert(BTXOutpointRegistry.AlreadyConsumed.selector);
        registry.reserveMintObject(CHAIN_ID, OBJ_HASH);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.Consumed));
    }

    function test_objectLane_consumedIsTerminal_consumeReverts() public {
        vm.prank(claimerA);
        registry.consumeMintObject(CHAIN_ID, OBJ_HASH);
        bytes32 key = registry.mintObjectKey(CHAIN_ID, OBJ_HASH);

        vm.prank(claimerA);
        vm.expectRevert(BTXOutpointRegistry.AlreadyConsumed.selector);
        registry.consumeMintObject(CHAIN_ID, OBJ_HASH);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.Consumed));
    }

    function test_objectLane_consumedIsTerminal_releaseReverts() public {
        vm.prank(claimerA);
        registry.consumeMintObject(CHAIN_ID, OBJ_HASH);
        bytes32 key = registry.mintObjectKey(CHAIN_ID, OBJ_HASH);

        vm.prank(claimerA);
        vm.expectRevert(BTXOutpointRegistry.NotReservedByCaller.selector);
        registry.releaseMintObject(CHAIN_ID, OBJ_HASH);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.Consumed));
    }

    // ---------------------------------------------------------------
    // Release / cross-claimer isolation (two-bridges-cannot-share rule)
    // ---------------------------------------------------------------

    function test_objectLane_releaseOnlyByReservingClaimer() public {
        bytes32 key = registry.mintObjectKey(CHAIN_ID, OBJ_HASH);

        vm.prank(claimerA);
        registry.reserveMintObject(CHAIN_ID, OBJ_HASH);

        vm.prank(claimerB);
        vm.expectRevert(BTXOutpointRegistry.NotReservedByCaller.selector);
        registry.releaseMintObject(CHAIN_ID, OBJ_HASH);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.Reserved));
        assertEq(registry.reservedBy(key), claimerA);

        vm.prank(claimerA);
        registry.releaseMintObject(CHAIN_ID, OBJ_HASH);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
        assertEq(registry.reservedBy(key), address(0));
    }

    function test_objectLane_secondClaimerCannotConsumeAnothersReservation() public {
        bytes32 key = registry.mintObjectKey(CHAIN_ID, OBJ_HASH);

        vm.prank(claimerA);
        registry.reserveMintObject(CHAIN_ID, OBJ_HASH);

        vm.prank(claimerB);
        vm.expectRevert(BTXOutpointRegistry.NotReservedByCaller.selector);
        registry.consumeMintObject(CHAIN_ID, OBJ_HASH);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.Reserved));
        assertEq(registry.reservedBy(key), claimerA);
    }

    function test_objectLane_secondClaimerCannotReserveOverAnothersReservation() public {
        bytes32 key = registry.mintObjectKey(CHAIN_ID, OBJ_HASH);

        vm.prank(claimerA);
        registry.reserveMintObject(CHAIN_ID, OBJ_HASH);

        vm.prank(claimerB);
        vm.expectRevert(BTXOutpointRegistry.AlreadyReserved.selector);
        registry.reserveMintObject(CHAIN_ID, OBJ_HASH);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.Reserved));
        assertEq(registry.reservedBy(key), claimerA);
    }

    // ---------------------------------------------------------------
    // Payout-object lane mirrors the mint-object lane's consume semantics
    // ---------------------------------------------------------------

    function test_payoutObjectLane_claimConsumesOnce() public {
        bytes32 key = registry.payoutObjectKey(CHAIN_ID, OBJ_HASH);

        vm.prank(claimerA);
        registry.claimPayoutObject(CHAIN_ID, OBJ_HASH);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.Consumed));

        vm.prank(claimerA);
        vm.expectRevert(BTXOutpointRegistry.AlreadyConsumed.selector);
        registry.claimPayoutObject(CHAIN_ID, OBJ_HASH);
    }

    // ---------------------------------------------------------------
    // Domain separation across all four key derivations
    // ---------------------------------------------------------------

    function test_domainSeparation_allFourKeysPairwiseDistinct() public view {
        // Feed the object lane the same chainId and reuse the outpoint's
        // txid as the "hash-shaped" object hash so all four derivations see
        // structurally identical inputs.
        uint64 chainId = CHAIN_ID;
        bytes32 txid = OBJ_HASH;
        uint32 vout = 0;

        bytes32 kMint = registry.mintKey(chainId, txid, vout, PROOF_MODE_A);
        bytes32 kPayout = registry.payoutKey(chainId, txid, vout);
        bytes32 kMintObj = registry.mintObjectKey(chainId, txid);
        bytes32 kPayoutObj = registry.payoutObjectKey(chainId, txid);

        assertTrue(kMint != kPayout, "mint == payout");
        assertTrue(kMint != kMintObj, "mint == mintObj");
        assertTrue(kMint != kPayoutObj, "mint == payoutObj");
        assertTrue(kPayout != kMintObj, "payout == mintObj");
        assertTrue(kPayout != kPayoutObj, "payout == payoutObj");
        assertTrue(kMintObj != kPayoutObj, "mintObj == payoutObj");
    }

    // ---------------------------------------------------------------
    // Pre-existing outpoint-lane regression: mintKey is proof-mode
    // independent (must stay true across proof-mode migrations).
    // ---------------------------------------------------------------

    function test_mintKey_isProofModeIndependent() public view {
        bytes32 kA = registry.mintKey(CHAIN_ID, OBJ_HASH, 0, PROOF_MODE_A);
        bytes32 kB = registry.mintKey(CHAIN_ID, OBJ_HASH, 0, PROOF_MODE_B);
        assertEq(kA, kB);
    }

    // ---------------------------------------------------------------
    // Role gating on the new lane: non-claimer reverts, state unchanged
    // ---------------------------------------------------------------

    function test_roleGating_reserveMintObject() public {
        bytes32 key = registry.mintObjectKey(CHAIN_ID, OBJ_HASH);
        vm.prank(stranger);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, claimerRole
            )
        );
        registry.reserveMintObject(CHAIN_ID, OBJ_HASH);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    function test_roleGating_releaseMintObject() public {
        vm.prank(claimerA);
        registry.reserveMintObject(CHAIN_ID, OBJ_HASH);
        bytes32 key = registry.mintObjectKey(CHAIN_ID, OBJ_HASH);

        vm.prank(stranger);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, claimerRole
            )
        );
        registry.releaseMintObject(CHAIN_ID, OBJ_HASH);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.Reserved));
        assertEq(registry.reservedBy(key), claimerA);
    }

    function test_roleGating_consumeMintObject() public {
        bytes32 key = registry.mintObjectKey(CHAIN_ID, OBJ_HASH);
        vm.prank(stranger);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, claimerRole
            )
        );
        registry.consumeMintObject(CHAIN_ID, OBJ_HASH);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    function test_roleGating_claimPayoutObject() public {
        bytes32 key = registry.payoutObjectKey(CHAIN_ID, OBJ_HASH);
        vm.prank(stranger);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, claimerRole
            )
        );
        registry.claimPayoutObject(CHAIN_ID, OBJ_HASH);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    // ---------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------

    function test_events_reserveReleaseConsume() public {
        bytes32 key = registry.mintObjectKey(CHAIN_ID, OBJ_HASH);

        vm.expectEmit(true, true, false, true, address(registry));
        emit BTXOutpointRegistry.Reserved(key, claimerA);
        vm.prank(claimerA);
        registry.reserveMintObject(CHAIN_ID, OBJ_HASH);

        vm.expectEmit(true, true, false, true, address(registry));
        emit BTXOutpointRegistry.Released(key, claimerA);
        vm.prank(claimerA);
        registry.releaseMintObject(CHAIN_ID, OBJ_HASH);

        vm.expectEmit(true, true, false, true, address(registry));
        emit BTXOutpointRegistry.Claimed(key, claimerA);
        vm.prank(claimerA);
        registry.consumeMintObject(CHAIN_ID, OBJ_HASH);
    }

    function test_events_claimPayoutObject() public {
        bytes32 key = registry.payoutObjectKey(CHAIN_ID, OBJ_HASH);

        vm.expectEmit(true, true, false, true, address(registry));
        emit BTXOutpointRegistry.Claimed(key, claimerB);
        vm.prank(claimerB);
        registry.claimPayoutObject(CHAIN_ID, OBJ_HASH);
    }

    // ---------------------------------------------------------------
    // Migration-safety scenario named in the worklist: the same source
    // object cannot mint once through one proof-mode/lane and again
    // through a different one, because the object-lane key does not
    // depend on proof mode or verifier at all.
    // ---------------------------------------------------------------

    function test_migrationSafety_sameObjectCannotDoubleMintAcrossReservationAndDirectConsume() public {
        vm.prank(claimerA);
        registry.reserveMintObject(CHAIN_ID, OBJ_HASH);

        vm.prank(claimerA);
        registry.consumeMintObject(CHAIN_ID, OBJ_HASH);

        // A different "verifier rotation" attempt to mint the same source
        // object again — still blocked, since the key is identical.
        vm.prank(claimerB);
        vm.expectRevert(BTXOutpointRegistry.AlreadyConsumed.selector);
        registry.consumeMintObject(CHAIN_ID, OBJ_HASH);
    }
}
