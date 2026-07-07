// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { QuorumReserveGate } from "../contracts/reserve/QuorumReserveGate.sol";

contract QuorumReserveGateTest is Test {
    // Mirrors QuorumReserveGate.RoundDiverged for vm.expectEmit matching.
    event RoundDiverged(uint64 indexed roundId, uint256 minValue, uint256 maxValue, uint256 median);

    QuorumReserveGate internal gate;

    address internal admin = address(0xA11CE);
    address internal halter = address(0xB0B);
    address internal reporter1 = address(0x1001);
    address internal reporter2 = address(0x1002);
    address internal reporter3 = address(0x1003);
    address internal stranger = address(0xBAD);

    uint64 internal constant MAX_STALENESS = 1 days;
    uint256 internal constant QUORUM = 2;
    uint16 internal constant DEVIATION_BPS = 500; // 5%
    uint256 internal constant BUFFER = 10 ether;

    // X-3: a stand-in for a real WBTXCustodyCensus.custodyCommitment(ETH_WRAPPER)
    // pin. Every test in this file (other than the dedicated X-3 unpinned/
    // mismatch tests) pins this in setUp so pre-existing round/finalization
    // behavior is exercised exactly as before, with the commitment argument
    // simply along for the ride.
    bytes32 internal constant COMMITMENT = keccak256("x3-test-eth-wrapper-commitment");

    function setUp() public {
        gate = new QuorumReserveGate(admin, 0, MAX_STALENESS, QUORUM, DEVIATION_BPS, BUFFER);

        vm.startPrank(admin);
        gate.grantRole(gate.REPORTER_ROLE(), reporter1);
        gate.grantRole(gate.REPORTER_ROLE(), reporter2);
        gate.grantRole(gate.REPORTER_ROLE(), reporter3);
        gate.grantRole(gate.HALTER_ROLE(), halter);
        gate.setCustodyCommitment(COMMITMENT);
        vm.stopPrank();
    }

    /// @dev Builds a fresh QuorumReserveGate wired with reporter1-3 and (unless
    ///      `pin` is false) COMMITMENT pinned, for tests that need an isolated
    ///      quorum/deviation configuration.
    function _newGate(uint256 quorum_, uint16 deviationBps_, uint256 buffer_, bool pin)
        internal
        returns (QuorumReserveGate g)
    {
        g = new QuorumReserveGate(admin, 0, MAX_STALENESS, quorum_, deviationBps_, buffer_);
        vm.startPrank(admin);
        g.grantRole(g.REPORTER_ROLE(), reporter1);
        g.grantRole(g.REPORTER_ROLE(), reporter2);
        g.grantRole(g.REPORTER_ROLE(), reporter3);
        if (pin) {
            g.setCustodyCommitment(COMMITMENT);
        }
        vm.stopPrank();
    }

    // ---------------------------------------------------------------------
    // Constructor validation
    // ---------------------------------------------------------------------

    function test_constructorRejectsQuorumBelowTwo() public {
        vm.expectRevert(QuorumReserveGate.BadQuorum.selector);
        new QuorumReserveGate(admin, 0, MAX_STALENESS, 1, DEVIATION_BPS, BUFFER);
    }

    function test_constructorRejectsDeviationBpsAboveMax() public {
        vm.expectRevert(QuorumReserveGate.BadDeviationBps.selector);
        new QuorumReserveGate(admin, 0, MAX_STALENESS, QUORUM, 10_001, BUFFER);
    }

    // ---------------------------------------------------------------------
    // Quorum finalization happy path + median correctness
    // ---------------------------------------------------------------------

    function test_quorumFinalizesOnceThresholdReachedEvenCountUsesLowerMiddleMedian() public {
        vm.prank(reporter1);
        gate.reportReserve(1, 100 ether, COMMITMENT);
        assertEq(gate.availableBackingWbtx(), 0);
        assertEq(gate.lastFinalizedRound(), 0);

        vm.prank(reporter2);
        gate.reportReserve(1, 104 ether, COMMITMENT);

        // even count (2): lower middle of [100, 104] is 100 ether.
        assertEq(gate.availableBackingWbtx(), 100 ether);
        assertEq(gate.lastFinalizedRound(), 1);
        assertEq(gate.lastUpdatedAt(), block.timestamp);
        assertEq(gate.reportCount(1), 0);
    }

    function test_medianCorrectnessOddCount() public {
        // Use a dedicated quorum-3 gate so no finalize attempt happens before
        // all three reports are in, isolating true-middle median math.
        QuorumReserveGate g = _newGate(3, DEVIATION_BPS, 0, true);

        vm.prank(reporter1);
        g.reportReserve(1, 100 ether, COMMITMENT);
        vm.prank(reporter2);
        g.reportReserve(1, 102 ether, COMMITMENT);
        assertEq(g.lastFinalizedRound(), 0);

        vm.prank(reporter3);
        g.reportReserve(1, 101 ether, COMMITMENT);

        // sorted [100, 101, 102]: true middle (index 1) = 101 ether, within
        // the 5% band (allowed delta 5.05 ether >= actual gap 2 ether).
        assertEq(g.availableBackingWbtx(), 101 ether);
        assertEq(g.lastFinalizedRound(), 1);
    }

    // ---------------------------------------------------------------------
    // Single reporter where quorum is required: fail-closed
    // ---------------------------------------------------------------------

    function test_singleReporterBelowQuorumDoesNotFinalize_isHealthyStaysFalse() public {
        vm.prank(reporter1);
        gate.reportReserve(1, 100 ether, COMMITMENT);

        assertEq(gate.lastFinalizedRound(), 0);
        assertEq(gate.lastUpdatedAt(), 0);
        assertFalse(gate.isHealthy(0, 0, 0));
    }

    // ---------------------------------------------------------------------
    // Divergence handling
    // ---------------------------------------------------------------------

    function test_divergentValuesBeyondDeviationDoNotFinalizeAndEmitRoundDiverged() public {
        vm.prank(reporter1);
        gate.reportReserve(1, 100 ether, COMMITMENT);

        vm.expectEmit(true, false, false, true, address(gate));
        emit RoundDiverged(1, 100 ether, 200 ether, 100 ether);
        vm.prank(reporter2);
        gate.reportReserve(1, 200 ether, COMMITMENT);

        assertEq(gate.lastFinalizedRound(), 0);
        assertEq(gate.availableBackingWbtx(), 0);
        assertEq(gate.reportCount(1), 2);
    }

    function test_finalizeRoundPokeRecoversDivergedRoundAfterBandWidened() public {
        vm.prank(reporter1);
        gate.reportReserve(1, 100 ether, COMMITMENT);
        vm.prank(reporter2);
        gate.reportReserve(1, 200 ether, COMMITMENT); // beyond band: diverged, not finalized
        assertEq(gate.lastFinalizedRound(), 0);

        // Governance widens the band; no reporter slot is left to retrigger
        // finalization, so anyone pokes it.
        vm.prank(admin);
        gate.setDeviationBps(10_000);
        vm.prank(makeAddr("anyone"));
        gate.finalizeRound();

        assertEq(gate.lastFinalizedRound(), 1);
        assertEq(gate.availableBackingWbtx(), 100 ether); // lower-middle median of {100,200}
        assertEq(gate.reportCount(1), 0); // round storage cleared
    }

    function test_finalizeRoundPokeBelowQuorumReverts_stateUnchanged() public {
        vm.prank(reporter1);
        gate.reportReserve(1, 100 ether, COMMITMENT);

        vm.expectRevert(QuorumReserveGate.BadRound.selector);
        gate.finalizeRound();

        assertEq(gate.lastFinalizedRound(), 0);
        assertEq(gate.availableBackingWbtx(), 0);
        assertEq(gate.reportCount(1), 1);
    }

    function test_finalizeRoundPokeStillDivergedEmitsAndDoesNotFinalize() public {
        vm.prank(reporter1);
        gate.reportReserve(1, 100 ether, COMMITMENT);
        vm.prank(reporter2);
        gate.reportReserve(1, 200 ether, COMMITMENT);

        vm.expectEmit(true, false, false, true, address(gate));
        emit RoundDiverged(1, 100 ether, 200 ether, 100 ether);
        gate.finalizeRound();

        assertEq(gate.lastFinalizedRound(), 0);
        assertEq(gate.availableBackingWbtx(), 0);
    }

    function test_laterInBandReportFinalizesAfterEarlierDivergence() public {
        // Dedicated gate with a wider 50% band so the arithmetic stays simple:
        // two initial reports diverge, and a third shifts the true median up
        // enough that the (unchanged) absolute spread now fits the band.
        QuorumReserveGate g = _newGate(2, 5_000, 0, true);

        vm.prank(reporter1);
        g.reportReserve(1, 100 ether, COMMITMENT);
        vm.prank(reporter2);
        g.reportReserve(1, 151 ether, COMMITMENT);
        // sorted [100, 151]: lower-middle median 100, allowed delta 50,
        // actual gap 51 -> diverges, round stays open.
        assertEq(g.lastFinalizedRound(), 0);
        assertEq(g.availableBackingWbtx(), 0);

        vm.prank(reporter3);
        g.reportReserve(1, 110 ether, COMMITMENT);
        // sorted [100, 110, 151]: true-middle median 110, allowed delta 55,
        // actual gap still 51 (same extremes) -> now within band, finalizes.
        assertEq(g.lastFinalizedRound(), 1);
        assertEq(g.availableBackingWbtx(), 110 ether);
    }

    // ---------------------------------------------------------------------
    // Staleness
    // ---------------------------------------------------------------------

    function test_staleFinalizedDataMakesIsHealthyFalse() public {
        _finalizeRound(1, 100 ether, 100 ether);
        assertTrue(gate.isHealthy(0, 0, 0));

        vm.warp(block.timestamp + MAX_STALENESS + 1);
        assertFalse(gate.isHealthy(0, 0, 0));
    }

    function test_freshDataIsHealthyTrueWhenWithinBacking() public {
        _finalizeRound(1, 100 ether, 100 ether);
        assertTrue(gate.isHealthy(50 ether, 0, 0));
    }

    function test_stalenessBoundaryExactlyAtMaxStalenessIsStillHealthy() public {
        _finalizeRound(1, 100 ether, 100 ether);
        uint256 finalizedAt = gate.lastUpdatedAt();

        vm.warp(finalizedAt + MAX_STALENESS);
        assertTrue(gate.isHealthy(0, 0, 0));

        vm.warp(finalizedAt + MAX_STALENESS + 1);
        assertFalse(gate.isHealthy(0, 0, 0));
    }

    function test_maxStalenessZeroDisablesStaleCheck() public {
        vm.prank(admin);
        gate.setMaxStaleness(0);
        _finalizeRound(1, 100 ether, 100 ether);

        vm.warp(block.timestamp + 3650 days);
        assertTrue(gate.isHealthy(0, 0, 0));
    }

    // ---------------------------------------------------------------------
    // Round monotonicity / duplicate reporting
    // ---------------------------------------------------------------------

    function test_roundRegressionReverts_stateUnchanged() public {
        _finalizeRound(1, 100 ether, 100 ether);

        vm.expectRevert(QuorumReserveGate.BadRound.selector);
        vm.prank(reporter1);
        gate.reportReserve(1, 50 ether, COMMITMENT);

        assertEq(gate.lastFinalizedRound(), 1);
        assertEq(gate.availableBackingWbtx(), 100 ether);
    }

    function test_roundSkipReverts_stateUnchanged() public {
        vm.expectRevert(QuorumReserveGate.BadRound.selector);
        vm.prank(reporter1);
        gate.reportReserve(2, 100 ether, COMMITMENT);

        assertEq(gate.lastFinalizedRound(), 0);
        assertEq(gate.reportCount(2), 0);
    }

    function test_roundRepeatAfterFinalizeReverts_stateUnchanged() public {
        _finalizeRound(1, 100 ether, 100 ether);

        vm.expectRevert(QuorumReserveGate.BadRound.selector);
        vm.prank(reporter3);
        gate.reportReserve(1, 100 ether, COMMITMENT);

        assertEq(gate.lastFinalizedRound(), 1);
    }

    function test_duplicateReporterReverts_stateUnchanged() public {
        vm.prank(reporter1);
        gate.reportReserve(1, 100 ether, COMMITMENT);

        vm.expectRevert(QuorumReserveGate.AlreadyReported.selector);
        vm.prank(reporter1);
        gate.reportReserve(1, 105 ether, COMMITMENT);

        assertEq(gate.reportCount(1), 1);
        assertEq(gate.lastFinalizedRound(), 0);
    }

    function test_tooManyReportsReverts() public {
        // Grant REPORTER_ROLE to MAX_REPORTS_PER_ROUND distinct reporters, all
        // reporting wildly divergent values so the round never finalizes and
        // the per-round report cap is hit.
        uint256 cap = gate.MAX_REPORTS_PER_ROUND();
        bytes32 reporterRole = gate.REPORTER_ROLE();
        for (uint256 i = 0; i < cap; i++) {
            address r = address(uint160(0x2000 + i));
            vm.prank(admin);
            gate.grantRole(reporterRole, r);
            vm.prank(r);
            // Alternate low/high so the round never converges within band.
            gate.reportReserve(1, i % 2 == 0 ? 1 ether : 1_000_000 ether, COMMITMENT);
        }
        assertEq(gate.reportCount(1), cap);
        assertEq(gate.lastFinalizedRound(), 0);

        address overflow = address(uint160(0x3000));
        vm.prank(admin);
        gate.grantRole(reporterRole, overflow);
        vm.expectRevert(QuorumReserveGate.TooManyReports.selector);
        vm.prank(overflow);
        gate.reportReserve(1, 1 ether, COMMITMENT);

        assertEq(gate.reportCount(1), cap);
    }

    // ---------------------------------------------------------------------
    // Role gating
    // ---------------------------------------------------------------------

    function test_nonReporterCannotReport() public {
        vm.expectRevert();
        vm.prank(stranger);
        gate.reportReserve(1, 100 ether, COMMITMENT);
    }

    function test_haltMakesIsHealthyFalseImmediately() public {
        _finalizeRound(1, 100 ether, 100 ether);
        assertTrue(gate.isHealthy(0, 0, 0));

        vm.prank(halter);
        gate.halt();

        assertFalse(gate.isHealthy(0, 0, 0));
        assertTrue(gate.halted());
    }

    function test_unhaltRestoresHealthAssessment() public {
        _finalizeRound(1, 100 ether, 100 ether);
        vm.prank(halter);
        gate.halt();
        assertFalse(gate.isHealthy(0, 0, 0));

        vm.prank(admin);
        gate.unhalt();

        assertFalse(gate.halted());
        assertTrue(gate.isHealthy(0, 0, 0));
    }

    function test_onlyHalterCanHalt() public {
        vm.expectRevert();
        vm.prank(stranger);
        gate.halt();
    }

    function test_onlyAdminCanUnhalt() public {
        vm.prank(halter);
        gate.halt();

        vm.expectRevert();
        vm.prank(halter);
        gate.unhalt();

        assertTrue(gate.halted());
    }

    // ---------------------------------------------------------------------
    // Buffer accounting
    // ---------------------------------------------------------------------

    function test_bufferAccountingLiabilitiesPlusBufferMustFitUnderBacking() public {
        _finalizeRound(1, 110 ether, 110 ether);

        // liabilities 60 + 30 + 10 + buffer 10 == backing 110 at the boundary.
        assertTrue(gate.isHealthy(60 ether, 30 ether, 10 ether));

        // Pushing liabilities 1 wei higher breaks the boundary.
        assertFalse(gate.isHealthy(60 ether, 30 ether, 10 ether + 1));
    }

    function test_backingBelowPostMintLiabilitiesIsUnhealthy() public {
        _finalizeRound(1, 50 ether, 50 ether);
        assertFalse(gate.isHealthy(60 ether, 0, 0));
    }

    function test_setOperationalBufferChangesHealthThreshold() public {
        _finalizeRound(1, 100 ether, 100 ether);
        assertTrue(gate.isHealthy(90 ether, 0, 0));

        vm.prank(admin);
        gate.setOperationalBuffer(11 ether);

        assertFalse(gate.isHealthy(90 ether, 0, 0));
    }

    // ---------------------------------------------------------------------
    // Admin setters
    // ---------------------------------------------------------------------

    function test_setQuorumRejectsBelowTwo_stateUnchanged() public {
        vm.expectRevert(QuorumReserveGate.BadQuorum.selector);
        vm.prank(admin);
        gate.setQuorum(1);

        assertEq(gate.quorum(), QUORUM);
    }

    function test_setDeviationBpsRejectsAboveMax_stateUnchanged() public {
        vm.expectRevert(QuorumReserveGate.BadDeviationBps.selector);
        vm.prank(admin);
        gate.setDeviationBps(10_001);

        assertEq(gate.deviationBps(), DEVIATION_BPS);
    }

    function test_onlyAdminCanChangeConfig() public {
        vm.expectRevert();
        vm.prank(stranger);
        gate.setQuorum(3);

        vm.expectRevert();
        vm.prank(stranger);
        gate.setDeviationBps(100);

        vm.expectRevert();
        vm.prank(stranger);
        gate.setOperationalBuffer(1 ether);

        vm.expectRevert();
        vm.prank(stranger);
        gate.setMaxStaleness(1 hours);
    }

    // ---------------------------------------------------------------------
    // X-3 (wBTX two-product reserve reconciliation): custody commitment
    // ---------------------------------------------------------------------

    function test_custodyCommitment_isHealthyFalseUntilPinned() public {
        QuorumReserveGate g = _newGate(2, DEVIATION_BPS, 0, false); // NOT pinned
        assertEq(g.custodyCommitment(), bytes32(0));

        // No report can even land pre-pin (fail-closed at the report boundary).
        vm.expectRevert(QuorumReserveGate.WrongCustodyCommitment.selector);
        vm.prank(reporter1);
        g.reportReserve(1, 100 ether, COMMITMENT);

        assertFalse(g.isHealthy(0, 0, 0), "unpinned gate is never healthy");
    }

    function test_custodyCommitment_reportReserveRevertsOnWrongCommitment() public {
        // `gate` has COMMITMENT pinned (setUp). Supplying a different value reverts.
        vm.expectRevert(QuorumReserveGate.WrongCustodyCommitment.selector);
        vm.prank(reporter1);
        gate.reportReserve(1, 100 ether, keccak256("some-other-commitment"));

        assertEq(gate.reportCount(1), 0, "the wrong-commitment report never lands");
    }

    function test_custodyCommitment_reportReserveRevertsOnZeroCommitmentArg() public {
        vm.expectRevert(QuorumReserveGate.WrongCustodyCommitment.selector);
        vm.prank(reporter1);
        gate.reportReserve(1, 100 ether, bytes32(0));
    }

    function test_custodyCommitment_setCustodyCommitmentRejectsZero() public {
        vm.expectRevert(QuorumReserveGate.ZeroCustodyCommitment.selector);
        vm.prank(admin);
        gate.setCustodyCommitment(bytes32(0));

        // The prior (setUp) pin is untouched.
        assertEq(gate.custodyCommitment(), COMMITMENT);
    }

    function test_custodyCommitment_onlyAdminCanPin() public {
        vm.expectRevert();
        vm.prank(stranger);
        gate.setCustodyCommitment(keccak256("attacker-commitment"));

        assertEq(gate.custodyCommitment(), COMMITMENT);
    }

    function test_custodyCommitment_rotatingThePinRequiresFutureReportsToUseTheNewValue() public {
        _finalizeRound(1, 100 ether, 100 ether);
        assertTrue(gate.isHealthy(0, 0, 0));

        bytes32 newCommitment = keccak256("rotated-eth-wrapper-commitment");
        vm.prank(admin);
        gate.setCustodyCommitment(newCommitment);

        // Prior finalized backing figure is untouched (governance rotation is
        // not itself a halt) -- isHealthy still reads the last finalized data.
        assertTrue(gate.isHealthy(0, 0, 0));

        // But a new report against the STALE (old) commitment is refused.
        vm.expectRevert(QuorumReserveGate.WrongCustodyCommitment.selector);
        vm.prank(reporter1);
        gate.reportReserve(2, 105 ether, COMMITMENT);

        // Only the new commitment is accepted going forward.
        vm.prank(reporter1);
        gate.reportReserve(2, 105 ether, newCommitment);
        vm.prank(reporter2);
        gate.reportReserve(2, 105 ether, newCommitment);
        assertEq(gate.lastFinalizedRound(), 2);
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    /// @dev Finalizes round `roundId` using `reporter1` and `reporter2`
    ///      reporting `value1`/`value2` respectively (both must be within the
    ///      configured deviation band of each other).
    function _finalizeRound(uint64 roundId, uint256 value1, uint256 value2) internal {
        vm.prank(reporter1);
        gate.reportReserve(roundId, value1, COMMITMENT);
        vm.prank(reporter2);
        gate.reportReserve(roundId, value2, COMMITMENT);
    }
}
