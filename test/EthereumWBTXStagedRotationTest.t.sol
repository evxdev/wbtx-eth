// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {BTXOutpointRegistry} from "../contracts/BTXOutpointRegistry.sol";
import {EthereumWBTX} from "../contracts/EthereumWBTX.sol";
import {EthereumWBTXBridge} from "../contracts/EthereumWBTXBridge.sol";
import {IEthereumWBTX} from "../contracts/interfaces/IEthereumWBTX.sol";
import {IEthereumWBTXProofVerifier} from "../contracts/interfaces/IEthereumWBTXProofVerifier.sol";
import {IReserveGate} from "../contracts/interfaces/IReserveGate.sol";
import {ManualReserveGate} from "../contracts/reserve/ManualReserveGate.sol";

contract MockVerifier is IEthereumWBTXProofVerifier {
    bool public mintOk = true;
    bool public redeemOk = true;
    // Defaults to the COMMITTEE class since every test in this file that lets
    // a MockVerifier reach the class-pinning check (ETH-WBTX-R7) registers it
    // under PROOF_MODE_COMMITTEE; tests that need the EVX_LC class call
    // `setProofTrustClass` explicitly.
    bytes32 public trustClass = keccak256("COMMITTEE");

    function setMintOk(bool ok) external {
        mintOk = ok;
    }

    function setRedeemOk(bool ok) external {
        redeemOk = ok;
    }

    function setProofTrustClass(bytes32 class_) external {
        trustClass = class_;
    }

    function verifyMint(bytes32, bytes calldata) external view returns (bool) {
        return mintOk;
    }

    function verifyRedeemFulfillment(bytes32, bytes calldata) external view returns (bool) {
        return redeemOk;
    }

    function proofTrustClass() external view returns (bytes32) {
        return trustClass;
    }
}

