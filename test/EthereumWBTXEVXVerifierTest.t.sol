// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { Hashes } from "@openzeppelin/contracts/utils/cryptography/Hashes.sol";
import { BTXOutpointRegistry } from "../contracts/BTXOutpointRegistry.sol";
import { EthereumWBTX } from "../contracts/EthereumWBTX.sol";
import { EthereumWBTXBridge } from "../contracts/EthereumWBTXBridge.sol";
import { IEthereumWBTX } from "../contracts/interfaces/IEthereumWBTX.sol";
import { IEthereumWBTXBridgeReader } from "../contracts/interfaces/IEthereumWBTXBridgeReader.sol";
import { IEthereumWBTXProofVerifier } from "../contracts/interfaces/IEthereumWBTXProofVerifier.sol";
import { ManualReserveGate } from "../contracts/reserve/ManualReserveGate.sol";
import { EVXValidatorLightClient } from "../contracts/verifiers/EVXValidatorLightClient.sol";
import { EthereumWBTXCommitteeVerifier } from "../contracts/verifiers/EthereumWBTXCommitteeVerifier.sol";
import { EthereumWBTXEVXVerifier } from "../contracts/verifiers/EthereumWBTXEVXVerifier.sol";

/// @notice Drives the Phase-2 EVX_LC proof path through the REAL bridge, with
///         real vm.sign EVX validator quorum signatures and real Merkle proofs
///         (no verifier mocking) — the committee verifier stays enabled too so
///         the mode-independent-replay guarantee can be exercised end to end.
contract EthereumWBTXEVXVerifierTest is Test {
    EthereumWBTX internal token;
    BTXOutpointRegistry internal registry;
    ManualReserveGate internal reserve;
    EthereumWBTXCommitteeVerifier internal committeeVerifier;
    EVXValidatorLightClient internal lightClient;
    EthereumWBTXEVXVerifier internal evxVerifier;
    EthereumWBTXBridge internal bridge;

    address internal admin = address(0xA11CE);
    address internal alice = address(0x111);

    uint64 internal constant BTX_CHAIN_ID = 1001;
    uint256 internal constant BRIDGE_ID = 77;
    uint64 internal constant EVX_CHAIN_ID = 94212;
    uint64 internal constant MAX_CHECKPOINT_AGE = 1 days;

    uint256[] internal validatorPks;
    address[] internal validatorAddrs;

    uint256 internal committeePk1 = 0x1111;
    uint256 internal committeePk2 = 0x2222;
    uint256 internal committeePk3 = 0x3333;

    function setUp() public {
        token = new EthereumWBTX(admin, 0, 10_000 ether);
        registry = new BTXOutpointRegistry(admin, 0);
        reserve = new ManualReserveGate(admin, 0, 30 days);

        address[] memory committeeSigners = new address[](3);
        committeeSigners[0] = vm.addr(committeePk1);
        committeeSigners[1] = vm.addr(committeePk2);
        committeeSigners[2] = vm.addr(committeePk3);
        _sortAddrs(committeeSigners);
        committeeVerifier = new EthereumWBTXCommitteeVerifier(admin, 0, committeeSigners, 2);

        bridge = new EthereumWBTXBridge(
            IEthereumWBTX(address(token)), committeeVerifier, reserve, registry, BRIDGE_ID, BTX_CHAIN_ID, admin, 0
        );

        (validatorPks, validatorAddrs) = _validatorSet(4);
        lightClient = new EVXValidatorLightClient(admin, 0, EVX_CHAIN_ID, 1, validatorAddrs, 1);
        evxVerifier = new EthereumWBTXEVXVerifier(
            IEthereumWBTXBridgeReader(address(bridge)), lightClient, MAX_CHECKPOINT_AGE, BTX_CHAIN_ID
        );

        vm.startPrank(admin);
        token.setBridge(address(bridge));
        registry.grantRole(registry.CLAIMER_ROLE(), address(bridge));
        reserve.grantRole(reserve.REPORTER_ROLE(), admin);
        reserve.reportReserve(1_000 ether);
        bridge.setLimits(1_000_000, 1 days, 0, 0, 7 days);
        bridge.setVerifier(bridge.PROOF_MODE_EVX_LC(), evxVerifier);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------------
    // Happy path
    // ---------------------------------------------------------------------

    function test_happyPathMintExactAmountAndConsumesOutpoint() public {
        EthereumWBTXBridge.MintParams memory p = _mintParams(3, alice, keccak256("evxlc-deposit-1"), 1);
        bytes32 leaf = evxVerifier.depositLeaf(
            p.sourceChainId, p.sourceTxid, p.sourceVout, p.to, p.amountSat, p.destinationChainId, p.proofMode
        );
        (uint64 height, bytes32[] memory proof) = _checkpointSingleLeaf(leaf);

        bridge.mint(p, abi.encode(p, height, proof));

        assertEq(token.balanceOf(alice), 3e10);
        assertEq(token.totalSupply(), 3e10);
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.Consumed));
    }

    // ---------------------------------------------------------------------
    // Tamper every MintParams field
    // ---------------------------------------------------------------------

    function test_tamperTo_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _mintParams(1, alice, keccak256("evxlc-tamper-to"), 1);
        bytes32 leaf = evxVerifier.depositLeaf(
            p.sourceChainId, p.sourceTxid, p.sourceVout, p.to, p.amountSat, p.destinationChainId, p.proofMode
        );
        (uint64 height, bytes32[] memory proof) = _checkpointSingleLeaf(leaf);
        bytes memory proofBytes = abi.encode(p, height, proof);

        p.to = address(0xBEEF);
        vm.expectRevert(EthereumWBTXBridge.BadProof.selector);
        bridge.mint(p, proofBytes);
        assertEq(token.totalSupply(), 0);
    }

    function test_tamperAmountSat_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _mintParams(1, alice, keccak256("evxlc-tamper-amount"), 1);
        bytes32 leaf = evxVerifier.depositLeaf(
            p.sourceChainId, p.sourceTxid, p.sourceVout, p.to, p.amountSat, p.destinationChainId, p.proofMode
        );
        (uint64 height, bytes32[] memory proof) = _checkpointSingleLeaf(leaf);
        bytes memory proofBytes = abi.encode(p, height, proof);

        p.amountSat = 2;
        vm.expectRevert(EthereumWBTXBridge.BadProof.selector);
        bridge.mint(p, proofBytes);
        assertEq(token.totalSupply(), 0);
    }

    function test_tamperTxid_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _mintParams(1, alice, keccak256("evxlc-tamper-txid"), 1);
        bytes32 leaf = evxVerifier.depositLeaf(
            p.sourceChainId, p.sourceTxid, p.sourceVout, p.to, p.amountSat, p.destinationChainId, p.proofMode
        );
        (uint64 height, bytes32[] memory proof) = _checkpointSingleLeaf(leaf);
        bytes memory proofBytes = abi.encode(p, height, proof);

        p.sourceTxid = keccak256("evxlc-tamper-txid-swap");
        vm.expectRevert(EthereumWBTXBridge.BadProof.selector);
        bridge.mint(p, proofBytes);
        assertEq(token.totalSupply(), 0);
    }

    function test_tamperVout_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _mintParams(1, alice, keccak256("evxlc-tamper-vout"), 1);
        bytes32 leaf = evxVerifier.depositLeaf(
            p.sourceChainId, p.sourceTxid, p.sourceVout, p.to, p.amountSat, p.destinationChainId, p.proofMode
        );
        (uint64 height, bytes32[] memory proof) = _checkpointSingleLeaf(leaf);
        bytes memory proofBytes = abi.encode(p, height, proof);

        p.sourceVout = 2;
        vm.expectRevert(EthereumWBTXBridge.BadProof.selector);
        bridge.mint(p, proofBytes);
        assertEq(token.totalSupply(), 0);
    }

    function test_tamperSourceChainId_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _mintParams(1, alice, keccak256("evxlc-tamper-chain"), 1);
        bytes32 leaf = evxVerifier.depositLeaf(
            p.sourceChainId, p.sourceTxid, p.sourceVout, p.to, p.amountSat, p.destinationChainId, p.proofMode
        );
        (uint64 height, bytes32[] memory proof) = _checkpointSingleLeaf(leaf);
        bytes memory proofBytes = abi.encode(p, height, proof);

        p.sourceChainId = BTX_CHAIN_ID + 1;
        vm.expectRevert(EthereumWBTXBridge.WrongSourceChain.selector);
        bridge.mint(p, proofBytes);
        assertEq(token.totalSupply(), 0);
    }

    function test_tamperExpiry_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _mintParams(1, alice, keccak256("evxlc-tamper-expiry"), 1);
        bytes32 leaf = evxVerifier.depositLeaf(
            p.sourceChainId, p.sourceTxid, p.sourceVout, p.to, p.amountSat, p.destinationChainId, p.proofMode
        );
        (uint64 height, bytes32[] memory proof) = _checkpointSingleLeaf(leaf);
        bytes memory proofBytes = abi.encode(p, height, proof);

        // Still valid (not expired) but different from the signed value, so the
        // mint digest changes and the verifier's digest-binding check fails.
        p.expiry = p.expiry + 1 hours;
        vm.expectRevert(EthereumWBTXBridge.BadProof.selector);
        bridge.mint(p, proofBytes);
        assertEq(token.totalSupply(), 0);
    }

    function test_tamperDestinationChainId_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _mintParams(1, alice, keccak256("evxlc-tamper-destchain"), 1);
        bytes32 leaf = evxVerifier.depositLeaf(
            p.sourceChainId, p.sourceTxid, p.sourceVout, p.to, p.amountSat, p.destinationChainId, p.proofMode
        );
        (uint64 height, bytes32[] memory proof) = _checkpointSingleLeaf(leaf);
        bytes memory proofBytes = abi.encode(p, height, proof);

        p.destinationChainId = block.chainid + 1;
        vm.expectRevert(EthereumWBTXBridge.WrongDestinationChain.selector);
        bridge.mint(p, proofBytes);
        assertEq(token.totalSupply(), 0);
    }

    function test_tamperProofModeToCommittee_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _mintParams(1, alice, keccak256("evxlc-tamper-mode"), 1);
        bytes32 leaf = evxVerifier.depositLeaf(
            p.sourceChainId, p.sourceTxid, p.sourceVout, p.to, p.amountSat, p.destinationChainId, p.proofMode
        );
        (uint64 height, bytes32[] memory proof) = _checkpointSingleLeaf(leaf);
        bytes memory proofBytes = abi.encode(p, height, proof);

        p.proofMode = bridge.PROOF_MODE_COMMITTEE();
        // The COMMITTEE verifier will attempt to abi.decode this EVX_LC-shaped
        // proof as `bytes[]`; either that fails to decode cleanly or the
        // resulting "signatures" are invalid — either way the mint must revert
        // and mint no supply.
        vm.expectRevert();
        bridge.mint(p, proofBytes);
        assertEq(token.totalSupply(), 0);
    }

    // ---------------------------------------------------------------------
    // Merkle / checkpoint edge cases
    // ---------------------------------------------------------------------

    function test_merkleProofForDifferentLeafFails_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _mintParams(1, alice, keccak256("evxlc-wrong-leaf"), 1);

        bytes32 unrelatedLeafA = keccak256("unrelated-leaf-a");
        bytes32 unrelatedLeafB = keccak256("unrelated-leaf-b");
        (uint64 height,, bytes32[] memory proofA, bytes32[] memory proofB) =
            _checkpointTwoLeaves(unrelatedLeafA, unrelatedLeafB);

        // Our params' leaf is not in this tree at all; supplying either
        // sibling as the "proof" must fail verification.
        vm.expectRevert(EthereumWBTXBridge.BadProof.selector);
        bridge.mint(p, abi.encode(p, height, proofB));

        vm.expectRevert(EthereumWBTXBridge.BadProof.selector);
        bridge.mint(p, abi.encode(p, height, proofA));

        assertEq(token.totalSupply(), 0);
    }

    function test_unknownCheckpointHeightReverts_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _mintParams(1, alice, keccak256("evxlc-unknown-height"), 1);
        bytes32[] memory emptyProof = new bytes32[](0);

        // The verifier fails fast on a zero (unknown) checkpoint root before any
        // age lookup, so this surfaces as the bridge's BadProof rather than the
        // light client's UnknownCheckpoint.
        vm.expectRevert(EthereumWBTXBridge.BadProof.selector);
        bridge.mint(p, abi.encode(p, uint64(999), emptyProof));

        assertEq(token.totalSupply(), 0);
    }

    function test_staleCheckpointReverts_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _mintParams(1, alice, keccak256("evxlc-stale"), 1);
        bytes32 leaf = evxVerifier.depositLeaf(
            p.sourceChainId, p.sourceTxid, p.sourceVout, p.to, p.amountSat, p.destinationChainId, p.proofMode
        );
        (uint64 height, bytes32[] memory proof) = _checkpointSingleLeaf(leaf);

        vm.warp(block.timestamp + MAX_CHECKPOINT_AGE + 1);
        // Bump the mint's own expiry so we exercise the checkpoint-age gate,
        // not the unrelated ExpiredProof check; `p` is embedded identically in
        // both the direct call and the proof blob, so mintDigest still matches.
        // NOTE: deliberately `2 days` (not `1 days`, which `_mintParams` also
        // uses) — under via_ir, solc's optimizer does not know `vm.warp` can
        // change `block.timestamp` mid-call (no ordinary external call can),
        // so a second `block.timestamp + 1 days` here would be a textually
        // identical subexpression to the one already evaluated (and inlined)
        // inside `_mintParams` and gets reused as that STALE pre-warp value.
        p.expiry = uint64(block.timestamp + 2 days);
        bytes memory proofBytes = abi.encode(p, height, proof);

        vm.expectRevert(EthereumWBTXBridge.BadProof.selector);
        bridge.mint(p, proofBytes);

        assertEq(token.totalSupply(), 0);
    }

    // ---------------------------------------------------------------------
    // Cross-mode replay
    // ---------------------------------------------------------------------

    function test_crossModeReplayReverts_stateUnchanged() public {
        bytes32 txid = keccak256("evxlc-cross-mode");
        uint32 vout = 3;
        uint64 amountSat = 5;

        // 1) Mint via COMMITTEE_V1 first.
        EthereumWBTXBridge.MintParams memory committeeParams = EthereumWBTXBridge.MintParams({
            sourceChainId: BTX_CHAIN_ID,
            sourceTxid: txid,
            sourceVout: vout,
            to: alice,
            amountSat: amountSat,
            expiry: uint64(block.timestamp + 1 days),
            destinationChainId: block.chainid,
            proofMode: bridge.PROOF_MODE_COMMITTEE()
        });
        bytes memory committeeProof = _committeeProof(bridge.mintDigest(committeeParams), 2);
        bridge.mint(committeeParams, committeeProof);
        uint256 supplyAfterCommittee = token.totalSupply();

        // 2) Attempt the SAME outpoint via EVX_LC with a VALID EVX_LC proof —
        //    the proof itself verifies, but the shared (proof-mode-independent)
        //    replay key was already consumed by the COMMITTEE mint.
        EthereumWBTXBridge.MintParams memory evxParams = EthereumWBTXBridge.MintParams({
            sourceChainId: BTX_CHAIN_ID,
            sourceTxid: txid,
            sourceVout: vout,
            to: alice,
            amountSat: amountSat,
            expiry: uint64(block.timestamp + 1 days),
            destinationChainId: block.chainid,
            proofMode: bridge.PROOF_MODE_EVX_LC()
        });
        bytes32 leaf = evxVerifier.depositLeaf(
            evxParams.sourceChainId,
            evxParams.sourceTxid,
            evxParams.sourceVout,
            evxParams.to,
            evxParams.amountSat,
            evxParams.destinationChainId,
            evxParams.proofMode
        );
        (uint64 height, bytes32[] memory proof) = _checkpointSingleLeaf(leaf);

        vm.expectRevert(BTXOutpointRegistry.AlreadyConsumed.selector);
        bridge.mint(evxParams, abi.encode(evxParams, height, proof));

        assertEq(token.totalSupply(), supplyAfterCommittee);
    }

    // ---------------------------------------------------------------------
    // Redeem fulfillment via EVX_LC
    // ---------------------------------------------------------------------

    function test_redeemFulfillmentHappyPathBurnsEscrow() public {
        _mintEvxLc(10, alice, keccak256("evxlc-redeem-mint"), 1);

        vm.prank(alice);
        token.approve(address(bridge), 10e10);
        vm.prank(alice);
        uint256 redeemId =
            bridge.requestRedeem(10e10, hex"5220aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");

        bytes32 btxTxid = keccak256("evxlc-payout-1");
        uint32 vout = 0;
        uint64 expiry = uint64(block.timestamp + 1 days);
        (,, uint64 amountSat, bytes32 destinationHash,,,,) = bridge.redeems(redeemId);
        bytes32 leaf =
            evxVerifier.payoutLeaf(redeemId, btxTxid, vout, destinationHash, amountSat, bridge.PROOF_MODE_EVX_LC());
        (uint64 height, bytes32[] memory proof) = _checkpointSingleLeaf(leaf);

        bridge.fulfillRedeem(
            redeemId,
            btxTxid,
            vout,
            expiry,
            bridge.PROOF_MODE_EVX_LC(),
            abi.encode(redeemId, btxTxid, vout, expiry, height, proof)
        );

        assertEq(token.balanceOf(address(bridge)), 0);
        assertEq(bridge.pendingRedeemWbtx(), 0);
        assertEq(token.totalSupply(), 0);
    }

    function test_payoutOutpointReplayAcrossSecondRedeemReverts_stateUnchanged() public {
        bytes32 evxLc = bridge.PROOF_MODE_EVX_LC();
        _mintEvxLc(20, alice, keccak256("evxlc-redeem-mint-2"), 1);

        vm.startPrank(alice);
        token.approve(address(bridge), 20e10);
        // Same destination+amount for both, but the V2 payout leaf also binds
        // redeemId. The second fulfill must fail before any state can move.
        uint256 first =
            bridge.requestRedeem(10e10, hex"5220aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
        uint256 second =
            bridge.requestRedeem(10e10, hex"5220aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
        vm.stopPrank();

        bytes32 btxTxid = keccak256("evxlc-shared-payout");
        uint32 vout = 0;
        uint64 expiry = uint64(block.timestamp + 1 days);

        (,, uint64 amountSat1, bytes32 destinationHash1,,,,) = bridge.redeems(first);
        bytes32 leaf = evxVerifier.payoutLeaf(first, btxTxid, vout, destinationHash1, amountSat1, evxLc);
        (uint64 height, bytes32[] memory proof) = _checkpointSingleLeaf(leaf);

        bridge.fulfillRedeem(
            first, btxTxid, vout, expiry, evxLc, abi.encode(first, btxTxid, vout, expiry, height, proof)
        );
        uint256 supplyAfterFirst = token.totalSupply();

        // Second redeem has the SAME destinationHash/amountSat but a different
        // redeemId, so the same leaf/proof pair no longer verifies for it.
        bytes memory secondProof = abi.encode(second, btxTxid, vout, expiry, height, proof);
        vm.expectRevert(EthereumWBTXBridge.BadProof.selector);
        bridge.fulfillRedeem(second, btxTxid, vout, expiry, evxLc, secondProof);

        assertEq(token.totalSupply(), supplyAfterFirst);
    }

    function test_tamperedPayoutLeafFieldsFail_stateUnchanged() public {
        bytes32 evxLc = bridge.PROOF_MODE_EVX_LC();
        _mintEvxLc(10, alice, keccak256("evxlc-redeem-mint-3"), 1);

        vm.prank(alice);
        token.approve(address(bridge), 10e10);
        vm.prank(alice);
        uint256 redeemId =
            bridge.requestRedeem(10e10, hex"5220bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb");

        bytes32 btxTxid = keccak256("evxlc-payout-tamper");
        uint32 vout = 0;
        uint64 expiry = uint64(block.timestamp + 1 days);

        // Checkpoint a leaf for the WRONG destinationHash/amountSat — the
        // verifier recomputes the leaf from the REAL on-chain redeem record,
        // which will not match what is actually committed in the tree.
        bytes32 wrongLeaf = evxVerifier.payoutLeaf(redeemId, btxTxid, vout, keccak256("wrong-destination"), 999, evxLc);
        (uint64 height, bytes32[] memory proof) = _checkpointSingleLeaf(wrongLeaf);
        bytes memory proofBytes = abi.encode(redeemId, btxTxid, vout, expiry, height, proof);

        vm.expectRevert(EthereumWBTXBridge.BadProof.selector);
        bridge.fulfillRedeem(redeemId, btxTxid, vout, expiry, evxLc, proofBytes);

        assertEq(bridge.pendingRedeemWbtx(), 10e10);
        assertEq(token.balanceOf(address(bridge)), 10e10);
    }

    // ---------------------------------------------------------------------
    // Direct-call hardening
    // ---------------------------------------------------------------------

    function test_directCallFromNonBridgeReturnsFalse() public view {
        assertFalse(evxVerifier.verifyMint(keccak256("anything"), hex""));
        assertFalse(evxVerifier.verifyRedeemFulfillment(keccak256("anything"), hex""));
    }

    function test_evxLcDepositLeafFromBridgeARejectedOnBridgeB_stateUnchanged() public {
        EthereumWBTX token2 = new EthereumWBTX(admin, 0, 10_000 ether);
        BTXOutpointRegistry registry2 = new BTXOutpointRegistry(admin, 0);
        ManualReserveGate reserve2 = new ManualReserveGate(admin, 0, 30 days);
        EthereumWBTXBridge bridge2 = new EthereumWBTXBridge(
            IEthereumWBTX(address(token2)),
            committeeVerifier,
            reserve2,
            registry2,
            BRIDGE_ID + 1,
            BTX_CHAIN_ID,
            admin,
            0
        );
        EthereumWBTXEVXVerifier evxVerifier2 = new EthereumWBTXEVXVerifier(
            IEthereumWBTXBridgeReader(address(bridge2)), lightClient, MAX_CHECKPOINT_AGE, BTX_CHAIN_ID
        );

        vm.startPrank(admin);
        token2.setBridge(address(bridge2));
        registry2.grantRole(registry2.CLAIMER_ROLE(), address(bridge2));
        reserve2.grantRole(reserve2.REPORTER_ROLE(), admin);
        reserve2.reportReserve(1_000 ether);
        bridge2.setLimits(1_000_000, 1 days, 0, 0, 7 days);
        bridge2.setVerifier(bridge2.PROOF_MODE_EVX_LC(), evxVerifier2);
        vm.stopPrank();

        bytes32 txid = keccak256("evxlc-cross-bridge-domain");
        EthereumWBTXBridge.MintParams memory p1 = _mintParams(3, alice, txid, 1);
        bytes32 bridgeALeaf = evxVerifier.depositLeaf(
            p1.sourceChainId, p1.sourceTxid, p1.sourceVout, p1.to, p1.amountSat, p1.destinationChainId, p1.proofMode
        );
        (uint64 height, bytes32[] memory proof) = _checkpointSingleLeaf(bridgeALeaf);

        EthereumWBTXBridge.MintParams memory p2 = p1;
        p2.proofMode = bridge2.PROOF_MODE_EVX_LC();
        vm.expectRevert(EthereumWBTXBridge.BadProof.selector);
        bridge2.mint(p2, abi.encode(p2, height, proof));

        assertEq(token2.totalSupply(), 0);
        bytes32 key = registry2.mintKey(p2.sourceChainId, p2.sourceTxid, p2.sourceVout, p2.proofMode);
        assertEq(uint8(registry2.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    function _mintParams(uint64 amountSat, address to, bytes32 txid, uint32 vout)
        internal
        view
        returns (EthereumWBTXBridge.MintParams memory p)
    {
        p = EthereumWBTXBridge.MintParams({
            sourceChainId: BTX_CHAIN_ID,
            sourceTxid: txid,
            sourceVout: vout,
            to: to,
            amountSat: amountSat,
            expiry: uint64(block.timestamp + 1 days),
            destinationChainId: block.chainid,
            proofMode: bridge.PROOF_MODE_EVX_LC()
        });
    }

    function _mintEvxLc(uint64 amountSat, address to, bytes32 txid, uint32 vout) internal {
        EthereumWBTXBridge.MintParams memory p = _mintParams(amountSat, to, txid, vout);
        bytes32 leaf = evxVerifier.depositLeaf(
            p.sourceChainId, p.sourceTxid, p.sourceVout, p.to, p.amountSat, p.destinationChainId, p.proofMode
        );
        (uint64 height, bytes32[] memory proof) = _checkpointSingleLeaf(leaf);
        bridge.mint(p, abi.encode(p, height, proof));
    }

    function _checkpointSingleLeaf(bytes32 leaf) internal returns (uint64 height, bytes32[] memory proof) {
        height = lightClient.latestHeight() + 1;
        bytes32 digest = lightClient.checkpointDigest(height, leaf);
        lightClient.submitCheckpoint(height, leaf, _validatorProof(digest, 3));
        proof = new bytes32[](0);
    }

    function _checkpointTwoLeaves(bytes32 leafA, bytes32 leafB)
        internal
        returns (uint64 height, bytes32 root, bytes32[] memory proofA, bytes32[] memory proofB)
    {
        root = Hashes.commutativeKeccak256(leafA, leafB);
        height = lightClient.latestHeight() + 1;
        bytes32 digest = lightClient.checkpointDigest(height, root);
        lightClient.submitCheckpoint(height, root, _validatorProof(digest, 3));
        proofA = new bytes32[](1);
        proofA[0] = leafB;
        proofB = new bytes32[](1);
        proofB[0] = leafA;
    }

    function _validatorProof(bytes32 digest, uint256 n) internal view returns (bytes[] memory sigs) {
        sigs = new bytes[](n);
        for (uint256 i = 0; i < n; i++) {
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(validatorPks[i], digest);
            sigs[i] = abi.encodePacked(r, s, v);
        }
    }

    function _committeeProof(bytes32 digest, uint256 n) internal view returns (bytes memory) {
        uint256[] memory pks = new uint256[](3);
        pks[0] = committeePk1;
        pks[1] = committeePk2;
        pks[2] = committeePk3;
        address[] memory addrsLocal = new address[](3);
        for (uint256 i = 0; i < 3; i++) {
            addrsLocal[i] = vm.addr(pks[i]);
        }
        for (uint256 i = 0; i < 3; i++) {
            for (uint256 j = i + 1; j < 3; j++) {
                if (addrsLocal[j] < addrsLocal[i]) {
                    (addrsLocal[i], addrsLocal[j]) = (addrsLocal[j], addrsLocal[i]);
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

    function _validatorSet(uint256 n) internal pure returns (uint256[] memory sortedPks, address[] memory sortedAddrs) {
        sortedPks = new uint256[](n);
        sortedAddrs = new address[](n);
        for (uint256 i = 0; i < n; i++) {
            sortedPks[i] = uint256(keccak256(abi.encode("evx-verifier-test-validator", i)));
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

    function _sortAddrs(address[] memory a) internal pure {
        for (uint256 i = 0; i < a.length; i++) {
            for (uint256 j = i + 1; j < a.length; j++) {
                if (a[j] < a[i]) (a[i], a[j]) = (a[j], a[i]);
            }
        }
    }
}
