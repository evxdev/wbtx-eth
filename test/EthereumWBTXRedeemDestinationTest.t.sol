// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { BTXOutpointRegistry } from "../contracts/BTXOutpointRegistry.sol";
import { EthereumWBTX } from "../contracts/EthereumWBTX.sol";
import { EthereumWBTXBridge } from "../contracts/EthereumWBTXBridge.sol";
import { IEthereumWBTX } from "../contracts/interfaces/IEthereumWBTX.sol";
import { ManualReserveGate } from "../contracts/reserve/ManualReserveGate.sol";
import { EthereumWBTXCommitteeVerifier } from "../contracts/verifiers/EthereumWBTXCommitteeVerifier.sol";

/// @notice ETH-WBTX-R5 (post-quantum): the bridge redeem destination must be a
///         BTX P2MR (Pay-to-Merkle-Root, witness v2) scriptPubKey — the only
///         post-quantum output type on the BTX side of this PQ->legacy
///         bridge. Legacy secp256k1 scripts (P2PKH/P2SH/P2WPKH/P2WSH) and
///         Schnorr P2TR are explicitly rejected: paying a redeem to a non-PQ
///         output would defeat the bridge's post-quantum custody. Uses a REAL
///         committee-signed mint/fulfill path (not a stub verifier) for the
///         round-trip test so the sha256(dest) fulfillment-binding property is
///         demonstrated end to end, not just on the token alone.
contract EthereumWBTXRedeemDestinationTest is Test {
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
        bridge.setLimits(0, 1 days, 0, 0, 7 days);
        vm.stopPrank();

        _mintReal(100);
        vm.prank(alice);
        token.approve(address(bridge), type(uint256).max);
    }

    // -------------------------------------------------------------------
    // Valid P2MR destination succeeds (escrows)
    // -------------------------------------------------------------------

    function test_validP2mrDestinationSucceeds() public {
        _assertRedeemEscrows(_p2mr(bytes32(uint256(1))));
    }

    function test_validP2mrDestinationWithDifferentRootSucceeds() public {
        _assertRedeemEscrows(_p2mr(keccak256("some-btx-p2mr-merkle-root")));
    }

    function _assertRedeemEscrows(bytes memory dest) internal {
        uint256 aliceBefore = token.balanceOf(alice);
        vm.prank(alice);
        uint256 redeemId = bridge.requestRedeem(1 * SAT_SCALE, dest);

        assertEq(token.balanceOf(alice), aliceBefore - 1 * SAT_SCALE);
        assertEq(token.balanceOf(address(bridge)), 1 * SAT_SCALE);
        assertEq(bridge.pendingRedeemWbtx(), 1 * SAT_SCALE);
        (,,, bytes32 destinationHash,,,,) = bridge.redeems(redeemId);
        assertEq(destinationHash, sha256(dest));
    }

    // -------------------------------------------------------------------
    // Wrong length reverts, state unchanged
    // -------------------------------------------------------------------

    function test_wrongLength33Reverts_stateUnchanged() public {
        // 34 bytes required; this is 33 (root truncated by one byte).
        bytes memory dest = new bytes(33);
        dest[0] = 0x52;
        dest[1] = 0x20;
        dest[32] = 0xaa;
        _expectBadDestinationStateUnchanged(dest);
    }

    function test_wrongLength35Reverts_stateUnchanged() public {
        // 34 bytes required; this is 35 (one trailing byte too many).
        bytes memory dest = new bytes(35);
        dest[0] = 0x52;
        dest[1] = 0x20;
        dest[34] = 0xaa;
        _expectBadDestinationStateUnchanged(dest);
    }

    function test_wrongLength22Reverts_stateUnchanged() public {
        // A P2WPKH-shaped length (22 bytes) under the P2MR opcode prefix.
        bytes memory dest = new bytes(22);
        dest[0] = 0x52;
        dest[1] = 0x20;
        dest[21] = 0xaa;
        _expectBadDestinationStateUnchanged(dest);
    }

    function test_wrongLength25Reverts_stateUnchanged() public {
        bytes memory dest = new bytes(25);
        dest[0] = 0x52;
        dest[1] = 0x20;
        dest[24] = 0xaa;
        _expectBadDestinationStateUnchanged(dest);
    }

    // -------------------------------------------------------------------
    // Wrong first/second byte reverts, state unchanged
    // -------------------------------------------------------------------

    function test_wrongFirstByteReverts_stateUnchanged() public {
        bytes memory dest = _p2mr(bytes32(uint256(1)));
        dest[0] = 0x51; // OP_1, not OP_2
        _expectBadDestinationStateUnchanged(dest);
    }

    function test_wrongSecondByteReverts_stateUnchanged() public {
        bytes memory dest = _p2mr(bytes32(uint256(1)));
        dest[1] = 0x14; // PUSH20, not PUSH32
        _expectBadDestinationStateUnchanged(dest);
    }

    // -------------------------------------------------------------------
    // All-zero root reverts (unspendable dust-trap), state unchanged
    // -------------------------------------------------------------------

    function test_allZeroRootReverts_stateUnchanged() public {
        _expectBadDestinationStateUnchanged(_p2mr(bytes32(0)));
    }

    // -------------------------------------------------------------------
    // Empty and over-128-byte destinations still revert, state unchanged
    // -------------------------------------------------------------------

    function test_emptyDestinationReverts_stateUnchanged() public {
        _expectBadDestinationStateUnchanged(hex"");
    }

    function test_overLongDestinationReverts_stateUnchanged() public {
        bytes memory dest = new bytes(129);
        dest[0] = 0x52;
        dest[1] = 0x20;
        for (uint256 i = 2; i < dest.length; i++) {
            dest[i] = bytes1(uint8(0xaa));
        }
        _expectBadDestinationStateUnchanged(dest);
    }

    // -------------------------------------------------------------------
    // Legacy (non-post-quantum) scripts explicitly rejected
    // -------------------------------------------------------------------

    function test_p2wpkhLegacyDestinationRejected_stateUnchanged() public {
        // P2WPKH: OP_0 PUSH20 <20-byte hash> — 22 bytes, secp256k1-keyed.
        bytes memory dest = new bytes(22);
        dest[0] = 0x00;
        dest[1] = 0x14;
        for (uint256 i = 2; i < dest.length; i++) {
            dest[i] = bytes1(uint8(0xaa));
        }
        _expectBadDestinationStateUnchanged(dest);
    }

    function test_p2pkhLegacyDestinationRejected_stateUnchanged() public {
        // P2PKH: OP_DUP OP_HASH160 PUSH20 <20-byte hash> OP_EQUALVERIFY
        // OP_CHECKSIG — 25 bytes, secp256k1-keyed.
        bytes memory dest = new bytes(25);
        dest[0] = 0x76;
        dest[1] = 0xa9;
        dest[2] = 0x14;
        for (uint256 i = 3; i < 23; i++) {
            dest[i] = bytes1(uint8(0xaa));
        }
        dest[23] = 0x88;
        dest[24] = 0xac;
        _expectBadDestinationStateUnchanged(dest);
    }

    function test_p2shLegacyDestinationRejected_stateUnchanged() public {
        // P2SH: OP_HASH160 PUSH20 <20-byte script hash> OP_EQUAL — 23 bytes.
        bytes memory dest = new bytes(23);
        dest[0] = 0xa9;
        dest[1] = 0x14;
        for (uint256 i = 2; i < 22; i++) {
            dest[i] = bytes1(uint8(0xaa));
        }
        dest[22] = 0x87;
        _expectBadDestinationStateUnchanged(dest);
    }

    function test_p2wshLegacyDestinationRejected_stateUnchanged() public {
        // P2WSH: OP_0 PUSH32 <32-byte script hash> — 34 bytes (same length as
        // P2MR), but wrong witness version.
        bytes memory dest = new bytes(34);
        dest[0] = 0x00;
        dest[1] = 0x20;
        for (uint256 i = 2; i < dest.length; i++) {
            dest[i] = bytes1(uint8(0xaa));
        }
        _expectBadDestinationStateUnchanged(dest);
    }

    function test_p2trSchnorrDestinationRejected_stateUnchanged() public {
        // P2TR: OP_1 PUSH32 <32-byte x-only pubkey> — 34 bytes (same length
        // as a valid P2MR script), but the wrong witness version (Schnorr
        // secp256k1, not post-quantum).
        bytes memory dest = new bytes(34);
        dest[0] = 0x51;
        dest[1] = 0x20;
        for (uint256 i = 2; i < dest.length; i++) {
            dest[i] = bytes1(uint8(0xaa));
        }
        _expectBadDestinationStateUnchanged(dest);
    }

    function _expectBadDestinationStateUnchanged(bytes memory dest) internal {
        uint256 aliceBefore = token.balanceOf(alice);
        uint256 bridgeBefore = token.balanceOf(address(bridge));
        uint256 pendingBefore = bridge.pendingRedeemWbtx();

        vm.prank(alice);
        vm.expectRevert(EthereumWBTXBridge.BadDestination.selector);
        bridge.requestRedeem(1 * SAT_SCALE, dest);

        assertEq(token.balanceOf(alice), aliceBefore);
        assertEq(token.balanceOf(address(bridge)), bridgeBefore);
        assertEq(bridge.pendingRedeemWbtx(), pendingBefore);
    }

    // -------------------------------------------------------------------
    // Fulfillment binding still holds through a valid P2MR destination
    // -------------------------------------------------------------------

    function test_validDestinationRoundTripFulfillmentBindingHolds() public {
        bytes memory dest = _p2mr(keccak256("redeem-destination-payout-root"));
        vm.prank(alice);
        uint256 redeemId = bridge.requestRedeem(10 * SAT_SCALE, dest);

        assertEq(token.balanceOf(address(bridge)), 10 * SAT_SCALE);
        assertEq(bridge.pendingRedeemWbtx(), 10 * SAT_SCALE);

        uint64 expiry = uint64(block.timestamp + 1 days);
        bytes32 payoutTxid = keccak256("redeem-destination-payout");
        bytes32 fulfillDigest = bridge.redeemFulfillmentDigest(redeemId, payoutTxid, 0, expiry, PROOF_MODE);
        bridge.fulfillRedeem(redeemId, payoutTxid, 0, expiry, PROOF_MODE, _proof(fulfillDigest, 2));

        assertEq(token.balanceOf(address(bridge)), 0);
        assertEq(bridge.pendingRedeemWbtx(), 0);
        (,,,,,, bool fulfilled,) = bridge.redeems(redeemId);
        assertTrue(fulfilled);
    }

    // -------------------------------------------------------------------
    // helpers
    // -------------------------------------------------------------------

    /// @notice Build a valid 34-byte P2MR scriptPubKey (`OP_2 PUSH32 <root>`)
    ///         for a given non-zero 32-byte root.
    function _p2mr(bytes32 root) internal pure returns (bytes memory dest) {
        dest = abi.encodePacked(bytes1(0x52), bytes1(0x20), root);
    }

    function _mintReal(uint64 amountSat) internal {
        EthereumWBTXBridge.MintParams memory p = EthereumWBTXBridge.MintParams({
            sourceChainId: BTX_CHAIN_ID,
            sourceTxid: keccak256(abi.encode("redeem-dest-fixture", txidNonce++)),
            sourceVout: 0,
            to: alice,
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