/// @notice ETH-WBTX-R7: staged (two-step, timelock-delayed, guardian-vetoable)
///         verifier and reserve-gate rotations, alongside the pre-existing
///         immediate `setVerifier`/`setReserveGate` paths.
contract EthereumWBTXStagedRotationTest is Test {
    EthereumWBTX internal token;
    BTXOutpointRegistry internal registry;
    ManualReserveGate internal reserve;
    MockVerifier internal verifier;
    EthereumWBTXBridge internal bridge;

    address internal admin = address(0xA11CE);
    address internal guardian = address(0xB0B);
    address internal alice = address(0x111);

    uint64 internal constant BTX_CHAIN_ID = 1001;
    uint256 internal constant BRIDGE_ID = 77;
    bytes32 internal constant PROOF_MODE = keccak256("COMMITTEE_V1");

    function setUp() public {
        token = new EthereumWBTX(admin, 0, 10_000 ether);
        registry = new BTXOutpointRegistry(admin, 0);
        reserve = new ManualReserveGate(admin, 0, 1 days);
        verifier = new MockVerifier();
        bridge = new EthereumWBTXBridge(
            IEthereumWBTX(address(token)), verifier, reserve, registry, BRIDGE_ID, BTX_CHAIN_ID, admin, 0
        );

        vm.startPrank(admin);
        token.setBridge(address(bridge));
        registry.grantRole(registry.CLAIMER_ROLE(), address(bridge));
        reserve.grantRole(reserve.REPORTER_ROLE(), admin);
        reserve.reportReserve(1000 ether);
        bridge.grantRole(bridge.GUARDIAN_ROLE(), guardian);
        bridge.setLimits(1_000_000, 1 days, 10, 1 hours, 7 days);
        vm.stopPrank();
    }

    function _params(uint64 amountSat) internal view returns (EthereumWBTXBridge.MintParams memory p) {
        p = EthereumWBTXBridge.MintParams({
            sourceChainId: BTX_CHAIN_ID,
            sourceTxid: keccak256("deposit-tx"),
            sourceVout: 1,
            to: alice,
            amountSat: amountSat,
            expiry: uint64(block.timestamp + 1 days),
            destinationChainId: block.chainid,
            proofMode: PROOF_MODE
        });
    }

    function _dest() internal pure returns (bytes memory) {
        return hex"5220aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    }

    // -------------------------------------------------------------------
    // Verifier rotation: stage -> delay -> execute
    // -------------------------------------------------------------------

    function test_stageVerifierRotationExecutesAfterDelay_verifierUpdatedRotatedEventEmitted() public {
        vm.prank(admin);
        bridge.setRotationDelay(1 days);

        MockVerifier replacement = new MockVerifier();
        vm.prank(admin);
        uint256 id = bridge.stageVerifierRotation(PROOF_MODE, replacement);
        assertEq(bridge.pendingRotationExecuteAfter(id), uint64(block.timestamp + 1 days));
        assertEq(address(bridge.verifiers(PROOF_MODE)), address(verifier));

        vm.warp(block.timestamp + 1 days);
        vm.expectEmit(true, true, true, true);
        emit EthereumWBTXBridge.VerifierRotated(PROOF_MODE, address(verifier), address(replacement));
        vm.prank(admin);
        bridge.executeStagedRotation(id);

        assertEq(address(bridge.verifiers(PROOF_MODE)), address(replacement));
        assertEq(bridge.pendingRotationExecuteAfter(id), 0);
    }

    function test_executeBeforeExecuteAfterReverts_stateUnchanged() public {
        vm.prank(admin);
        bridge.setRotationDelay(1 days);

        MockVerifier replacement = new MockVerifier();
        vm.prank(admin);
        uint256 id = bridge.stageVerifierRotation(PROOF_MODE, replacement);

        vm.prank(admin);
        vm.expectRevert(EthereumWBTXBridge.TooEarly.selector);
        bridge.executeStagedRotation(id);

        assertEq(address(bridge.verifiers(PROOF_MODE)), address(verifier));
        assertEq(bridge.pendingRotationExecuteAfter(id), uint64(block.timestamp + 1 days));
    }

    function test_vetoThenExecuteReverts_stateUnchanged() public {
        vm.prank(admin);
        bridge.setRotationDelay(1 days);

        MockVerifier replacement = new MockVerifier();
        vm.prank(admin);
        uint256 id = bridge.stageVerifierRotation(PROOF_MODE, replacement);

        vm.prank(guardian);
        vm.expectEmit(true, true, false, true);
        emit EthereumWBTXBridge.RotationVetoed(id, guardian);
        bridge.vetoRotation(id);

        vm.warp(block.timestamp + 1 days);
        vm.prank(admin);
        vm.expectRevert(EthereumWBTXBridge.RotationAlreadyVetoed.selector);
        bridge.executeStagedRotation(id);

        assertEq(address(bridge.verifiers(PROOF_MODE)), address(verifier));
    }

    function test_vetoRequiresGuardianRole_nonGuardianReverts() public {
        vm.prank(admin);
        bridge.setRotationDelay(1 days);

        MockVerifier replacement = new MockVerifier();
        vm.prank(admin);
        uint256 id = bridge.stageVerifierRotation(PROOF_MODE, replacement);

        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, alice, bridge.GUARDIAN_ROLE()
            )
        );
        vm.prank(alice);
        bridge.vetoRotation(id);
    }

    // -------------------------------------------------------------------
    // Staged verifier rotation reuses the immediate path's queue/pending guards
    // -------------------------------------------------------------------

    function test_stagedVerifierRotationBlockedWhileQueued_stateUnchanged() public {
        vm.prank(admin);
        bridge.setRotationDelay(0);

        bridge.mint(_params(20), "proof");
        assertEq(bridge.queuedMintWbtx(), 20 * 1e10);

        MockVerifier replacement = new MockVerifier();
        vm.prank(admin);
        uint256 id = bridge.stageVerifierRotation(PROOF_MODE, replacement);

        vm.prank(admin);
        vm.expectRevert(EthereumWBTXBridge.QueuedMintsOutstanding.selector);
        bridge.executeStagedRotation(id);

        assertEq(address(bridge.verifiers(PROOF_MODE)), address(verifier));
        assertEq(bridge.queuedMintWbtx(), 20 * 1e10);
    }

    function test_stagedVerifierRotationBlockedWhileRedeemPending_stateUnchanged() public {
        vm.prank(admin);
        bridge.setRotationDelay(0);

        bridge.mint(_params(10), "proof");
        vm.prank(alice);
        token.approve(address(bridge), 10 * 1e10);
        vm.prank(alice);
        bridge.requestRedeem(10 * 1e10, _dest());
        assertEq(bridge.pendingRedeemWbtx(), 10 * 1e10);

        MockVerifier replacement = new MockVerifier();
        vm.prank(admin);
        uint256 id = bridge.stageVerifierRotation(PROOF_MODE, replacement);

        vm.prank(admin);
        vm.expectRevert(EthereumWBTXBridge.PendingRedeemsOutstanding.selector);
        bridge.executeStagedRotation(id);

        assertEq(address(bridge.verifiers(PROOF_MODE)), address(verifier));
        assertEq(bridge.pendingRedeemWbtx(), 10 * 1e10);
    }

    // -------------------------------------------------------------------
    // Reserve gate rotation: not blocked by pending redeem
    // -------------------------------------------------------------------

    function test_stageReserveGateRotationExecutes_notBlockedByPendingRedeem() public {
        bridge.mint(_params(10), "proof");
        vm.prank(alice);
        token.approve(address(bridge), 10 * 1e10);
        vm.prank(alice);
        bridge.requestRedeem(10 * 1e10, _dest());
        assertEq(bridge.pendingRedeemWbtx(), 10 * 1e10);

        ManualReserveGate replacement = new ManualReserveGate(admin, 0, 1 days);
        vm.prank(admin);
        uint256 id = bridge.stageReserveGateRotation(replacement);

        vm.expectEmit(true, true, false, true);
        emit EthereumWBTXBridge.ReserveGateRotated(address(reserve), address(replacement));
        vm.prank(admin);
        bridge.executeStagedRotation(id);

        assertEq(address(bridge.reserveGate()), address(replacement));
    }

    // -------------------------------------------------------------------
    // At-least-one-mode invariant on the staged path
    // -------------------------------------------------------------------

    function test_stageVerifierRotationToZeroAllowedOnlyIfOtherModeEnabled() public {
        MockVerifier evxVerifier = new MockVerifier();
        evxVerifier.setProofTrustClass(bridge.VERIFIER_CLASS_EVX_LC());
        bytes32 evxMode = bridge.PROOF_MODE_EVX_LC();
        vm.prank(admin);
        bridge.setVerifier(evxMode, evxVerifier);

        vm.prank(admin);
        uint256 id = bridge.stageVerifierRotation(PROOF_MODE, IEthereumWBTXProofVerifier(address(0)));

        vm.prank(admin);
        bridge.executeStagedRotation(id);
        assertEq(address(bridge.verifiers(PROOF_MODE)), address(0));
    }

    function test_disablingLastModeViaStagedPathReverts() public {
        vm.prank(admin);
        vm.expectRevert(EthereumWBTXBridge.ZeroAddress.selector);
        bridge.stageVerifierRotation(PROOF_MODE, IEthereumWBTXProofVerifier(address(0)));
    }

    // -------------------------------------------------------------------
    // Zero delay dev parity
    // -------------------------------------------------------------------

    function test_rotationDelayZeroExecutesImmediately() public {
        assertEq(bridge.rotationDelay(), 0);

        MockVerifier replacement = new MockVerifier();
        vm.prank(admin);
        uint256 id = bridge.stageVerifierRotation(PROOF_MODE, replacement);
        assertEq(bridge.pendingRotationExecuteAfter(id), uint64(block.timestamp));

        vm.prank(admin);
        bridge.executeStagedRotation(id);
        assertEq(address(bridge.verifiers(PROOF_MODE)), address(replacement));
    }

    // -------------------------------------------------------------------
    // Immediate paths also emit the Rotated events (monitor parity)
    // -------------------------------------------------------------------

    function test_immediateSetVerifierEmitsRotatedEvent() public {
        MockVerifier replacement = new MockVerifier();
        vm.expectEmit(true, true, true, true);
        emit EthereumWBTXBridge.VerifierRotated(PROOF_MODE, address(verifier), address(replacement));
        vm.prank(admin);
        bridge.setVerifier(PROOF_MODE, replacement);
    }

    function test_immediateSetReserveGateEmitsRotatedEvent() public {
        ManualReserveGate replacement = new ManualReserveGate(admin, 0, 1 days);
        vm.expectEmit(true, true, false, true);
        emit EthereumWBTXBridge.ReserveGateRotated(address(reserve), address(replacement));
        vm.prank(admin);
        bridge.setReserveGate(replacement);
    }

    // -------------------------------------------------------------------
    // Unknown id
    // -------------------------------------------------------------------

    function test_vetoUnknownIdReverts_NotStaged() public {
        vm.prank(guardian);
        vm.expectRevert(EthereumWBTXBridge.NotStaged.selector);
        bridge.vetoRotation(999);
    }

    function test_executeUnknownIdReverts_NotStaged() public {
        vm.prank(admin);
        vm.expectRevert(EthereumWBTXBridge.NotStaged.selector);
        bridge.executeStagedRotation(999);
    }
}
