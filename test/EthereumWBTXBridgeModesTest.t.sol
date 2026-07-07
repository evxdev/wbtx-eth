// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {BTXOutpointRegistry} from "../contracts/BTXOutpointRegistry.sol";
import {EthereumWBTX} from "../contracts/EthereumWBTX.sol";
import {EthereumWBTXBridge} from "../contracts/EthereumWBTXBridge.sol";
import {IEthereumWBTX} from "../contracts/interfaces/IEthereumWBTX.sol";
import {IEthereumWBTXProofVerifier} from "../contracts/interfaces/IEthereumWBTXProofVerifier.sol";
import {ManualReserveGate} from "../contracts/reserve/ManualReserveGate.sol";
import {EthereumWBTXCommitteeVerifier} from "../contracts/verifiers/EthereumWBTXCommitteeVerifier.sol";

contract MockVerifier is IEthereumWBTXProofVerifier {
    bool public mintOk = true;
    bool public redeemOk = true;
    // Defaults to the COMMITTEE class; `evxLcVerifier` below is switched to
    // the EVX_LC class explicitly before it is registered under that mode
    // (ETH-WBTX-R7 class-pinning).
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

/// @notice Bridge-level per-mode verifier registry tests. Uses simple
///         always-true MockVerifiers (with a settable `proofTrustClass()` so
///         they can satisfy ETH-WBTX-R7 class-pinning for whichever mode a
///         test registers them under) for the "which mode is enabled"
///         plumbing tests, and real EthereumWBTXCommitteeVerifier instances
///         (rotated within the COMMITTEE slot — class-pinning restricts a
///         COMMITTEE-class verifier to that slot) for the digest-binding
///         test, since that needs real signature verification to demonstrate a
///         stale digest actually fails.
contract EthereumWBTXBridgeModesTest is Test {
    EthereumWBTX internal token;
    BTXOutpointRegistry internal registry;
    ManualReserveGate internal reserve;
    MockVerifier internal committeeVerifier;
    MockVerifier internal evxLcVerifier;
    EthereumWBTXBridge internal bridge;

    address internal admin = address(0xA11CE);
    address internal alice = address(0x111);

    uint64 internal constant BTX_CHAIN_ID = 1001;
    uint256 internal constant BRIDGE_ID = 77;

    bytes32 internal committeeMode;
    bytes32 internal evxLcMode;

    function setUp() public {
        token = new EthereumWBTX(admin, 0, 10_000 ether);
        registry = new BTXOutpointRegistry(admin, 0);
        reserve = new ManualReserveGate(admin, 0, 1 days);
        committeeVerifier = new MockVerifier();
        bridge = new EthereumWBTXBridge(
            IEthereumWBTX(address(token)), committeeVerifier, reserve, registry, BRIDGE_ID, BTX_CHAIN_ID, admin, 0
        );
        committeeMode = bridge.PROOF_MODE_COMMITTEE();
        evxLcMode = bridge.PROOF_MODE_EVX_LC();

        evxLcVerifier = new MockVerifier();
        evxLcVerifier.setProofTrustClass(bridge.VERIFIER_CLASS_EVX_LC());

        vm.startPrank(admin);
        token.setBridge(address(bridge));
        registry.grantRole(registry.CLAIMER_ROLE(), address(bridge));
        reserve.grantRole(reserve.REPORTER_ROLE(), admin);
        reserve.reportReserve(1_000 ether);
        bridge.setLimits(1_000_000, 1 days, 0, 0, 7 days);
        bridge.setVerifier(evxLcMode, evxLcVerifier);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------------
    // setVerifier mode validation
    // ---------------------------------------------------------------------

    function test_setVerifierUnknownModeReverts() public {
        MockVerifier replacement = new MockVerifier();
        vm.prank(admin);
        vm.expectRevert(EthereumWBTXBridge.BadProofMode.selector);
        bridge.setVerifier(keccak256("FUTURE_MODE"), replacement);
    }

    // ---------------------------------------------------------------------
    // Disable one mode, the other keeps working
    // ---------------------------------------------------------------------

    function test_disableCommitteeWhileEvxLcEnabled_committeeMintFailsEvxLcStillWorks() public {
        vm.prank(admin);
        bridge.setVerifier(committeeMode, IEthereumWBTXProofVerifier(address(0)));

        EthereumWBTXBridge.MintParams memory committeeParams = _params(1, committeeMode, keccak256("modes-committee"));
        vm.expectRevert(EthereumWBTXBridge.BadProofMode.selector);
        bridge.mint(committeeParams, "proof");
        assertEq(token.totalSupply(), 0);

        EthereumWBTXBridge.MintParams memory evxParams = _params(1, evxLcMode, keccak256("modes-evxlc"));
        bridge.mint(evxParams, "proof");
        assertEq(token.totalSupply(), 1e10);
    }

    function test_disablingLastEnabledModeReverts() public {
        vm.startPrank(admin);
        bridge.setVerifier(committeeMode, IEthereumWBTXProofVerifier(address(0)));

        vm.expectRevert(EthereumWBTXBridge.ZeroAddress.selector);
        bridge.setVerifier(evxLcMode, IEthereumWBTXProofVerifier(address(0)));
        vm.stopPrank();

        // EVX_LC is still enabled — a mint through it still works.
        EthereumWBTXBridge.MintParams memory evxParams = _params(1, evxLcMode, keccak256("modes-last-enabled"));
        bridge.mint(evxParams, "proof");
        assertEq(token.totalSupply(), 1e10);
    }

    // ---------------------------------------------------------------------
    // Rotation guards apply to BOTH modes
    // ---------------------------------------------------------------------

    function test_rotationGuardBlocksSetVerifierForBothModesWhileMintQueued() public {
        vm.prank(admin);
        bridge.setLimits(1_000_000, 1 days, 10, 1 hours, 7 days);

        EthereumWBTXBridge.MintParams memory p = _params(20, committeeMode, keccak256("modes-queued"));
        bridge.mint(p, "proof");
        assertEq(bridge.queuedMintWbtx(), 20 * 1e10);

        MockVerifier replacement = new MockVerifier();
        vm.startPrank(admin);
        vm.expectRevert(EthereumWBTXBridge.QueuedMintsOutstanding.selector);
        bridge.setVerifier(committeeMode, replacement);

        vm.expectRevert(EthereumWBTXBridge.QueuedMintsOutstanding.selector);
        bridge.setVerifier(evxLcMode, replacement);
        vm.stopPrank();
    }

    function test_rotationGuardBlocksSetVerifierForBothModesWhileRedeemPending() public {
        EthereumWBTXBridge.MintParams memory p = _params(10, committeeMode, keccak256("modes-pending-redeem"));
        bridge.mint(p, "proof");
        vm.prank(alice);
        token.approve(address(bridge), 10 * 1e10);
        // mint() above used `alice` as recipient via _params; request redeem as alice.
        vm.prank(alice);
        bridge.requestRedeem(10 * 1e10, hex"5220aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");

        MockVerifier replacement = new MockVerifier();
        vm.startPrank(admin);
        vm.expectRevert(EthereumWBTXBridge.PendingRedeemsOutstanding.selector);
        bridge.setVerifier(committeeMode, replacement);

        vm.expectRevert(EthereumWBTXBridge.PendingRedeemsOutstanding.selector);
        bridge.setVerifier(evxLcMode, replacement);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------------
    // mintDigest binds the per-mode verifier address
    // ---------------------------------------------------------------------

    function test_mintDigestBindsPerModeVerifier_rotatingEvxLcVerifierInvalidatesOldProof() public {
        // Register a REAL signature-checking verifier (reusing
        // EthereumWBTXCommitteeVerifier's ECDSA quorum logic) under the
        // COMMITTEE slot to demonstrate the digest-binding property with real
        // crypto. NOTE: prior to ETH-WBTX-R7 this rotated the SAME verifier
        // TYPE into the EVX_LC slot to show the bridge treats every mode's
        // verifier generically; class-pinning now intentionally forbids a
        // COMMITTEE-class verifier from being registered under EVX_LC, so this
        // exercises the property via same-mode rotation instead — rotating
        // COMMITTEE's verifier still invalidates a proof signed against the
        // old verifier's address.
        uint256 pk1 = 0xAAA1;
        uint256 pk2 = 0xAAA2;
        uint256 pk3 = 0xAAA3;
        address[] memory signers = new address[](3);
        signers[0] = vm.addr(pk1);
        signers[1] = vm.addr(pk2);
        signers[2] = vm.addr(pk3);
        _sort(signers);
        EthereumWBTXCommitteeVerifier verifierA = new EthereumWBTXCommitteeVerifier(admin, 0, signers, 2);
        EthereumWBTXCommitteeVerifier verifierB = new EthereumWBTXCommitteeVerifier(admin, 0, signers, 2);

        vm.prank(admin);
        bridge.setVerifier(committeeMode, verifierA);

        EthereumWBTXBridge.MintParams memory p = _params(1, committeeMode, keccak256("modes-digest-binding"));
        bytes32 digestBoundToA = bridge.mintDigest(p);
        bytes memory proofSignedForA = _committeeStyleProof(digestBoundToA, pk1, pk2, pk3, 2);

        // Rotate COMMITTEE's verifier to verifierB — nothing queued/pending, so
        // this is allowed.
        vm.prank(admin);
        bridge.setVerifier(committeeMode, verifierB);

        // The OLD proof was signed over the digest bound to verifierA's
        // address; the bridge now recomputes the digest bound to verifierB's
        // address, which differs, so the signatures no longer validate. Since
        // committeeMode's digest also bakes in `proofMode` (unlike the prior
        // EVX_LC-registration variant of this test), `ecrecover` against the
        // now-mismatched digest yields effectively arbitrary "signer"
        // addresses for these fixed dev keys — which can surface as either
        // the verifier's ordering guard (`NotOrdered`) or a genuine signer
        // mismatch (`BadProof`); either way the stale proof is rejected, so
        // this only pins that SOME revert occurs, not which one.
        vm.expectRevert();
        bridge.mint(p, proofSignedForA);
        assertEq(token.totalSupply(), 0);

        // A freshly-signed proof over the CURRENT (verifierB-bound) digest
        // succeeds.
        bytes32 digestBoundToB = bridge.mintDigest(p);
        assertTrue(digestBoundToB != digestBoundToA);
        bytes memory proofSignedForB = _committeeStyleProof(digestBoundToB, pk1, pk2, pk3, 2);
        bridge.mint(p, proofSignedForB);
        assertEq(token.totalSupply(), 1e10);
    }

    // ---------------------------------------------------------------------
    // fulfillRedeem with disabled/unknown mode
    // ---------------------------------------------------------------------

    function test_fulfillRedeemWithUnknownModeReverts_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _params(10, committeeMode, keccak256("modes-fulfill-unknown"));
        bridge.mint(p, "proof");
        vm.prank(alice);
        token.approve(address(bridge), 10 * 1e10);
        vm.prank(alice);
        uint256 redeemId = bridge.requestRedeem(10 * 1e10, hex"5220aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");

        vm.expectRevert(EthereumWBTXBridge.BadProofMode.selector);
        bridge.fulfillRedeem(redeemId, keccak256("payout"), 0, uint64(block.timestamp + 1 days), keccak256("FUTURE_MODE"), "proof");

        assertEq(bridge.pendingRedeemWbtx(), 10 * 1e10);
    }

    function test_fulfillRedeemWithDisabledModeReverts_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _params(10, committeeMode, keccak256("modes-fulfill-disabled"));
        bridge.mint(p, "proof");

        // Disable COMMITTEE while nothing is queued/pending yet (EVX_LC stays
        // enabled), THEN request the redeem — so the redeem itself is only
        // ever fulfillable through EVX_LC, and attempting COMMITTEE (now
        // disabled) must fail.
        vm.prank(admin);
        bridge.setVerifier(committeeMode, IEthereumWBTXProofVerifier(address(0)));

        vm.prank(alice);
        token.approve(address(bridge), 10 * 1e10);
        vm.prank(alice);
        uint256 redeemId = bridge.requestRedeem(10 * 1e10, hex"5220aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");

        vm.expectRevert(EthereumWBTXBridge.BadProofMode.selector);
        bridge.fulfillRedeem(redeemId, keccak256("payout"), 0, uint64(block.timestamp + 1 days), committeeMode, "proof");

        assertEq(bridge.pendingRedeemWbtx(), 10 * 1e10);
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    function _params(uint64 amountSat, bytes32 proofMode, bytes32 txid)
        internal
        view
        returns (EthereumWBTXBridge.MintParams memory p)
    {
        p = EthereumWBTXBridge.MintParams({
            sourceChainId: BTX_CHAIN_ID,
            sourceTxid: txid,
            sourceVout: 1,
            to: alice,
            amountSat: amountSat,
            expiry: uint64(block.timestamp + 1 days),
            destinationChainId: block.chainid,
            proofMode: proofMode
        });
    }

    function _committeeStyleProof(bytes32 digest, uint256 pk1, uint256 pk2, uint256 pk3, uint256 n)
        internal
        pure
        returns (bytes memory)
    {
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
        bytes[] memory sigs = new bytes[](n);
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
