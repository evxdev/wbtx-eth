// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { AccessControl } from "@openzeppelin/contracts/access/AccessControl.sol";
import { BTXOutpointRegistry } from "../contracts/BTXOutpointRegistry.sol";
import { EthereumWBTX } from "../contracts/EthereumWBTX.sol";
import { EthereumWBTXBridge } from "../contracts/EthereumWBTXBridge.sol";
import { IEthereumWBTX } from "../contracts/interfaces/IEthereumWBTX.sol";
import { IEthereumWBTXProofVerifier } from "../contracts/interfaces/IEthereumWBTXProofVerifier.sol";
import { IReserveGate } from "../contracts/interfaces/IReserveGate.sol";
import { ManualReserveGate } from "../contracts/reserve/ManualReserveGate.sol";

contract MockVerifier is IEthereumWBTXProofVerifier {
    bool public mintOk = true;
    bool public redeemOk = true;

    function setMintOk(bool ok) external {
        mintOk = ok;
    }

    function setRedeemOk(bool ok) external {
        redeemOk = ok;
    }

    function verifyMint(bytes32, bytes calldata) external view returns (bool) {
        return mintOk;
    }

    function verifyRedeemFulfillment(bytes32, bytes calldata) external view returns (bool) {
        return redeemOk;
    }

    // Every `setVerifier(PROOF_MODE, ...)` call in this file targets the
    // COMMITTEE mode and is always blocked by an earlier
    // Queued/PendingRedeemsOutstanding guard before the ETH-WBTX-R7
    // class-pinning check would run, so a fixed COMMITTEE class is
    // sufficient here (no cross-mode registration in this file).
    function proofTrustClass() external pure returns (bytes32) {
        return keccak256("COMMITTEE");
    }
}

