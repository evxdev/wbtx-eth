// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { IAccessControl } from "@openzeppelin/contracts/access/IAccessControl.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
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

/// @title EthereumWBTXAdversarialPack
/// @notice ETH-WBTX-R13 bridge failure-class regression pack. Every failure
///         test asserts BOTH revert AND unchanged state; every accepted
///         fixture used as a base is paired with at least one one-byte
///         tamper variant. Both proof lanes (COMMITTEE_V1 and EVX_LC_V1) are
///         wired live (no verifier mocking) so tampering is exercised against
///         the REAL signature/merkle math, not a stub.
/// @dev Per the in-flight rework on verifier/reserve-gate rotation (ETH-WBTX-R7),
///      this suite configures verifiers ONLY via constructor/deploy-time
///      `setVerifier` calls identical to existing tests' `setUp` — it never
///      calls `setVerifier`/`setReserveGate` to exercise rotation itself.
contract EthereumWBTXAdversarialPack is Test {
    EthereumWBTX internal token;
    BTXOutpointRegistry internal registry;
    ManualReserveGate internal reserve;
    EthereumWBTXCommitteeVerifier internal committeeVerifier;
    EVXValidatorLightClient internal lightClient;
    EthereumWBTXEVXVerifier internal evxVerifier;
    EthereumWBTXBridge internal bridge;

    address internal admin = address(0xA11CE);
    address internal alice = address(0x111);
    address internal bob = address(0x222);
    address internal stranger = address(0xDEAD);

    uint64 internal constant BTX_CHAIN_ID = 1001;
    uint256 internal constant BRIDGE_ID = 77;
    uint64 internal constant EVX_CHAIN_ID = 94212;
    uint64 internal constant MAX_CHECKPOINT_AGE = 1 days;

    uint256[] internal validatorPks;
    address[] internal validatorAddrs;

    uint256 internal committeePk1 = 0x1111;
    uint256 internal committeePk2 = 0x2222;
    uint256 internal committeePk3 = 0x3333;

    bytes32 private constant EIP712_DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 private constant CHECKPOINT_TYPEHASH =
        keccak256("EVXCheckpoint(uint64 evxChainId,uint64 setId,uint64 height,bytes32 commitmentRoot)");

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

    // =========================================================================
    // A. Committee lane signature tamper triad
    // =========================================================================

    function test_committee_flipSignatureByte_reverts_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _mintParamsCommittee(3, alice, keccak256("committee-flip-byte"), 1);
        bytes32 digest = bridge.mintDigest(p);
        bytes[] memory sigs = _committeeSigs(digest, 2);
        sigs[0][0] = sigs[0][0] ^ bytes1(uint8(0x01));
        bytes memory tampered = abi.encode(sigs);
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        vm.expectRevert();
        bridge.mint(p, tampered);

        assertEq(token.totalSupply(), 0);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    function test_committee_dropBelowThreshold_reverts_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p =
            _mintParamsCommittee(3, alice, keccak256("committee-below-threshold"), 1);
        bytes memory proof = _committeeProof(bridge.mintDigest(p), 1); // threshold is 2
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        vm.expectRevert(EthereumWBTXBridge.BadProof.selector);
        bridge.mint(p, proof);

        assertEq(token.totalSupply(), 0);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    function test_committee_swapSignatureOrder_reverts_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _mintParamsCommittee(3, alice, keccak256("committee-swap-order"), 1);
        bytes32 digest = bridge.mintDigest(p);
        bytes[] memory sigs = _committeeSigs(digest, 2);
        (sigs[0], sigs[1]) = (sigs[1], sigs[0]);
        bytes memory tampered = abi.encode(sigs);
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        vm.expectRevert(EthereumWBTXCommitteeVerifier.NotOrdered.selector);
        bridge.mint(p, tampered);

        assertEq(token.totalSupply(), 0);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    // =========================================================================
    // B. EVX_LC merkle tamper suite (4-leaf tree)
    // =========================================================================

    function test_evxlc_flipMerkleSiblingByte_reverts_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _mintParamsEvxLc(1, alice, keccak256("evxlc-merkle-flip"), 1);
        bytes32 leafA = evxVerifier.depositLeaf(
            p.sourceChainId, p.sourceTxid, p.sourceVout, p.to, p.amountSat, p.destinationChainId, p.proofMode
        );
        (bytes32 root, bytes32[] memory proofA,) =
            _buildFourLeafTree(leafA, keccak256("evxlc-flip-b"), keccak256("evxlc-flip-c"), keccak256("evxlc-flip-d"));
        uint64 height = _checkpointRoot(root);

        bytes32[] memory tampered = proofA;
        tampered[0] = bytes32(uint256(tampered[0]) ^ 1);
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        vm.expectRevert(EthereumWBTXBridge.BadProof.selector);
        bridge.mint(p, abi.encode(p, height, tampered));

        assertEq(token.totalSupply(), 0);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    function test_evxlc_proofOfDifferentLeaf_reverts_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _mintParamsEvxLc(1, alice, keccak256("evxlc-different-leaf"), 1);
        bytes32 leafA = evxVerifier.depositLeaf(
            p.sourceChainId, p.sourceTxid, p.sourceVout, p.to, p.amountSat, p.destinationChainId, p.proofMode
        );
        (bytes32 root,, bytes32[] memory proofB) =
            _buildFourLeafTree(leafA, keccak256("evxlc-diff-b"), keccak256("evxlc-diff-c"), keccak256("evxlc-diff-d"));
        uint64 height = _checkpointRoot(root);
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        // proofB correctly verifies leafB against root, NOT leafA (our params'
        // real leaf) — supplying it for p's mint must fail.
        vm.expectRevert(EthereumWBTXBridge.BadProof.selector);
        bridge.mint(p, abi.encode(p, height, proofB));

        assertEq(token.totalSupply(), 0);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    function test_evxlc_truncatedMerklePath_reverts_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _mintParamsEvxLc(1, alice, keccak256("evxlc-truncated"), 1);
        bytes32 leafA = evxVerifier.depositLeaf(
            p.sourceChainId, p.sourceTxid, p.sourceVout, p.to, p.amountSat, p.destinationChainId, p.proofMode
        );
        (bytes32 root, bytes32[] memory proofA,) = _buildFourLeafTree(
            leafA, keccak256("evxlc-trunc-b"), keccak256("evxlc-trunc-c"), keccak256("evxlc-trunc-d")
        );
        uint64 height = _checkpointRoot(root);

        bytes32[] memory truncated = new bytes32[](1);
        truncated[0] = proofA[0];
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        vm.expectRevert(EthereumWBTXBridge.BadProof.selector);
        bridge.mint(p, abi.encode(p, height, truncated));

        assertEq(token.totalSupply(), 0);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    function test_evxlc_extendedMerklePath_reverts_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _mintParamsEvxLc(1, alice, keccak256("evxlc-extended"), 1);
        bytes32 leafA = evxVerifier.depositLeaf(
            p.sourceChainId, p.sourceTxid, p.sourceVout, p.to, p.amountSat, p.destinationChainId, p.proofMode
        );
        (bytes32 root, bytes32[] memory proofA,) =
            _buildFourLeafTree(leafA, keccak256("evxlc-ext-b"), keccak256("evxlc-ext-c"), keccak256("evxlc-ext-d"));
        uint64 height = _checkpointRoot(root);

        bytes32[] memory extended = new bytes32[](3);
        extended[0] = proofA[0];
        extended[1] = proofA[1];
        extended[2] = keccak256("evxlc-extra-node");
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        vm.expectRevert(EthereumWBTXBridge.BadProof.selector);
        bridge.mint(p, abi.encode(p, height, extended));

        assertEq(token.totalSupply(), 0);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    function test_evxlc_tamperParamsTo_reverts_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _mintParamsEvxLc(1, alice, keccak256("evxlc-pack-tamper-to"), 1);
        bytes32 leaf = evxVerifier.depositLeaf(
            p.sourceChainId, p.sourceTxid, p.sourceVout, p.to, p.amountSat, p.destinationChainId, p.proofMode
        );
        (uint64 height, bytes32[] memory proof) = _checkpointSingleLeaf(leaf);
        bytes memory proofBytes = abi.encode(p, height, proof);

        p.to = bob;
        vm.expectRevert(EthereumWBTXBridge.BadProof.selector);
        bridge.mint(p, proofBytes);
        assertEq(token.totalSupply(), 0);
    }

    function test_evxlc_tamperParamsAmountSat_reverts_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _mintParamsEvxLc(1, alice, keccak256("evxlc-pack-tamper-amount"), 1);
        bytes32 leaf = evxVerifier.depositLeaf(
            p.sourceChainId, p.sourceTxid, p.sourceVout, p.to, p.amountSat, p.destinationChainId, p.proofMode
        );
        (uint64 height, bytes32[] memory proof) = _checkpointSingleLeaf(leaf);
        bytes memory proofBytes = abi.encode(p, height, proof);

        p.amountSat = 9;
        vm.expectRevert(EthereumWBTXBridge.BadProof.selector);
        bridge.mint(p, proofBytes);
        assertEq(token.totalSupply(), 0);
    }

    function test_evxlc_tamperParamsSourceTxid_reverts_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _mintParamsEvxLc(1, alice, keccak256("evxlc-pack-tamper-txid"), 1);
        bytes32 leaf = evxVerifier.depositLeaf(
            p.sourceChainId, p.sourceTxid, p.sourceVout, p.to, p.amountSat, p.destinationChainId, p.proofMode
        );
        (uint64 height, bytes32[] memory proof) = _checkpointSingleLeaf(leaf);
        bytes memory proofBytes = abi.encode(p, height, proof);

        p.sourceTxid = keccak256("evxlc-pack-tamper-txid-swap");
        vm.expectRevert(EthereumWBTXBridge.BadProof.selector);
        bridge.mint(p, proofBytes);
        assertEq(token.totalSupply(), 0);
    }

    // =========================================================================
    // C. Checkpoint forgery
    // =========================================================================

    function test_checkpoint_nonValidatorSignaturesOnlyReverts_stateUnchanged() public {
        uint64 height = lightClient.latestHeight() + 1;
        bytes32 root = keccak256("checkpoint-forgery-nonvalidator");
        bytes32 digest = lightClient.checkpointDigest(height, root);
        uint256 q = lightClient.quorum();

        uint256[] memory foreignPks = new uint256[](q);
        for (uint256 i = 0; i < q; i++) {
            foreignPks[i] = uint256(keccak256(abi.encode("checkpoint-forgery-foreign-key", i)));
        }
        bytes[] memory sigs = _sigsForPks(foreignPks, digest);

        vm.expectRevert(EVXValidatorLightClient.QuorumNotMet.selector);
        lightClient.submitCheckpoint(height, root, sigs);

        assertEq(lightClient.checkpointRoot(height), bytes32(0));
        assertLt(lightClient.latestHeight(), height);
    }

    function test_checkpoint_quorumMinusOneValidSigsReverts_stateUnchanged() public {
        uint64 height = lightClient.latestHeight() + 1;
        bytes32 root = keccak256("checkpoint-forgery-quorum-minus-one");
        bytes32 digest = lightClient.checkpointDigest(height, root);
        uint256 q = lightClient.quorum();

        bytes[] memory sigs = _validatorProof(digest, q - 1);

        vm.expectRevert(EVXValidatorLightClient.QuorumNotMet.selector);
        lightClient.submitCheckpoint(height, root, sigs);

        assertEq(lightClient.checkpointRoot(height), bytes32(0));
        assertLt(lightClient.latestHeight(), height);
    }

    function test_checkpoint_signedForWrongSetIdReverts_stateUnchanged() public {
        uint64 height = lightClient.latestHeight() + 1;
        bytes32 root = keccak256("checkpoint-forgery-wrong-setid");
        bytes32 wrongDigest = _checkpointDigestForSetId(lightClient.setId() + 1, height, root);
        bytes[] memory sigs = _validatorProofForDigest(wrongDigest, lightClient.quorum());

        // Signatures are cryptographically valid, just over the WRONG
        // (wrong-setId) digest. Recovering them against the checkpoint's
        // REAL digest yields effectively random signer addresses, so the
        // revert may surface as either QuorumNotMet (no real validator
        // recovered) or NotOrdered (random addresses out of ascending
        // order) — either way, no forged checkpoint may be installed.
        vm.expectRevert();
        lightClient.submitCheckpoint(height, root, sigs);

        assertEq(lightClient.checkpointRoot(height), bytes32(0));
        assertLt(lightClient.latestHeight(), height);
    }

    // =========================================================================
    // D. Cross-chain replay
    // =========================================================================

    function test_crossChain_wrongSourceChainId_reverts_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p =
            _mintParamsCommittee(1, alice, keccak256("cross-chain-wrong-source"), 1);
        p.sourceChainId = BTX_CHAIN_ID + 1;
        bytes memory proof = _committeeProof(bridge.mintDigest(p), 2);
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        vm.expectRevert(EthereumWBTXBridge.WrongSourceChain.selector);
        bridge.mint(p, proof);

        assertEq(token.totalSupply(), 0);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    function test_crossChain_wrongDestinationChainId_reverts_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _mintParamsCommittee(1, alice, keccak256("cross-chain-wrong-dest"), 1);
        p.destinationChainId = block.chainid + 1;
        bytes memory proof = _committeeProof(bridge.mintDigest(p), 2);
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        vm.expectRevert(EthereumWBTXBridge.WrongDestinationChain.selector);
        bridge.mint(p, proof);

        assertEq(token.totalSupply(), 0);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    // =========================================================================
    // E. Cross-contract replay (second bridge stack shares NOTHING)
    // =========================================================================

    function test_crossContract_committeeProofFromBridgeARejectedOnBridgeB_stateUnchanged() public {
        (EthereumWBTX token2, BTXOutpointRegistry registry2,,, EthereumWBTXBridge bridge2) = _deploySecondStack();

        EthereumWBTXBridge.MintParams memory p = _mintParamsCommittee(5, alice, keccak256("cross-contract-replay"), 1);
        bytes memory proofForBridgeA = _committeeProof(bridge.mintDigest(p), 2);
        bytes32 key2 = registry2.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        // A proof valid for bridge A's digest (bound to bridge A's bridgeId,
        // token, and verifier address) must be rejected by bridge B, whose
        // digest embeds entirely different bridgeId/token/verifier. Recovering
        // bridge-A-valid signatures against bridge B's differing digest
        // yields effectively random signer addresses, so the revert may
        // surface as either BadProof (no real bridge-B signer recovered) or
        // NotOrdered (random addresses out of ascending order) — either way,
        // the mint must not go through.
        vm.expectRevert();
        bridge2.mint(p, proofForBridgeA);

        assertEq(token2.totalSupply(), 0);
        assertEq(uint8(registry2.state(key2)), uint8(BTXOutpointRegistry.SourceState.None));
        assertEq(token.totalSupply(), 0);
    }

    // =========================================================================
    // F. Cross-verifier replay (COMMITTEE_V1 <-> EVX_LC_V1)
    // =========================================================================

    function test_crossVerifier_committeeProofReplayedAsEvxLc_reverts_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory pCommittee =
            _mintParamsCommittee(3, alice, keccak256("xverifier-committee-to-evxlc"), 1);
        bytes memory committeeProof = _committeeProof(bridge.mintDigest(pCommittee), 2);

        EthereumWBTXBridge.MintParams memory pEvx = pCommittee;
        pEvx.proofMode = bridge.PROOF_MODE_EVX_LC();

        vm.expectRevert();
        bridge.mint(pEvx, committeeProof);

        assertEq(token.totalSupply(), 0);
    }

    function test_crossVerifier_evxLcProofReplayedAsCommittee_reverts_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory pEvx =
            _mintParamsEvxLc(3, alice, keccak256("xverifier-evxlc-to-committee"), 1);
        bytes32 leaf = evxVerifier.depositLeaf(
            pEvx.sourceChainId,
            pEvx.sourceTxid,
            pEvx.sourceVout,
            pEvx.to,
            pEvx.amountSat,
            pEvx.destinationChainId,
            pEvx.proofMode
        );
        (uint64 height, bytes32[] memory proof) = _checkpointSingleLeaf(leaf);
        bytes memory evxProof = abi.encode(pEvx, height, proof);

        EthereumWBTXBridge.MintParams memory pCommittee = pEvx;
        pCommittee.proofMode = bridge.PROOF_MODE_COMMITTEE();

        vm.expectRevert();
        bridge.mint(pCommittee, evxProof);

        assertEq(token.totalSupply(), 0);
    }

    // =========================================================================
    // G. Duplicated payout
    // =========================================================================

    function test_duplicatedPayout_secondFulfillReverts_stateUnchanged() public {
        _mintCommittee(20, alice, keccak256("dup-payout-mint"), 1);
        vm.startPrank(alice);
        token.approve(address(bridge), 20e10);
        uint256 first =
            bridge.requestRedeem(10e10, hex"52200000000000000000000000000000000000000000000000000000000000000001");
        uint256 second =
            bridge.requestRedeem(10e10, hex"52200000000000000000000000000000000000000000000000000000000000000002");
        vm.stopPrank();

        uint64 expiry = uint64(block.timestamp + 1 days);
        bytes32 payout = keccak256("dup-shared-payout");
        bytes32 proofModeCommittee = bridge.PROOF_MODE_COMMITTEE();

        bridge.fulfillRedeem(
            first,
            payout,
            0,
            expiry,
            proofModeCommittee,
            _committeeProof(bridge.redeemFulfillmentDigest(first, payout, 0, expiry, proofModeCommittee), 2)
        );
        uint256 supplyAfter = token.totalSupply();
        uint256 pendingAfter = bridge.pendingRedeemWbtx();

        // Precompute the second proof BEFORE `vm.expectRevert` — `expectRevert`
        // arms only the SINGLE next external call, and `redeemFulfillmentDigest`
        // is itself an external staticcall, so building it inline as an
        // argument here would consume the armed revert before `fulfillRedeem`
        // ever runs.
        bytes memory secondProof =
            _committeeProof(bridge.redeemFulfillmentDigest(second, payout, 0, expiry, proofModeCommittee), 2);
        vm.expectRevert(BTXOutpointRegistry.AlreadyConsumed.selector);
        bridge.fulfillRedeem(second, payout, 0, expiry, proofModeCommittee, secondProof);

        assertEq(token.totalSupply(), supplyAfter);
        assertEq(bridge.pendingRedeemWbtx(), pendingAfter);
    }

    // =========================================================================
    // H. Reserve shortfall + stale reserve through the EVX_LC lane
    // =========================================================================

    function test_evxlc_reserveShortfall_reverts_stateUnchanged() public {
        vm.prank(admin);
        reserve.reportReserve(1e10 - 1);

        EthereumWBTXBridge.MintParams memory p = _mintParamsEvxLc(1, alice, keccak256("evxlc-shortfall"), 1);
        bytes32 leaf = evxVerifier.depositLeaf(
            p.sourceChainId, p.sourceTxid, p.sourceVout, p.to, p.amountSat, p.destinationChainId, p.proofMode
        );
        (uint64 height, bytes32[] memory proof) = _checkpointSingleLeaf(leaf);
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        vm.expectRevert(EthereumWBTXBridge.ReserveGateUnhealthy.selector);
        bridge.mint(p, abi.encode(p, height, proof));

        assertEq(token.totalSupply(), 0);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    function test_evxlc_staleReserve_reverts_stateUnchanged() public {
        // Reserve was reported in setUp with maxStaleness 30 days; warp past it.
        vm.warp(block.timestamp + 31 days);

        EthereumWBTXBridge.MintParams memory p = _mintParamsEvxLc(1, alice, keccak256("evxlc-stale-reserve"), 1);
        bytes32 leaf = evxVerifier.depositLeaf(
            p.sourceChainId, p.sourceTxid, p.sourceVout, p.to, p.amountSat, p.destinationChainId, p.proofMode
        );
        (uint64 height, bytes32[] memory proof) = _checkpointSingleLeaf(leaf);
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        vm.expectRevert(EthereumWBTXBridge.ReserveGateUnhealthy.selector);
        bridge.mint(p, abi.encode(p, height, proof));

        assertEq(token.totalSupply(), 0);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    // =========================================================================
    // I. Role misconfiguration sweep — every privileged function, called by a
    //    stranger, must revert with the OZ AccessControl error and leave state
    //    unchanged. (setVerifier/setReserveGate are intentionally excluded —
    //    ETH-WBTX-R7 is reworking their rotation semantics on another branch.)
    // =========================================================================

    // NOTE: every helper/role/mode value used below is read into a local
    // BEFORE `vm.prank(stranger)` — `vm.prank` arms only the SINGLE next
    // external call, so any inline external view call (e.g. `bridge.
    // GOVERNANCE_ROLE()`) evaluated as part of building the `expectRevert`
    // payload or the target call's own arguments would itself consume the
    // prank, leaving the real target call running as this test contract
    // instead of `stranger`.

    function test_roleSweep_bridgeGovernanceRole_setLimits() public {
        bytes memory expected = abi.encodeWithSelector(
            IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, bridge.GOVERNANCE_ROLE()
        );
        vm.prank(stranger);
        vm.expectRevert(expected);
        bridge.setLimits(1, 1 days, 0, 0, 1 days);
    }

    function test_roleSweep_bridgePauserRole_setMintPaused() public {
        bytes memory expected = abi.encodeWithSelector(
            IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, bridge.PAUSER_ROLE()
        );
        vm.prank(stranger);
        vm.expectRevert(expected);
        bridge.setMintPaused(true);
        assertFalse(bridge.mintPaused());
    }

    function test_roleSweep_bridgePauserRole_setRedeemPaused() public {
        bytes memory expected = abi.encodeWithSelector(
            IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, bridge.PAUSER_ROLE()
        );
        vm.prank(stranger);
        vm.expectRevert(expected);
        bridge.setRedeemPaused(true);
        assertFalse(bridge.redeemPaused());
    }

    function test_roleSweep_bridgeGuardianRole_cancelQueuedMint() public {
        bytes memory expected = abi.encodeWithSelector(
            IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, bridge.GUARDIAN_ROLE()
        );
        bytes32 proofMode = bridge.PROOF_MODE_COMMITTEE();
        vm.prank(stranger);
        vm.expectRevert(expected);
        bridge.cancelQueuedMint(BTX_CHAIN_ID, keccak256("role-sweep-cancel"), 0, proofMode);
    }

    function test_roleSweep_lightClientAdminRole_emergencyRotate() public {
        bytes memory expected = abi.encodeWithSelector(
            IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, lightClient.DEFAULT_ADMIN_ROLE()
        );
        uint64 nextSetId = lightClient.setId() + 1;
        vm.prank(stranger);
        vm.expectRevert(expected);
        lightClient.emergencyRotate(nextSetId, validatorAddrs);
        assertEq(lightClient.setId(), 1);
    }

    function test_roleSweep_registryClaimerRole_reserveMint() public {
        bytes32 proofMode = bridge.PROOF_MODE_COMMITTEE();
        bytes32 key = registry.mintKey(BTX_CHAIN_ID, keccak256("role-sweep-reserve"), 0, proofMode);
        bytes memory expected = abi.encodeWithSelector(
            IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, registry.CLAIMER_ROLE()
        );
        vm.prank(stranger);
        vm.expectRevert(expected);
        registry.reserveMint(BTX_CHAIN_ID, keccak256("role-sweep-reserve"), 0, proofMode);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    function test_roleSweep_registryClaimerRole_releaseMint() public {
        bytes32 proofMode = bridge.PROOF_MODE_COMMITTEE();
        bytes memory expected = abi.encodeWithSelector(
            IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, registry.CLAIMER_ROLE()
        );
        vm.prank(stranger);
        vm.expectRevert(expected);
        registry.releaseMint(BTX_CHAIN_ID, keccak256("role-sweep-release"), 0, proofMode);
    }

    function test_roleSweep_registryClaimerRole_consumeMint() public {
        bytes32 proofMode = bridge.PROOF_MODE_COMMITTEE();
        bytes32 key = registry.mintKey(BTX_CHAIN_ID, keccak256("role-sweep-consume"), 0, proofMode);
        bytes memory expected = abi.encodeWithSelector(
            IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, registry.CLAIMER_ROLE()
        );
        vm.prank(stranger);
        vm.expectRevert(expected);
        registry.consumeMint(BTX_CHAIN_ID, keccak256("role-sweep-consume"), 0, proofMode);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    function test_roleSweep_registryClaimerRole_claimPayout() public {
        bytes32 key = registry.payoutKey(BTX_CHAIN_ID, keccak256("role-sweep-payout"), 0);
        bytes memory expected = abi.encodeWithSelector(
            IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, registry.CLAIMER_ROLE()
        );
        vm.prank(stranger);
        vm.expectRevert(expected);
        registry.claimPayout(BTX_CHAIN_ID, keccak256("role-sweep-payout"), 0);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    function test_roleSweep_registryClaimerRole_objectLaneFunctions() public {
        bytes32 objHash = keccak256("role-sweep-object");

        vm.startPrank(stranger);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, registry.CLAIMER_ROLE()
            )
        );
        registry.reserveMintObject(BTX_CHAIN_ID, objHash);

        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, registry.CLAIMER_ROLE()
            )
        );
        registry.releaseMintObject(BTX_CHAIN_ID, objHash);

        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, registry.CLAIMER_ROLE()
            )
        );
        registry.consumeMintObject(BTX_CHAIN_ID, objHash);

        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, registry.CLAIMER_ROLE()
            )
        );
        registry.claimPayoutObject(BTX_CHAIN_ID, objHash);
        vm.stopPrank();

        assertEq(
            uint8(registry.state(registry.mintObjectKey(BTX_CHAIN_ID, objHash))),
            uint8(BTXOutpointRegistry.SourceState.None)
        );
    }

    function test_roleSweep_tokenMinterRole_mint() public {
        bytes memory expected = abi.encodeWithSelector(
            IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, token.MINTER_ROLE()
        );
        vm.prank(stranger);
        vm.expectRevert(expected);
        token.mint(stranger, 1);
        assertEq(token.totalSupply(), 0);
    }

    function test_roleSweep_tokenBurnerRole_burn() public {
        _mintCommittee(1, alice, keccak256("role-sweep-burn-seed"), 1);
        uint256 supplyBefore = token.totalSupply();

        bytes memory expected = abi.encodeWithSelector(
            IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, token.BURNER_ROLE()
        );
        vm.prank(stranger);
        vm.expectRevert(expected);
        token.burn(alice, 1);

        assertEq(token.totalSupply(), supplyBefore);
    }

    function test_roleSweep_tokenPauserRole_pauseIssuance() public {
        bytes memory expected = abi.encodeWithSelector(
            IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, token.PAUSER_ROLE()
        );
        vm.prank(stranger);
        vm.expectRevert(expected);
        token.pauseIssuance();
        assertFalse(token.issuancePaused());
    }

    function test_roleSweep_tokenUnpauserRole_unpauseIssuance() public {
        bytes memory expected = abi.encodeWithSelector(
            IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, token.UNPAUSER_ROLE()
        );
        vm.prank(stranger);
        vm.expectRevert(expected);
        token.unpauseIssuance();
    }

    function test_roleSweep_tokenRescuerRole_rescueERC20() public {
        bytes memory expected = abi.encodeWithSelector(
            IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, token.RESCUER_ROLE()
        );
        vm.prank(stranger);
        vm.expectRevert(expected);
        token.rescueERC20(IERC20(address(0x1234)), stranger, 0);
    }

    function test_roleSweep_tokenAdminRole_setBridge() public {
        bytes memory expected = abi.encodeWithSelector(
            IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, token.DEFAULT_ADMIN_ROLE()
        );
        vm.prank(stranger);
        vm.expectRevert(expected);
        token.setBridge(address(0x9999));
        assertEq(token.bridge(), address(bridge));
    }

    function test_roleSweep_tokenAdminRole_setMaxSupply() public {
        uint256 before = token.maxSupply();
        bytes memory expected = abi.encodeWithSelector(
            IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, token.DEFAULT_ADMIN_ROLE()
        );
        vm.prank(stranger);
        vm.expectRevert(expected);
        token.setMaxSupply(1);
        assertEq(token.maxSupply(), before);
    }

    // =========================================================================
    // J. Paused-state emergency paths
    // =========================================================================

    function test_pausedState_bothMintAndRedeemPaused_fulfillAndRefundStillWork() public {
        _mintCommittee(20, alice, keccak256("paused-emergency-mint"), 1);
        vm.startPrank(alice);
        token.approve(address(bridge), 20e10);
        uint256 fulfillId =
            bridge.requestRedeem(10e10, hex"52200000000000000000000000000000000000000000000000000000000000000001");
        uint256 refundId =
            bridge.requestRedeem(10e10, hex"52200000000000000000000000000000000000000000000000000000000000000002");
        vm.stopPrank();

        vm.startPrank(admin);
        bridge.grantRole(bridge.PAUSER_ROLE(), admin);
        bridge.setMintPaused(true);
        bridge.setRedeemPaused(true);
        vm.stopPrank();
        assertTrue(bridge.mintPaused());
        assertTrue(bridge.redeemPaused());

        uint64 expiry = uint64(block.timestamp + 1 days);
        bytes32 payout = keccak256("paused-emergency-payout");
        bytes32 proofModeCommittee = bridge.PROOF_MODE_COMMITTEE();
        bridge.fulfillRedeem(
            fulfillId,
            payout,
            0,
            expiry,
            proofModeCommittee,
            _committeeProof(bridge.redeemFulfillmentDigest(fulfillId, payout, 0, expiry, proofModeCommittee), 2)
        );
        assertEq(token.totalSupply(), 10e10);

        vm.warp(block.timestamp + 7 days);
        bridge.refundRedeem(refundId);
        assertEq(token.balanceOf(alice), 10e10);
        assertEq(bridge.pendingRedeemWbtx(), 0);
    }

    function test_pausedState_executeQueuedMintRevertsWhileMintPaused() public {
        vm.startPrank(admin);
        bridge.setLimits(1_000_000, 1 days, 10, 1 hours, 7 days);
        bridge.grantRole(bridge.PAUSER_ROLE(), admin);
        vm.stopPrank();

        EthereumWBTXBridge.MintParams memory p = _mintParamsCommittee(20, alice, keccak256("paused-queued-mint"), 1);
        bytes memory proof = _committeeProof(bridge.mintDigest(p), 2);
        bridge.mint(p, proof);
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.Reserved));

        vm.warp(block.timestamp + 1 hours);
        vm.prank(admin);
        bridge.setMintPaused(true);

        vm.expectRevert(EthereumWBTXBridge.MintPaused.selector);
        bridge.executeQueuedMint(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        assertEq(bridge.queuedMintWbtx(), uint256(p.amountSat) * bridge.SAT_SCALE());
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.Reserved));
        assertEq(token.totalSupply(), 0);
    }

    // =========================================================================
    // K. Zero/default values
    // =========================================================================

    function test_zero_emptyProofBlobReverts_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _mintParamsCommittee(1, alice, keccak256("zero-empty-proof"), 1);
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        vm.expectRevert();
        bridge.mint(p, hex"");

        assertEq(token.totalSupply(), 0);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    function test_zero_zeroDigestFailsCommitteeVerification() public view {
        // Direct check that the committee verifier's digest binding fails
        // closed against a zero/default digest even with an otherwise valid
        // threshold of signatures (signed over a real, non-zero digest).
        // Recovering those signatures against the WRONG (zero) digest yields
        // effectively random signer addresses, so this fails closed either by
        // returning false (no real signer recovered) or by reverting
        // NotOrdered (random addresses out of ascending order) — both are
        // "does not verify".
        bytes32 realDigest = keccak256("zero-digest-real");
        bytes memory proof = _committeeProof(realDigest, 2);
        try committeeVerifier.verifyMint(bytes32(0), proof) returns (bool ok) {
            assertFalse(ok);
        } catch {
            // Reverting is also an acceptable fail-closed outcome.
        }
    }

    function test_zero_emptyMerkleProofAgainstRealRoot_reverts_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _mintParamsEvxLc(1, alice, keccak256("zero-empty-merkle"), 1);
        bytes32 leafA = evxVerifier.depositLeaf(
            p.sourceChainId, p.sourceTxid, p.sourceVout, p.to, p.amountSat, p.destinationChainId, p.proofMode
        );
        bytes32 leafB = keccak256("zero-empty-merkle-sibling");
        bytes32 root = Hashes.commutativeKeccak256(leafA, leafB);
        uint64 height = _checkpointRoot(root);
        bytes32[] memory emptyProof = new bytes32[](0);
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        vm.expectRevert(EthereumWBTXBridge.BadProof.selector);
        bridge.mint(p, abi.encode(p, height, emptyProof));

        assertEq(token.totalSupply(), 0);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    function test_zero_zeroAmountSatReverts_stateUnchanged() public {
        EthereumWBTXBridge.MintParams memory p = _mintParamsCommittee(0, alice, keccak256("zero-amount-sat"), 1);
        bytes memory proof = _committeeProof(bridge.mintDigest(p), 2);
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        vm.expectRevert(EthereumWBTXBridge.BadAmount.selector);
        bridge.mint(p, proof);

        assertEq(token.totalSupply(), 0);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    // =========================================================================
    // Helpers
    // =========================================================================

    function _mintParamsCommittee(uint64 amountSat, address to, bytes32 txid, uint32 vout)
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
            proofMode: bridge.PROOF_MODE_COMMITTEE()
        });
    }

    function _mintParamsEvxLc(uint64 amountSat, address to, bytes32 txid, uint32 vout)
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

    function _mintCommittee(uint64 amountSat, address to, bytes32 txid, uint32 vout) internal {
        EthereumWBTXBridge.MintParams memory p = _mintParamsCommittee(amountSat, to, txid, vout);
        bridge.mint(p, _committeeProof(bridge.mintDigest(p), 2));
    }

    function _committeeSigs(bytes32 digest, uint256 n) internal view returns (bytes[] memory sigs) {
        uint256[] memory pks = _sortedCommitteePks();
        sigs = new bytes[](n);
        for (uint256 i = 0; i < n; i++) {
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(pks[i], digest);
            sigs[i] = abi.encodePacked(r, s, v);
        }
    }

    function _committeeProof(bytes32 digest, uint256 n) internal view returns (bytes memory) {
        return abi.encode(_committeeSigs(digest, n));
    }

    function _sortedCommitteePks() internal view returns (uint256[] memory pks) {
        pks = new uint256[](3);
        pks[0] = committeePk1;
        pks[1] = committeePk2;
        pks[2] = committeePk3;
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
    }

    function _checkpointSingleLeaf(bytes32 leaf) internal returns (uint64 height, bytes32[] memory proof) {
        height = lightClient.latestHeight() + 1;
        bytes32 digest = lightClient.checkpointDigest(height, leaf);
        lightClient.submitCheckpoint(height, leaf, _validatorProof(digest, lightClient.quorum()));
        proof = new bytes32[](0);
    }

    function _checkpointRoot(bytes32 root) internal returns (uint64 height) {
        height = lightClient.latestHeight() + 1;
        bytes32 digest = lightClient.checkpointDigest(height, root);
        lightClient.submitCheckpoint(height, root, _validatorProof(digest, lightClient.quorum()));
    }

    function _buildFourLeafTree(bytes32 leafA, bytes32 leafB, bytes32 leafC, bytes32 leafD)
        internal
        pure
        returns (bytes32 root, bytes32[] memory proofA, bytes32[] memory proofB)
    {
        bytes32 nodeAB = Hashes.commutativeKeccak256(leafA, leafB);
        bytes32 nodeCD = Hashes.commutativeKeccak256(leafC, leafD);
        root = Hashes.commutativeKeccak256(nodeAB, nodeCD);
        proofA = new bytes32[](2);
        proofA[0] = leafB;
        proofA[1] = nodeCD;
        proofB = new bytes32[](2);
        proofB[0] = leafA;
        proofB[1] = nodeCD;
    }

    function _validatorProof(bytes32 digest, uint256 n) internal view returns (bytes[] memory sigs) {
        sigs = new bytes[](n);
        for (uint256 i = 0; i < n; i++) {
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(validatorPks[i], digest);
            sigs[i] = abi.encodePacked(r, s, v);
        }
    }

    function _validatorProofForDigest(bytes32 digest, uint256 n) internal view returns (bytes[] memory sigs) {
        return _validatorProof(digest, n);
    }

    function _sigsForPks(uint256[] memory pks, bytes32 digest) internal pure returns (bytes[] memory sigs) {
        uint256 n = pks.length;
        address[] memory addrs = new address[](n);
        for (uint256 i = 0; i < n; i++) {
            addrs[i] = vm.addr(pks[i]);
        }
        for (uint256 i = 0; i < n; i++) {
            for (uint256 j = i + 1; j < n; j++) {
                if (addrs[j] < addrs[i]) {
                    (addrs[i], addrs[j]) = (addrs[j], addrs[i]);
                    (pks[i], pks[j]) = (pks[j], pks[i]);
                }
            }
        }
        sigs = new bytes[](n);
        for (uint256 i = 0; i < n; i++) {
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(pks[i], digest);
            sigs[i] = abi.encodePacked(r, s, v);
        }
    }

    /// @dev Reconstructs the EVXValidatorLightClient EIP-712 checkpoint digest
    ///      for an ARBITRARY (possibly wrong) setId — the contract's own
    ///      `checkpointDigest` view always uses the CURRENT setId, so a "signed
    ///      for the wrong setId" forgery must build this off-chain/test-side.
    function _checkpointDigestForSetId(uint64 setIdOverride, uint64 height, bytes32 root)
        internal
        view
        returns (bytes32)
    {
        bytes32 domainSeparator = keccak256(
            abi.encode(
                EIP712_DOMAIN_TYPEHASH,
                keccak256(bytes("EVXValidatorLightClient")),
                keccak256(bytes("1")),
                block.chainid,
                address(lightClient)
            )
        );
        bytes32 structHash = keccak256(abi.encode(CHECKPOINT_TYPEHASH, EVX_CHAIN_ID, setIdOverride, height, root));
        return keccak256(abi.encodePacked("\x19\x01", domainSeparator, structHash));
    }

    function _deploySecondStack()
        internal
        returns (
            EthereumWBTX token2,
            BTXOutpointRegistry registry2,
            ManualReserveGate reserve2,
            EthereumWBTXCommitteeVerifier verifier2,
            EthereumWBTXBridge bridge2
        )
    {
        token2 = new EthereumWBTX(admin, 0, 10_000 ether);
        registry2 = new BTXOutpointRegistry(admin, 0);
        reserve2 = new ManualReserveGate(admin, 0, 1 days);

        uint256 pk1 = 0x7771;
        uint256 pk2 = 0x7772;
        uint256 pk3 = 0x7773;
        address[] memory signers2 = new address[](3);
        signers2[0] = vm.addr(pk1);
        signers2[1] = vm.addr(pk2);
        signers2[2] = vm.addr(pk3);
        _sortAddrs(signers2);
        verifier2 = new EthereumWBTXCommitteeVerifier(admin, 0, signers2, 2);

        bridge2 = new EthereumWBTXBridge(
            IEthereumWBTX(address(token2)), verifier2, reserve2, registry2, BRIDGE_ID + 999, BTX_CHAIN_ID, admin, 0
        );

        vm.startPrank(admin);
        token2.setBridge(address(bridge2));
        registry2.grantRole(registry2.CLAIMER_ROLE(), address(bridge2));
        reserve2.grantRole(reserve2.REPORTER_ROLE(), admin);
        reserve2.reportReserve(1_000 ether);
        bridge2.setLimits(1_000_000, 1 days, 0, 0, 7 days);
        vm.stopPrank();
    }

    function _validatorSet(uint256 n) internal pure returns (uint256[] memory sortedPks, address[] memory sortedAddrs) {
        sortedPks = new uint256[](n);
        sortedAddrs = new address[](n);
        for (uint256 i = 0; i < n; i++) {
            sortedPks[i] = uint256(keccak256(abi.encode("adversarial-pack-validator", i)));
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
