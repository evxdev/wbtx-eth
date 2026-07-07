// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {BTXOutpointRegistry} from "../contracts/BTXOutpointRegistry.sol";
import {EthereumWBTX} from "../contracts/EthereumWBTX.sol";
import {EthereumWBTXBridge} from "../contracts/EthereumWBTXBridge.sol";
import {IEthereumWBTX} from "../contracts/interfaces/IEthereumWBTX.sol";
import {ManualReserveGate} from "../contracts/reserve/ManualReserveGate.sol";
import {EthereumWBTXCommitteeVerifier} from "../contracts/verifiers/EthereumWBTXCommitteeVerifier.sol";

contract EthereumWBTXBridgeProofBindingTest is Test {
    EthereumWBTX internal token;
    BTXOutpointRegistry internal registry;
    ManualReserveGate internal reserve;
    EthereumWBTXCommitteeVerifier internal verifier;
    EthereumWBTXBridge internal bridge;

    address internal admin = address(0xA11CE);
    address internal alice = address(0x111);
    address internal bob = address(0x222);

    uint256 internal pk1 = 0x1111;
    uint256 internal pk2 = 0x2222;
    uint256 internal pk3 = 0x3333;
    uint64 internal constant BTX_CHAIN_ID = 1001;
    uint256 internal constant BRIDGE_ID = 77;
    bytes32 internal constant PROOF_MODE = keccak256("COMMITTEE_V1");

    function setUp() public {
        (token, registry, reserve, verifier, bridge) = _deployBridge(BRIDGE_ID);
    }

    function test_committeeMintProofRejectsRecipientMutation_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _params(1, alice, keccak256("deposit-recipient"));
        bytes memory proof = _proof(bridge.mintDigest(p), 2);
        p.to = bob;
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        vm.expectRevert(EthereumWBTXBridge.BadProof.selector);
        bridge.mint(p, proof);

        assertEq(token.totalSupply(), 0);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    function test_committeeMintProofRejectsAmountMutation_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _params(1, alice, keccak256("deposit-amount"));
        bytes memory proof = _proof(bridge.mintDigest(p), 2);
        p.amountSat = 2;
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        vm.expectRevert(EthereumWBTXBridge.BadProof.selector);
        bridge.mint(p, proof);

        assertEq(token.totalSupply(), 0);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    function test_committeeMintProofRejectsCrossBridgeReplay_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _params(1, alice, keccak256("deposit-cross-bridge"));
        bytes memory proof = _proof(bridge.mintDigest(p), 2);
        (EthereumWBTX token2, BTXOutpointRegistry registry2,, EthereumWBTXCommitteeVerifier verifier2, EthereumWBTXBridge bridge2) =
            _deployBridge(BRIDGE_ID + 1);
        assertEq(address(verifier2), address(verifier));
        bytes32 key = registry2.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        vm.expectRevert(EthereumWBTXBridge.BadProof.selector);
        bridge2.mint(p, proof);

        assertEq(token2.totalSupply(), 0);
        assertEq(uint8(registry2.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    function test_committeeRedeemProofRejectsPayoutMutation_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _params(10, alice, keccak256("deposit-redeem"));
        bridge.mint(p, _proof(bridge.mintDigest(p), 2));
        vm.prank(alice);
        token.approve(address(bridge), 10 * 1e10);
        vm.prank(alice);
        uint256 redeemId = bridge.requestRedeem(10 * 1e10, hex"5220aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");

        uint64 expiry = uint64(block.timestamp + 1 days);
        bytes memory proof =
            _proof(bridge.redeemFulfillmentDigest(redeemId, keccak256("payout-a"), 0, expiry, PROOF_MODE), 2);

        vm.expectRevert(EthereumWBTXBridge.BadProof.selector);
        bridge.fulfillRedeem(redeemId, keccak256("payout-b"), 0, expiry, PROOF_MODE, proof);

        assertEq(token.totalSupply(), 10 * 1e10);
        assertEq(token.balanceOf(address(bridge)), 10 * 1e10);
        assertEq(bridge.pendingRedeemWbtx(), 10 * 1e10);
    }

    function _deployBridge(uint256 bridgeId_)
        internal
        returns (
            EthereumWBTX token_,
            BTXOutpointRegistry registry_,
            ManualReserveGate reserve_,
            EthereumWBTXCommitteeVerifier verifier_,
            EthereumWBTXBridge bridge_
        )
    {
        token_ = new EthereumWBTX(admin, 0, 10_000 ether);
        registry_ = new BTXOutpointRegistry(admin, 0);
        reserve_ = new ManualReserveGate(admin, 0, 1 days);
        if (address(verifier) == address(0)) {
            address[] memory signers = new address[](3);
            signers[0] = vm.addr(pk1);
            signers[1] = vm.addr(pk2);
            signers[2] = vm.addr(pk3);
            _sort(signers);
            verifier_ = new EthereumWBTXCommitteeVerifier(admin, 0, signers, 2);
        } else {
            verifier_ = verifier;
        }
        bridge_ = new EthereumWBTXBridge(
            IEthereumWBTX(address(token_)),
            verifier_,
            reserve_,
            registry_,
            bridgeId_,
            BTX_CHAIN_ID,
            admin,
            0
        );
        vm.startPrank(admin);
        token_.setBridge(address(bridge_));
        registry_.grantRole(registry_.CLAIMER_ROLE(), address(bridge_));
        reserve_.grantRole(reserve_.REPORTER_ROLE(), admin);
        reserve_.reportReserve(1000 ether);
        bridge_.setLimits(1000, 1 days, 0, 0, 7 days);
        vm.stopPrank();
    }

    function _params(uint64 amountSat, address to, bytes32 txid)
        internal
        view
        returns (EthereumWBTXBridge.MintParams memory p)
    {
        p = EthereumWBTXBridge.MintParams({
            sourceChainId: BTX_CHAIN_ID,
            sourceTxid: txid,
            sourceVout: 1,
            to: to,
            amountSat: amountSat,
            expiry: uint64(block.timestamp + 1 days),
            destinationChainId: block.chainid,
            proofMode: PROOF_MODE
        });
    }

    function _proof(bytes32 digest, uint256 n) internal view returns (bytes memory) {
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