contract EthereumWBTXBridgeTest is Test {
    EthereumWBTX internal token;
    BTXOutpointRegistry internal registry;
    ManualReserveGate internal reserve;
    MockVerifier internal verifier;
    EthereumWBTXBridge internal bridge;

    address internal admin = address(0xA11CE);
    address internal guardian = address(0xB0B);
    address internal pauser = address(0xCAFE);
    address internal alice = address(0x111);
    address internal bob = address(0x222);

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
        bridge.grantRole(bridge.PAUSER_ROLE(), pauser);
        bridge.setLimits(1000, 1 days, 0, 0, 7 days);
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

    function _mint(uint64 amountSat) internal {
        bridge.mint(_params(amountSat), "proof");
    }

    function test_mintMintsExactSatoshiScaleAndConsumesSource() public {
        EthereumWBTXBridge.MintParams memory p = _params(1);
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        bridge.mint(p, "proof");

        assertEq(token.balanceOf(alice), 1e10);
        assertEq(token.totalSupply(), 1e10);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.Consumed));
    }

    function test_mintFailureWrongChain_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _params(2);
        p.destinationChainId = block.chainid + 1;
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        vm.expectRevert(EthereumWBTXBridge.WrongDestinationChain.selector);
        bridge.mint(p, "proof");

        assertEq(token.totalSupply(), 0);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    function test_mintFailureWrongSourceChain_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _params(2);
        p.sourceChainId = BTX_CHAIN_ID + 1;
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        vm.expectRevert(EthereumWBTXBridge.WrongSourceChain.selector);
        bridge.mint(p, "proof");

        assertEq(token.totalSupply(), 0);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    /// @notice X-3 (wBTX two-product reserve reconciliation), invariant
    ///         ETH-WBTX-I-15: mint is EXCLUSIVELY sourced from BTX L1
    ///         (`sourceChainId == btxChainId`). SPEC.md previously (incorrectly)
    ///         described the mint flow as accepting "BTX OR EVX-side wBTX" —
    ///         this test proves the code has ALWAYS rejected an EVX-chain-id
    ///         sourced mint claim, which is exactly the coupling X-3 forbids
    ///         (an EVX-side burn claim would draw Ethereum-wrapper supply
    ///         against the NATIVE reserve, breaking the two-product
    ///         disjointness this design proves). The SPEC.md mismatch is
    ///         corrected as a standalone doc fix; this test pins the REAL,
    ///         already-correct on-chain behavior against the literal EVX
    ///         mainnet/testnet chain ids, not just an arbitrary wrong value.
    function test_mintFailureSourceChainEvxRejected_I15() public {
        uint64[2] memory evxChainIds = [uint64(94212), uint64(94211)]; // EVX mainnet, EVX testnet
        for (uint256 i = 0; i < evxChainIds.length; i++) {
            EthereumWBTXBridge.MintParams memory p = _params(2);
            p.sourceChainId = evxChainIds[i];
            bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

            vm.expectRevert(EthereumWBTXBridge.WrongSourceChain.selector);
            bridge.mint(p, "proof");

            assertEq(token.totalSupply(), 0, "no EVX-sourced mint ever mints");
            assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
        }
    }

    function test_mintFailureBadProof_stateUnchanged() public {
        verifier.setMintOk(false);
        EthereumWBTXBridge.MintParams memory p = _params(2);
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        vm.expectRevert(EthereumWBTXBridge.BadProof.selector);
        bridge.mint(p, "proof");

        assertEq(token.totalSupply(), 0);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    function test_mintReplayReverts_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _params(2);
        bridge.mint(p, "proof");
        uint256 supply = token.totalSupply();

        vm.expectRevert(BTXOutpointRegistry.AlreadyConsumed.selector);
        bridge.mint(p, "proof");

        assertEq(token.totalSupply(), supply);
        assertEq(token.balanceOf(alice), supply);
    }

    function test_mintRejectsUnsupportedProofModeAndCannotReplayOutpoint_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _params(2);
        bridge.mint(p, "proof");
        uint256 supply = token.totalSupply();

        p.proofMode = keccak256("FUTURE_MODE");
        vm.expectRevert(EthereumWBTXBridge.BadProofMode.selector);
        bridge.mint(p, "proof");

        assertEq(token.totalSupply(), supply);
        assertEq(token.balanceOf(alice), supply);
    }

    function test_reserveShortfallReverts_stateUnchanged() public {
        vm.prank(admin);
        reserve.reportReserve(1e10 - 1);

        EthereumWBTXBridge.MintParams memory p = _params(1);
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        vm.expectRevert(EthereumWBTXBridge.ReserveGateUnhealthy.selector);
        bridge.mint(p, "proof");

        assertEq(token.totalSupply(), 0);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    function test_staleReserveReverts() public {
        vm.warp(block.timestamp + 2 days);
        vm.expectRevert(EthereumWBTXBridge.ReserveGateUnhealthy.selector);
        bridge.mint(_params(1), "proof");
    }

    function test_queuedMintReservesCapacityAndSource_thenExecutes() public {
        vm.prank(admin);
        bridge.setLimits(1000, 1 days, 10, 1 hours, 7 days);

        EthereumWBTXBridge.MintParams memory p = _params(20);
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        bridge.mint(p, "proof");
        assertEq(token.totalSupply(), 0);
        assertEq(bridge.queuedMintWbtx(), 20 * 1e10);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.Reserved));

        vm.expectRevert(EthereumWBTXBridge.AlreadyQueued.selector);
        bridge.mint(p, "proof");

        vm.warp(block.timestamp + 1 hours);
        bridge.executeQueuedMint(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        assertEq(bridge.queuedMintWbtx(), 0);
        assertEq(token.balanceOf(alice), 20 * 1e10);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.Consumed));
    }

    function test_queuedMintTooEarlyExpiredAndCancelPathsKeepAccountingConsistent() public {
        vm.prank(admin);
        bridge.setLimits(1000, 1 days, 10, 1 hours, 7 days);

        EthereumWBTXBridge.MintParams memory p = _params(20);
        p.expiry = uint64(block.timestamp + 2 hours);
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);
        bridge.mint(p, "proof");

        vm.expectRevert(EthereumWBTXBridge.TooEarly.selector);
        bridge.executeQueuedMint(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);
        assertEq(bridge.queuedMintWbtx(), 20 * 1e10);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.Reserved));
        assertEq(token.totalSupply(), 0);

        vm.warp(block.timestamp + 3 hours);
        vm.expectRevert(EthereumWBTXBridge.ExpiredProof.selector);
        bridge.executeQueuedMint(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);
        assertEq(bridge.queuedMintWbtx(), 20 * 1e10);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.Reserved));

        vm.prank(guardian);
        bridge.cancelQueuedMint(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);
        assertEq(bridge.queuedMintWbtx(), 0);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    function test_guardianCancelReleasesQueuedSource() public {
        vm.prank(admin);
        bridge.setLimits(1000, 1 days, 10, 1 hours, 7 days);

        EthereumWBTXBridge.MintParams memory p = _params(20);
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);
        bridge.mint(p, "proof");

        vm.prank(guardian);
        bridge.cancelQueuedMint(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        assertEq(bridge.queuedMintWbtx(), 0);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    function test_verifierRotationBlockedWhileQueued() public {
        vm.prank(admin);
        bridge.setLimits(1000, 1 days, 10, 1 hours, 7 days);
        bridge.mint(_params(20), "proof");

        MockVerifier replacement = new MockVerifier();
        vm.prank(admin);
        vm.expectRevert(EthereumWBTXBridge.QueuedMintsOutstanding.selector);
        bridge.setVerifier(PROOF_MODE, IEthereumWBTXProofVerifier(address(replacement)));
    }

    function test_verifierRotationBlockedWhileRedeemPending() public {
        _mint(10);
        vm.prank(alice);
        token.approve(address(bridge), 10 * 1e10);
        vm.prank(alice);
        bridge.requestRedeem(10 * 1e10, hex"5220aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");

        MockVerifier replacement = new MockVerifier();
        vm.prank(admin);
        vm.expectRevert(EthereumWBTXBridge.PendingRedeemsOutstanding.selector);
        bridge.setVerifier(PROOF_MODE, IEthereumWBTXProofVerifier(address(replacement)));
    }

    function test_refundTimeoutCannotBeZeroOrReducedWhileRedeemPending() public {
        vm.prank(admin);
        vm.expectRevert(EthereumWBTXBridge.BadRefundTimeout.selector);
        bridge.setLimits(1000, 1 days, 0, 0, 0);

        _mint(10);
        vm.prank(alice);
        token.approve(address(bridge), 10 * 1e10);
        vm.prank(alice);
        uint256 redeemId =
            bridge.requestRedeem(10 * 1e10, hex"5220aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");

        vm.prank(admin);
        vm.expectRevert(EthereumWBTXBridge.PendingRedeemsOutstanding.selector);
        bridge.setLimits(1000, 1 days, 0, 0, 1 days);

        vm.warp(block.timestamp + 1 days);
        vm.expectRevert(EthereumWBTXBridge.RefundTooEarly.selector);
        bridge.refundRedeem(redeemId);

        vm.warp(block.timestamp + 6 days);
        bridge.refundRedeem(redeemId);
        assertEq(token.balanceOf(alice), 10 * 1e10);
    }

    function test_windowCapExceededRollsBackReplaySupplyAndWindowState() public {
        vm.prank(admin);
        bridge.setLimits(5, 1 days, 0, 0, 7 days);

        EthereumWBTXBridge.MintParams memory first = _params(4);
        bridge.mint(first, "proof");
        assertEq(bridge.windowMintedSat(), 4);

        EthereumWBTXBridge.MintParams memory second = _params(2);
        second.sourceTxid = keccak256("second-deposit");
        bytes32 key = registry.mintKey(second.sourceChainId, second.sourceTxid, second.sourceVout, second.proofMode);

        vm.expectRevert(EthereumWBTXBridge.WindowCapExceeded.selector);
        bridge.mint(second, "proof");

        assertEq(token.totalSupply(), 4 * 1e10);
        assertEq(token.balanceOf(alice), 4 * 1e10);
        assertEq(bridge.windowMintedSat(), 4);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    function test_pendingRedeemCountsAgainstReserveOnNextMint_stateUnchanged() public {
        _mint(10);
        vm.prank(alice);
        token.approve(address(bridge), 10 * 1e10);
        vm.prank(alice);
        bridge.requestRedeem(10 * 1e10, hex"5220aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");

        vm.prank(admin);
        reserve.reportReserve(10 * 1e10);

        EthereumWBTXBridge.MintParams memory p = _params(1);
        p.sourceTxid = keccak256("pending-reserve-shortfall");
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        vm.expectRevert(EthereumWBTXBridge.ReserveGateUnhealthy.selector);
        bridge.mint(p, "proof");

        assertEq(token.totalSupply(), 10 * 1e10);
        assertEq(token.balanceOf(address(bridge)), 10 * 1e10);
        assertEq(bridge.pendingRedeemWbtx(), 10 * 1e10);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    function test_redeemEscrowsThenFulfillBurns() public {
        _mint(100);
        vm.prank(alice);
        token.approve(address(bridge), 50 * 1e10);

        vm.prank(alice);
        uint256 redeemId =
            bridge.requestRedeem(50 * 1e10, hex"5220aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");

        assertEq(token.balanceOf(address(bridge)), 50 * 1e10);
        assertEq(bridge.pendingRedeemWbtx(), 50 * 1e10);
        assertEq(token.totalSupply(), 100 * 1e10);

        uint64 expiry = uint64(block.timestamp + 1 days);
        bridge.fulfillRedeem(redeemId, keccak256("payout"), 0, expiry, PROOF_MODE, "proof");

        assertEq(token.balanceOf(address(bridge)), 0);
        assertEq(bridge.pendingRedeemWbtx(), 0);
        assertEq(token.totalSupply(), 50 * 1e10);
    }

    function test_redeemRejectsSubSatoshiAndDust_stateUnchanged() public {
        _mint(2);
        vm.prank(alice);
        token.approve(address(bridge), 2 * 1e10);

        vm.prank(alice);
        vm.expectRevert(EthereumWBTXBridge.BadAmount.selector);
        bridge.requestRedeem(1e10 - 1, hex"5220aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");

        vm.prank(alice);
        vm.expectRevert(EthereumWBTXBridge.BadAmount.selector);
        bridge.requestRedeem(1e10 + 1, hex"5220aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");

        assertEq(token.balanceOf(alice), 2 * 1e10);
        assertEq(token.balanceOf(address(bridge)), 0);
    }

    function test_refundAfterTimeoutReturnsEscrowAndCannotDoubleClose() public {
        _mint(10);
        vm.prank(alice);
        token.approve(address(bridge), 10 * 1e10);
        vm.prank(alice);
        uint256 redeemId =
            bridge.requestRedeem(10 * 1e10, hex"5220aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");

        vm.expectRevert(EthereumWBTXBridge.RefundTooEarly.selector);
        bridge.refundRedeem(redeemId);

        vm.warp(block.timestamp + 7 days);
        bridge.refundRedeem(redeemId);

        assertEq(token.balanceOf(alice), 10 * 1e10);
        assertEq(token.balanceOf(address(bridge)), 0);
        assertEq(bridge.pendingRedeemWbtx(), 0);

        vm.expectRevert(EthereumWBTXBridge.RedeemClosed.selector);
        bridge.refundRedeem(redeemId);
    }

    function test_fulfillRequiresValidProofAndUniquePayout() public {
        _mint(10);
        vm.prank(alice);
        token.approve(address(bridge), 10 * 1e10);
        vm.prank(alice);
        uint256 redeemId =
            bridge.requestRedeem(10 * 1e10, hex"5220aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");

        verifier.setRedeemOk(false);
        uint64 expiry = uint64(block.timestamp + 1 days);
        vm.expectRevert(EthereumWBTXBridge.BadProof.selector);
        bridge.fulfillRedeem(redeemId, keccak256("payout"), 0, expiry, PROOF_MODE, "proof");
        assertEq(token.balanceOf(address(bridge)), 10 * 1e10);

        verifier.setRedeemOk(true);
        bridge.fulfillRedeem(redeemId, keccak256("payout"), 0, expiry, PROOF_MODE, "proof");

        vm.expectRevert(EthereumWBTXBridge.RedeemClosed.selector);
        bridge.fulfillRedeem(redeemId, keccak256("payout"), 0, expiry, PROOF_MODE, "proof");
    }

    function test_duplicatePayoutCannotFulfillSecondRedeem_stateUnchanged() public {
        _mint(20);
        vm.startPrank(alice);
        token.approve(address(bridge), 20 * 1e10);
        uint256 first =
            bridge.requestRedeem(10 * 1e10, hex"5220aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
        uint256 second =
            bridge.requestRedeem(10 * 1e10, hex"5220bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb");
        vm.stopPrank();

        uint64 expiry = uint64(block.timestamp + 1 days);
        bytes32 payout = keccak256("same-payout");
        bridge.fulfillRedeem(first, payout, 0, expiry, PROOF_MODE, "proof");
        uint256 supplyAfterFirst = token.totalSupply();
        uint256 pendingAfterFirst = bridge.pendingRedeemWbtx();

        vm.expectRevert(BTXOutpointRegistry.AlreadyConsumed.selector);
        bridge.fulfillRedeem(second, payout, 0, expiry, PROOF_MODE, "proof");

        assertEq(token.totalSupply(), supplyAfterFirst);
        assertEq(token.balanceOf(address(bridge)), 10 * 1e10);
        assertEq(bridge.pendingRedeemWbtx(), pendingAfterFirst);
    }

    function test_redeemPauseBlocksRequestButFulfillAndRefundRemainAvailable() public {
        _mint(20);
        vm.startPrank(alice);
        token.approve(address(bridge), 20 * 1e10);
        uint256 fulfillId =
            bridge.requestRedeem(10 * 1e10, hex"5220aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
        uint256 refundId =
            bridge.requestRedeem(10 * 1e10, hex"5220bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb");
        vm.stopPrank();

        vm.prank(pauser);
        bridge.setRedeemPaused(true);

        vm.prank(alice);
        vm.expectRevert(EthereumWBTXBridge.RedeemPaused.selector);
        bridge.requestRedeem(1e10, hex"5220bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb");

        bridge.fulfillRedeem(fulfillId, keccak256("payout"), 0, uint64(block.timestamp + 1 days), PROOF_MODE, "proof");
        assertEq(token.totalSupply(), 10 * 1e10);

        vm.warp(block.timestamp + 7 days);
        bridge.refundRedeem(refundId);
        assertEq(token.balanceOf(alice), 10 * 1e10);
        assertEq(bridge.pendingRedeemWbtx(), 0);
    }

    function test_pausingMintDoesNotFreezeTokenTransfers() public {
        _mint(10);

        vm.prank(pauser);
        bridge.setMintPaused(true);
        vm.expectRevert(EthereumWBTXBridge.MintPaused.selector);
        bridge.mint(_params(1), "proof");

        vm.prank(alice);
        assertTrue(token.transfer(bob, 2 * 1e10));
        assertEq(token.balanceOf(bob), 2 * 1e10);
    }
}
