// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {BTXOutpointRegistry} from "../contracts/BTXOutpointRegistry.sol";
import {EthereumWBTX} from "../contracts/EthereumWBTX.sol";
import {EthereumWBTXBridge} from "../contracts/EthereumWBTXBridge.sol";
import {IEthereumWBTX} from "../contracts/interfaces/IEthereumWBTX.sol";
import {ManualReserveGate} from "../contracts/reserve/ManualReserveGate.sol";
import {EthereumWBTXCommitteeVerifier} from "../contracts/verifiers/EthereumWBTXCommitteeVerifier.sol";

/// @title EthereumWBTXScaleFixtures
/// @notice ETH-WBTX-R11 (contract half): satoshi-scale, dust, and maxSupply
///         boundary fixtures. Mints go through a REAL bridge mint path with a
///         real M-of-N committee-signed proof (the dev-signer pattern used by
///         `EthereumWBTXBridgeProofBindingTest`), not a stub verifier, so the
///         `amountSat * 1e10` scaling and overflow checks are exercised end to
///         end through `EthereumWBTXBridge` and not just on the token alone.
contract EthereumWBTXScaleFixtures is Test {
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
    uint256 internal constant BRIDGE_ID = 909;
    bytes32 internal constant PROOF_MODE = keccak256("COMMITTEE_V1");
    uint256 internal constant SAT_SCALE = 1e10;

    uint256 internal txidNonce;

    function setUp() public {
        _deploy(0);
    }

    // ---------------------------------------------------------------
    // 1 sat / satoshi-scale mint
    // ---------------------------------------------------------------

    function test_oneSatMintsExactly1e10ThroughRealBridgeMint() public {
        _mintReal(1);

        assertEq(token.balanceOf(alice), 1 * SAT_SCALE);
        assertEq(token.totalSupply(), 1 * SAT_SCALE);
    }

    // ---------------------------------------------------------------
    // uint64.max sat upper bound
    // ---------------------------------------------------------------

    function test_uint64MaxSatMintUncappedComputesWithoutOverflow() public {
        uint64 maxSat = type(uint64).max;
        uint256 expectedWbtx = uint256(maxSat) * SAT_SCALE;

        EthereumWBTXBridge.MintParams memory p = _params(maxSat);
        bridge.mint(p, _proof(bridge.mintDigest(p), 2));

        assertEq(token.balanceOf(alice), expectedWbtx);
        assertEq(token.totalSupply(), expectedWbtx);
    }

    function test_uint64MaxSatMintRevertsWhenCapBelowAmount_stateUnchanged() public {
        uint64 maxSat = type(uint64).max;
        uint256 fullAmount = uint256(maxSat) * SAT_SCALE;
        _deploy(fullAmount - 1);

        EthereumWBTXBridge.MintParams memory p = _params(maxSat);
        bytes memory proof = _proof(bridge.mintDigest(p), 2);
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        vm.expectRevert(EthereumWBTX.MaxSupplyExceeded.selector);
        bridge.mint(p, proof);

        assertEq(token.totalSupply(), 0);
        assertEq(token.balanceOf(alice), 0);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    // ---------------------------------------------------------------
    // requestRedeem dust / boundary
    // ---------------------------------------------------------------

    function test_requestRedeemSubSatoshiAndDustRevert_exactSatoshiSucceeds() public {
        _mintReal(3);

        vm.startPrank(alice);
        token.approve(address(bridge), 3 * SAT_SCALE);

        vm.expectRevert(EthereumWBTXBridge.BadAmount.selector);
        bridge.requestRedeem(SAT_SCALE - 1, hex"5220aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");

        vm.expectRevert(EthereumWBTXBridge.BadAmount.selector);
        bridge.requestRedeem(SAT_SCALE + 1, hex"5220aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");

        vm.expectRevert(EthereumWBTXBridge.BadAmount.selector);
        bridge.requestRedeem(2 * SAT_SCALE - 1, hex"5220aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");

        assertEq(token.balanceOf(alice), 3 * SAT_SCALE);
        assertEq(token.balanceOf(address(bridge)), 0);
        assertEq(bridge.pendingRedeemWbtx(), 0);

        uint256 redeemId = bridge.requestRedeem(SAT_SCALE, hex"5220aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
        vm.stopPrank();

        (
            address from,
            uint256 amountWbtx,
            uint64 amountSat,
            bytes32 destinationHash,
            uint64 requestedAt,
            ,
            bool fulfilled,
            bool refunded
        ) = bridge.redeems(redeemId);
        assertEq(from, alice);
        assertEq(amountWbtx, SAT_SCALE);
        assertEq(amountSat, 1);
        assertEq(destinationHash, sha256(hex"5220aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));
        assertEq(requestedAt, uint64(block.timestamp));
        assertFalse(fulfilled);
        assertFalse(refunded);

        assertEq(bridge.pendingRedeemWbtx(), SAT_SCALE);
        assertEq(token.balanceOf(address(bridge)), SAT_SCALE);
        assertEq(token.balanceOf(alice), 2 * SAT_SCALE);
    }

    // ---------------------------------------------------------------
    // round-trip conservation (mint N sats, redeem N sats)
    // ---------------------------------------------------------------

    function test_roundTripMintRedeemFulfillConservesSupplyExactly() public {
        uint64 amountSat = 42;
        _mintReal(amountSat);
        uint256 amountWbtx = uint256(amountSat) * SAT_SCALE;
        assertEq(token.totalSupply(), amountWbtx);

        vm.startPrank(alice);
        token.approve(address(bridge), amountWbtx);
        uint256 redeemId = bridge.requestRedeem(amountWbtx, hex"5220aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
        vm.stopPrank();

        assertEq(token.balanceOf(alice), 0);
        assertEq(token.balanceOf(address(bridge)), amountWbtx);
        assertEq(token.totalSupply(), amountWbtx);

        uint64 expiry = uint64(block.timestamp + 1 days);
        bytes32 payoutTxid = keccak256("round-trip-fulfill-payout");
        bytes32 fulfillDigest = bridge.redeemFulfillmentDigest(redeemId, payoutTxid, 0, expiry, bridge.PROOF_MODE_COMMITTEE());
        bridge.fulfillRedeem(redeemId, payoutTxid, 0, expiry, bridge.PROOF_MODE_COMMITTEE(), _proof(fulfillDigest, 2));

        // No wei created or destroyed beyond the exact escrowed/burned amount:
        // totalSupply returns exactly to its pre-mint value of zero.
        assertEq(token.totalSupply(), 0);
        assertEq(token.balanceOf(address(bridge)), 0);
        assertEq(token.balanceOf(alice), 0);
        assertEq(bridge.pendingRedeemWbtx(), 0);
    }

    function test_roundTripMintRedeemRefundRestoresSupplyExactly() public {
        uint64 amountSat = 17;
        _mintReal(amountSat);
        uint256 amountWbtx = uint256(amountSat) * SAT_SCALE;
        assertEq(token.totalSupply(), amountWbtx);

        vm.startPrank(alice);
        token.approve(address(bridge), amountWbtx);
        uint256 redeemId = bridge.requestRedeem(amountWbtx, hex"5220aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
        vm.stopPrank();

        vm.warp(block.timestamp + 7 days);
        bridge.refundRedeem(redeemId);

        // Exactly restored: same total supply and the same holder balance as
        // immediately after the original mint, not merely ">=".
        assertEq(token.totalSupply(), amountWbtx);
        assertEq(token.balanceOf(alice), amountWbtx);
        assertEq(token.balanceOf(address(bridge)), 0);
        assertEq(bridge.pendingRedeemWbtx(), 0);
    }

    // ---------------------------------------------------------------
    // maxSupply boundary
    // ---------------------------------------------------------------

    function test_mintExactlyOnCapSucceedsCapPlusOneSatReverts_stateUnchanged() public {
        uint64 capSats = 5;
        uint256 cap = uint256(capSats) * SAT_SCALE;
        _deploy(cap);

        _mintReal(capSats);
        assertEq(token.totalSupply(), cap);

        EthereumWBTXBridge.MintParams memory p = _params(1);
        bytes memory proof = _proof(bridge.mintDigest(p), 2);
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        vm.expectRevert(EthereumWBTX.MaxSupplyExceeded.selector);
        bridge.mint(p, proof);

        assertEq(token.totalSupply(), cap);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    function test_setMaxSupplyBelowCurrentSupplyReverts_stateUnchanged() public {
        _mintReal(10);
        uint256 supply = token.totalSupply();

        vm.prank(admin);
        vm.expectRevert(EthereumWBTX.MaxSupplyBelowCurrent.selector);
        token.setMaxSupply(supply - 1);

        assertEq(token.maxSupply(), 0);
        assertEq(token.totalSupply(), supply);
    }

    // ---------------------------------------------------------------
    // helpers
    // ---------------------------------------------------------------

    function _deploy(uint256 maxSupply_) internal {
        token = new EthereumWBTX(admin, 0, maxSupply_);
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
        // No window cap, no optimistic-queue threshold: every mint in this
        // fixture set executes immediately through `_executeMint`.
        bridge.setLimits(0, 1 days, 0, 0, 7 days);
        vm.stopPrank();
    }

    function _params(uint64 amountSat) internal returns (EthereumWBTXBridge.MintParams memory p) {
        p = EthereumWBTXBridge.MintParams({
            sourceChainId: BTX_CHAIN_ID,
            sourceTxid: keccak256(abi.encode("scale-fixture", txidNonce++)),
            sourceVout: 0,
            to: alice,
            amountSat: amountSat,
            expiry: uint64(block.timestamp + 1 days),
            destinationChainId: block.chainid,
            proofMode: PROOF_MODE
        });
    }

    function _mintReal(uint64 amountSat) internal returns (EthereumWBTXBridge.MintParams memory p) {
        p = _params(amountSat);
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
                if (addrs[j] < addrs[i]) {
                    (addrs[i], addrs[j]) = (addrs[j], addrs[i]);
                }
            }
        }
    }
}
