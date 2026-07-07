// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {BTXOutpointRegistry} from "../contracts/BTXOutpointRegistry.sol";
import {EthereumWBTX} from "../contracts/EthereumWBTX.sol";
import {EthereumWBTXBridge} from "../contracts/EthereumWBTXBridge.sol";
import {IEthereumWBTX} from "../contracts/interfaces/IEthereumWBTX.sol";
import {ManualReserveGate} from "../contracts/reserve/ManualReserveGate.sol";
import {EthereumWBTXCommitteeVerifier} from "../contracts/verifiers/EthereumWBTXCommitteeVerifier.sol";

/// @notice ETH-WBTX-R5 (M-1 economic race): once a redeem enters its refund
///         window (`block.timestamp >= refundAfter`), it must be resolved by
///         refund ONLY. Allowing fulfillment inside the refund window would
///         let an off-chain relayer's fulfillment and the user's self-refund
///         race in the same window and double-pay the user (once on Ethereum
///         via refund, once on BTX via fulfillment payout).
contract EthereumWBTXRefundWindowTest is Test {
    EthereumWBTX internal token;
    BTXOutpointRegistry internal registry;
    ManualReserveGate internal reserve;
    EthereumWBTXCommitteeVerifier internal verifier;
    EthereumWBTXBridge internal bridge;

    address internal admin = address(0xA11CE);
    address internal alice = address(0x111);

    uint256 internal pk1 = 0x1111;
    uint256 internal pk2 = 0x2222;
    uint256 internal pk3 = 0x3333;

    uint64 internal constant BTX_CHAIN_ID = 1001;
    uint256 internal constant BRIDGE_ID = 606;
    bytes32 internal constant PROOF_MODE = keccak256("COMMITTEE_V1");
    uint256 internal constant SAT_SCALE = 1e10;
    uint64 internal constant REFUND_TIMEOUT = 7 days;

    function setUp() public {
        token = new EthereumWBTX(admin, 0, 10_000 ether);
        registry = new BTXOutpointRegistry(admin, 0);
        reserve = new ManualReserveGate(admin, 0, 0);

        address[] memory signers = new address[](3);
        signers[0] = vm.addr(pk1);
        signers[1] = vm.addr(pk2);
        signers[2] = vm.addr(pk3);
        _sort(signers);
        verifier = new EthereumWBTXCommitteeVerifier(admin, 0, signers, 2);

        bridge = new EthereumWBTXBridge(
            IEthereumWBTX(address(token)), verifier, reserve, registry, BRIDGE_ID, BTX_CHAIN_ID, admin, 0
        );

        vm.startPrank(admin);
        token.setBridge(address(bridge));
        registry.grantRole(registry.CLAIMER_ROLE(), address(bridge));
        reserve.grantRole(reserve.REPORTER_ROLE(), admin);
        reserve.reportReserve(type(uint256).max / 2);
        bridge.setLimits(0, 1 days, 0, 0, REFUND_TIMEOUT);
        vm.stopPrank();

        _mintReal(alice, 100);
        vm.prank(alice);
        token.approve(address(bridge), type(uint256).max);
    }

    // -------------------------------------------------------------------
    // Fulfill strictly before refundAfter succeeds
    // -------------------------------------------------------------------

    function test_fulfillBeforeRefundAfterSucceeds() public {
        uint256 redeemId = _requestRedeem(alice, 10);
        (,,,,, uint64 refundAfter,,) = bridge.redeems(redeemId);
        assertLt(block.timestamp, refundAfter);

        _fulfill(redeemId);

        (,,,,,, bool fulfilled, bool refunded) = bridge.redeems(redeemId);
        assertTrue(fulfilled);
        assertFalse(refunded);
        assertEq(token.balanceOf(address(bridge)), 0);
        assertEq(bridge.pendingRedeemWbtx(), 0);
    }

    function test_fulfillJustBeforeRefundAfterSucceeds() public {
        uint256 redeemId = _requestRedeem(alice, 10);
        (,,,,, uint64 refundAfter,,) = bridge.redeems(redeemId);

        vm.warp(refundAfter - 1);
        _fulfill(redeemId);

        (,,,,,, bool fulfilled,) = bridge.redeems(redeemId);
        assertTrue(fulfilled);
    }

    // -------------------------------------------------------------------
    // Fulfill AT or AFTER refundAfter reverts RefundWindowOpen, state unchanged
    // -------------------------------------------------------------------

    function test_fulfillAtRefundAfterReverts_stateUnchanged() public {
        uint256 redeemId = _requestRedeem(alice, 10);
        (,,,,, uint64 refundAfter,,) = bridge.redeems(redeemId);
        vm.warp(refundAfter);

        uint256 bridgeBalanceBefore = token.balanceOf(address(bridge));
        uint256 pendingBefore = bridge.pendingRedeemWbtx();

        bytes32 payoutTxid = keccak256("refund-window-late-fulfill");
        uint64 expiry = uint64(block.timestamp + 1 days);
        bytes32 digest = bridge.redeemFulfillmentDigest(redeemId, payoutTxid, 0, expiry, PROOF_MODE);
        bytes memory proof = _proof(digest, 2);

        vm.expectRevert(EthereumWBTXBridge.RefundWindowOpen.selector);
        bridge.fulfillRedeem(redeemId, payoutTxid, 0, expiry, PROOF_MODE, proof);

        (,,,,,, bool fulfilled, bool refunded) = bridge.redeems(redeemId);
        assertFalse(fulfilled);
        assertFalse(refunded);
        assertEq(token.balanceOf(address(bridge)), bridgeBalanceBefore);
        assertEq(bridge.pendingRedeemWbtx(), pendingBefore);
    }

    function test_fulfillLongAfterRefundAfterReverts_stateUnchanged() public {
        uint256 redeemId = _requestRedeem(alice, 10);
        (,,,,, uint64 refundAfter,,) = bridge.redeems(redeemId);
        vm.warp(refundAfter + 30 days);

        uint256 bridgeBalanceBefore = token.balanceOf(address(bridge));

        bytes32 payoutTxid = keccak256("refund-window-way-late-fulfill");
        uint64 expiry = uint64(block.timestamp + 1 days);
        bytes32 digest = bridge.redeemFulfillmentDigest(redeemId, payoutTxid, 0, expiry, PROOF_MODE);
        bytes memory proof = _proof(digest, 2);

        vm.expectRevert(EthereumWBTXBridge.RefundWindowOpen.selector);
        bridge.fulfillRedeem(redeemId, payoutTxid, 0, expiry, PROOF_MODE, proof);

        assertEq(token.balanceOf(address(bridge)), bridgeBalanceBefore);
    }

    // -------------------------------------------------------------------
    // After refundAfter, refund succeeds
    // -------------------------------------------------------------------

    function test_refundAfterWindowOpensSucceeds() public {
        uint256 redeemId = _requestRedeem(alice, 10);
        (,,,,, uint64 refundAfter,,) = bridge.redeems(redeemId);
        vm.warp(refundAfter);

        uint256 aliceBefore = token.balanceOf(alice);
        bridge.refundRedeem(redeemId);

        assertEq(token.balanceOf(alice), aliceBefore + 10 * SAT_SCALE);
        (,,,,,, bool fulfilled, bool refunded) = bridge.redeems(redeemId);
        assertFalse(fulfilled);
        assertTrue(refunded);
    }

    // -------------------------------------------------------------------
    // Mutual exclusion: fulfilled cannot be refunded, refunded cannot be
    // fulfilled — both close with RedeemClosed
    // -------------------------------------------------------------------

    function test_fulfilledRedeemCannotLaterBeRefunded() public {
        uint256 redeemId = _requestRedeem(alice, 10);
        _fulfill(redeemId);

        (,,,,, uint64 refundAfter,,) = bridge.redeems(redeemId);
        vm.warp(refundAfter);

        vm.expectRevert(EthereumWBTXBridge.RedeemClosed.selector);
        bridge.refundRedeem(redeemId);
    }

    function test_refundedRedeemCannotLaterBeFulfilled() public {
        uint256 redeemId = _requestRedeem(alice, 10);
        (,,,,, uint64 refundAfter,,) = bridge.redeems(redeemId);
        vm.warp(refundAfter);
        bridge.refundRedeem(redeemId);

        bytes32 payoutTxid = keccak256("refund-window-double-close");
        uint64 expiry = uint64(block.timestamp + 1 days);
        bytes32 digest = bridge.redeemFulfillmentDigest(redeemId, payoutTxid, 0, expiry, PROOF_MODE);
        bytes memory proof = _proof(digest, 2);

        // RedeemClosed (already refunded) fires before RefundWindowOpen would
        // even be reachable — a closed redeem can never re-open either path.
        vm.expectRevert(EthereumWBTXBridge.RedeemClosed.selector);
        bridge.fulfillRedeem(redeemId, payoutTxid, 0, expiry, PROOF_MODE, proof);
    }

    // -------------------------------------------------------------------
    // helpers
    // -------------------------------------------------------------------

    function _requestRedeem(address from, uint64 amountSat) internal returns (uint256 redeemId) {
        bytes memory dest = abi.encodePacked(bytes1(0x52), bytes1(0x20), keccak256(abi.encode("refund-window", from, amountSat, block.timestamp)));
        vm.prank(from);
        redeemId = bridge.requestRedeem(uint256(amountSat) * SAT_SCALE, dest);
    }

    function _fulfill(uint256 redeemId) internal {
        bytes32 payoutTxid = keccak256(abi.encode("refund-window-payout", redeemId));
        uint64 expiry = uint64(block.timestamp + 1 days);
        bytes32 digest = bridge.redeemFulfillmentDigest(redeemId, payoutTxid, 0, expiry, PROOF_MODE);
        bytes memory proof = _proof(digest, 2);
        bridge.fulfillRedeem(redeemId, payoutTxid, 0, expiry, PROOF_MODE, proof);
    }

    function _mintReal(address to, uint64 amountSat) internal {
        EthereumWBTXBridge.MintParams memory p = EthereumWBTXBridge.MintParams({
            sourceChainId: BTX_CHAIN_ID,
            sourceTxid: keccak256(abi.encode("refund-window-fixture", to, amountSat)),
            sourceVout: 0,
            to: to,
            amountSat: amountSat,
            expiry: uint64(block.timestamp + 1 days),
            destinationChainId: block.chainid,
            proofMode: PROOF_MODE
        });
        bridge.mint(p, _proof(bridge.mintDigest(p), 2));
    }

    function _proof(bytes32 digest, uint256 n) internal view returns (bytes memory) {
        bytes[] memory sigs = new bytes[](n);
        uint256[] memory pks = new uint256[](3);
        pks[0] = pk1;
        pks[1] = pk2;
        pks[2] = pk3;
        address[] memory addrs = new address[](3);
        for (uint256 i = 0; i < 3; i++) {
            addrs[i] = vm.addr(pks[i]);
        }
        for (uint256 i = 0; i < 3; i++) {
            for (uint256 j = i + 1; j < 3; j++) {
                if (addrs[j] < addrs[i]) {
                    (addrs[i], addrs[j]) = (addrs[j], addrs[i]);
                    (pks[i], pks[j]) = (pks[j], pks[i]);
                }
            }
        }
        for (uint256 i = 0; i < n; i++) {
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(pks[i], digest);
            sigs[i] = abi.encodePacked(r, s, v);
        }
        return abi.encode(sigs);
    }

    function _sort(address[] memory addrs) internal pure {
        for (uint256 i = 0; i < addrs.length; i++) {
            for (uint256 j = i + 1; j < addrs.length; j++) {
                if (addrs[j] < addrs[i]) (addrs[i], addrs[j]) = (addrs[j], addrs[i]);
            }
        }
    }
}
