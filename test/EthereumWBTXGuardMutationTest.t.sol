// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { BTXOutpointRegistry } from "../contracts/BTXOutpointRegistry.sol";
import { EthereumWBTX } from "../contracts/EthereumWBTX.sol";
import { EthereumWBTXBridge } from "../contracts/EthereumWBTXBridge.sol";
import { IEthereumWBTX } from "../contracts/interfaces/IEthereumWBTX.sol";
import { IEthereumWBTXBridgeReader } from "../contracts/interfaces/IEthereumWBTXBridgeReader.sol";
import { ManualReserveGate } from "../contracts/reserve/ManualReserveGate.sol";
import { EVXValidatorLightClient } from "../contracts/verifiers/EVXValidatorLightClient.sol";
import { EthereumWBTXCommitteeVerifier } from "../contracts/verifiers/EthereumWBTXCommitteeVerifier.sol";
import { EthereumWBTXEVXVerifier } from "../contracts/verifiers/EthereumWBTXEVXVerifier.sol";

/// @title EthereumWBTXGuardMutationTest
/// @notice ETH-WBTX-R14 guard-mutation / negative-control sentinels. Solidity
///         source cannot be mutated at runtime, so each test instead proves a
///         guard is LOAD-BEARING by constructing the exact input the guard
///         rejects and asserting it reverts — a test that would START PASSING
///         (the guarded action would succeed) if the named guard line were
///         deleted — paired with a POSITIVE CONTROL: the same action, absent
///         the one violated precondition, succeeds. Every test names the
///         exact guard (file:function/line) whose removal it would catch.
contract EthereumWBTXGuardMutationTest is Test {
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

    uint256 internal committeePk1 = 0x1111;
    uint256 internal committeePk2 = 0x2222;
    uint256 internal committeePk3 = 0x3333;

    uint64 internal constant BTX_CHAIN_ID = 1001;
    uint256 internal constant BRIDGE_ID = 1414;
    uint64 internal constant EVX_CHAIN_ID = 94212;
    uint64 internal constant MAX_CHECKPOINT_AGE = 1 days;
    uint256 internal constant SAT_SCALE = 1e10;

    uint256[] internal validatorPks;
    address[] internal validatorAddrs;

    function setUp() public {
        token = new EthereumWBTX(admin, 0, 10_000 ether);
        registry = new BTXOutpointRegistry(admin, 0);
        // maxStaleness = 0 disables the reserve-freshness check entirely so
        // every test below is gated ONLY by the backing-amount comparison
        // (or, for the reserve-check test itself, deliberately violates it).
        reserve = new ManualReserveGate(admin, 0, 0);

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
        reserve.reportReserve(type(uint256).max / 2);
        bridge.setVerifier(bridge.PROOF_MODE_EVX_LC(), evxVerifier);
        vm.stopPrank();
    }

    // =========================================================================
    // 1. REPLAY EXCLUSION
    // =========================================================================

    function test_guardMutation_replayExclusion_sameModeSecondMintReverts() public {
        EthereumWBTXBridge.MintParams memory p = _mintParamsCommittee(7, alice, keccak256("replay-same-mode"), 2);
        bytes memory proof = _committeeProof(bridge.mintDigest(p), 2);
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        // POSITIVE CONTROL: the first mint of a fresh outpoint succeeds.
        bridge.mint(p, proof);
        assertEq(token.totalSupply(), 7 * SAT_SCALE);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.Consumed));

        // NEGATIVE: replaying the identical (params, proof) again must revert
        // and mint nothing further.
        // GUARD: contracts/BTXOutpointRegistry.sol:_consume —
        // removing `if (s == SourceState.Consumed) revert AlreadyConsumed();`
        // (reached via EthereumWBTXBridge.sol:_executeMint's
        // `outpointRegistry.consumeMint(...)` call) would let this second
        // mint double-mint the same outpoint.
        vm.expectRevert(BTXOutpointRegistry.AlreadyConsumed.selector);
        bridge.mint(p, proof);
        assertEq(token.totalSupply(), 7 * SAT_SCALE);
    }

    function test_guardMutation_replayExclusion_crossModeSecondMintReverts() public {
        bytes32 txid = keccak256("replay-cross-mode-outpoint");
        uint32 vout = 3;

        // POSITIVE CONTROL #1: committee-mode mint of (txid, vout) succeeds.
        EthereumWBTXBridge.MintParams memory pCommittee = _mintParamsCommittee(4, alice, txid, vout);
        bridge.mint(pCommittee, _committeeProof(bridge.mintDigest(pCommittee), 2));
        assertEq(token.totalSupply(), 4 * SAT_SCALE);

        // NEGATIVE: an EVX_LC-mode mint of the SAME (sourceChainId, txid, vout)
        // must also be rejected — BTXOutpointRegistry.mintKey deliberately
        // omits `proofMode` from the key, so replay-exclusion is mode-
        // independent (a real BTX outpoint cannot be double-spent by mixing
        // proof modes).
        // GUARD: contracts/BTXOutpointRegistry.sol:mintKey —
        // including `proofMode` in the key (or deleting the AlreadyConsumed
        // check in `_consume`) would let a second mode double-mint the same
        // real-world BTX outpoint.
        EthereumWBTXBridge.MintParams memory pEvx = _mintParamsEvxLc(4, alice, txid, vout);
        bytes32 leaf = evxVerifier.depositLeaf(
            pEvx.sourceChainId,
            pEvx.sourceTxid,
            pEvx.sourceVout,
            pEvx.to,
            pEvx.amountSat,
            pEvx.destinationChainId,
            pEvx.proofMode
        );
        (uint64 height, bytes32[] memory merkleProof) = _checkpointSingleLeaf(leaf);
        bytes memory evxProof = abi.encode(pEvx, height, merkleProof);
        bytes32 key = registry.mintKey(pEvx.sourceChainId, pEvx.sourceTxid, pEvx.sourceVout, pEvx.proofMode);

        vm.expectRevert(BTXOutpointRegistry.AlreadyConsumed.selector);
        bridge.mint(pEvx, evxProof);
        assertEq(token.totalSupply(), 4 * SAT_SCALE);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.Consumed));

        // POSITIVE CONTROL #2: an EVX_LC mint of a DIFFERENT outpoint succeeds,
        // proving EVX_LC mode itself works and the prior revert was
        // outpoint-specific, not a general EVX_LC failure.
        EthereumWBTXBridge.MintParams memory pEvxFresh =
            _mintParamsEvxLc(4, alice, keccak256("replay-cross-mode-fresh"), 0);
        bytes32 leafFresh = evxVerifier.depositLeaf(
            pEvxFresh.sourceChainId,
            pEvxFresh.sourceTxid,
            pEvxFresh.sourceVout,
            pEvxFresh.to,
            pEvxFresh.amountSat,
            pEvxFresh.destinationChainId,
            pEvxFresh.proofMode
        );
        (uint64 heightFresh, bytes32[] memory proofFresh) = _checkpointSingleLeaf(leafFresh);
        bridge.mint(pEvxFresh, abi.encode(pEvxFresh, heightFresh, proofFresh));
        assertEq(token.totalSupply(), 8 * SAT_SCALE);
    }

    // =========================================================================
    // 2. RESERVE CHECK
    // =========================================================================

    function test_guardMutation_reserveCheck_overBackedMintReverts_thenSucceedsWhenBackingRaised() public {
        vm.prank(admin);
        reserve.reportReserve(5 * SAT_SCALE - 1); // strictly less than the mint

        EthereumWBTXBridge.MintParams memory p = _mintParamsCommittee(5, alice, keccak256("reserve-guard"), 1);
        bytes memory proof = _committeeProof(bridge.mintDigest(p), 2);
        bytes32 key = registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode);

        // GUARD: contracts/EthereumWBTXBridge.sol:_executeMint
        // — removing `if (!reserveGate.isHealthy(...)) revert
        // ReserveGateUnhealthy();` would let this over-backed mint through.
        vm.expectRevert(EthereumWBTXBridge.ReserveGateUnhealthy.selector);
        bridge.mint(p, proof);
        assertEq(token.totalSupply(), 0);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.None));

        // POSITIVE CONTROL: raising backing to cover the mint lets the EXACT
        // SAME params+proof through — proving the reserve check (not
        // something else) was what gated it.
        vm.prank(admin);
        reserve.reportReserve(5 * SAT_SCALE);
        bridge.mint(p, proof);
        assertEq(token.totalSupply(), 5 * SAT_SCALE);
        assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.Consumed));
    }

    // =========================================================================
    // 3. DIGEST FIELD BINDING (mintDigest)
    // =========================================================================

    function test_guardMutation_digestBinding_recipient() public {
        EthereumWBTXBridge.MintParams memory p = _mintParamsCommittee(3, alice, keccak256("digest-recipient"), 1);
        bytes memory proof = _committeeProof(bridge.mintDigest(p), 2);

        EthereumWBTXBridge.MintParams memory mutated = _cloneParams(p);
        mutated.to = bob;
        bytes32 mutatedKey =
            registry.mintKey(mutated.sourceChainId, mutated.sourceTxid, mutated.sourceVout, mutated.proofMode);

        // NEGATIVE: same proof, `to` mutated post-signing -> digest differs,
        // so the committee signatures recover against the WRONG digest —
        // that yields effectively random signer addresses, so the revert may
        // surface as either BadProof (no real signer recovered) or
        // NotOrdered (random addresses out of ascending order); either way,
        // the mutated mint must not succeed.
        // GUARD: contracts/EthereumWBTXBridge.sol:mintDigest
        // — removing `params.to` from the abi.encode would make this mutated
        // mint pass with the ORIGINAL proof.
        vm.expectRevert();
        bridge.mint(mutated, proof);
        assertEq(token.totalSupply(), 0);
        assertEq(uint8(registry.state(mutatedKey)), uint8(BTXOutpointRegistry.SourceState.None));

        // POSITIVE CONTROL: the SAME outpoint + proof, UNMUTATED, succeeds —
        // isolating `to` (not the outpoint or proof shape) as what gated it.
        bridge.mint(p, proof);
        assertEq(token.totalSupply(), 3 * SAT_SCALE);
        assertEq(token.balanceOf(alice), 3 * SAT_SCALE);
    }

    function test_guardMutation_digestBinding_amountSat() public {
        EthereumWBTXBridge.MintParams memory p = _mintParamsCommittee(3, alice, keccak256("digest-amount"), 1);
        bytes memory proof = _committeeProof(bridge.mintDigest(p), 2);

        EthereumWBTXBridge.MintParams memory mutated = _cloneParams(p);
        mutated.amountSat = 30;
        bytes32 mutatedKey =
            registry.mintKey(mutated.sourceChainId, mutated.sourceTxid, mutated.sourceVout, mutated.proofMode);

        // NEGATIVE: see recipient test above for why this is a generic
        // revert (BadProof or NotOrdered, both fail-closed).
        // GUARD: contracts/EthereumWBTXBridge.sol:mintDigest
        // — removing `params.amountSat` from the abi.encode would let a
        // proof authorized for 3 sats mint an inflated 30-sat amount.
        vm.expectRevert();
        bridge.mint(mutated, proof);
        assertEq(token.totalSupply(), 0);
        assertEq(uint8(registry.state(mutatedKey)), uint8(BTXOutpointRegistry.SourceState.None));

        bridge.mint(p, proof);
        assertEq(token.totalSupply(), 3 * SAT_SCALE);
    }

    function test_guardMutation_digestBinding_sourceTxid() public {
        EthereumWBTXBridge.MintParams memory p = _mintParamsCommittee(3, alice, keccak256("digest-txid-real"), 1);
        bytes memory proof = _committeeProof(bridge.mintDigest(p), 2);

        EthereumWBTXBridge.MintParams memory mutated = _cloneParams(p);
        mutated.sourceTxid = keccak256("digest-txid-swapped");
        bytes32 mutatedKey =
            registry.mintKey(mutated.sourceChainId, mutated.sourceTxid, mutated.sourceVout, mutated.proofMode);

        // NEGATIVE: see recipient test above for why this is a generic
        // revert (BadProof or NotOrdered, both fail-closed).
        // GUARD: contracts/EthereumWBTXBridge.sol:mintDigest
        // — removing `params.sourceTxid` from the abi.encode would let a
        // proof for one BTX deposit mint against an entirely different
        // (unrelated) source transaction.
        vm.expectRevert();
        bridge.mint(mutated, proof);
        assertEq(token.totalSupply(), 0);
        assertEq(uint8(registry.state(mutatedKey)), uint8(BTXOutpointRegistry.SourceState.None));

        bridge.mint(p, proof);
        assertEq(token.totalSupply(), 3 * SAT_SCALE);
    }

    function test_guardMutation_digestBinding_sourceVout() public {
        EthereumWBTXBridge.MintParams memory p = _mintParamsCommittee(3, alice, keccak256("digest-vout"), 1);
        bytes memory proof = _committeeProof(bridge.mintDigest(p), 2);

        EthereumWBTXBridge.MintParams memory mutated = _cloneParams(p);
        mutated.sourceVout = 9;
        bytes32 mutatedKey =
            registry.mintKey(mutated.sourceChainId, mutated.sourceTxid, mutated.sourceVout, mutated.proofMode);

        // NEGATIVE: see recipient test above for why this is a generic
        // revert (BadProof or NotOrdered, both fail-closed).
        // GUARD: contracts/EthereumWBTXBridge.sol:mintDigest
        // — removing `params.sourceVout` from the abi.encode would let a
        // proof for one output index of a transaction mint against a
        // DIFFERENT output index of that same transaction.
        vm.expectRevert();
        bridge.mint(mutated, proof);
        assertEq(token.totalSupply(), 0);
        assertEq(uint8(registry.state(mutatedKey)), uint8(BTXOutpointRegistry.SourceState.None));

        bridge.mint(p, proof);
        assertEq(token.totalSupply(), 3 * SAT_SCALE);
    }

    function test_guardMutation_digestBinding_sourceChainId() public {
        EthereumWBTXBridge.MintParams memory p = _mintParamsCommittee(3, alice, keccak256("digest-sourcechain"), 1);
        bytes32 digest = bridge.mintDigest(p);
        bytes memory proof = _committeeProof(digest, 2);

        // POSITIVE CONTROL (digest level): the unmutated digest+proof verify.
        assertTrue(committeeVerifier.verifyMint(digest, proof));

        EthereumWBTXBridge.MintParams memory mutated = _cloneParams(p);
        mutated.sourceChainId = BTX_CHAIN_ID + 1;
        bytes32 mutatedDigest = bridge.mintDigest(mutated);
        assertTrue(mutatedDigest != digest);

        // NEGATIVE (digest level): the SAME proof does not verify against a
        // digest recomputed for a mutated sourceChainId. Recovering the
        // signatures against this wrong digest yields effectively random
        // signer addresses, so this fails closed either by returning false
        // (no real signer recovered) or by reverting NotOrdered (random
        // addresses out of ascending order) — both are "does not verify".
        // GUARD: contracts/EthereumWBTXBridge.sol:mintDigest
        // — removing `params.sourceChainId` from the abi.encode would make
        // `mutatedDigest == digest`, and this proof would incorrectly verify.
        _assertVerifyMintFailsClosed(mutatedDigest, proof);

        // `_validateMintParams` ALSO independently rejects any non-btxChainId
        // value before the digest is ever checked — defense in depth means
        // `mint()` itself never even reaches BadProof for this field, but
        // still must revert (WrongSourceChain), state unchanged.
        vm.expectRevert(EthereumWBTXBridge.WrongSourceChain.selector);
        bridge.mint(mutated, proof);
        assertEq(token.totalSupply(), 0);

        bridge.mint(p, proof);
        assertEq(token.totalSupply(), 3 * SAT_SCALE);
    }

    function test_guardMutation_digestBinding_destinationChainId() public {
        EthereumWBTXBridge.MintParams memory p = _mintParamsCommittee(3, alice, keccak256("digest-destchain"), 1);
        bytes32 digest = bridge.mintDigest(p);
        bytes memory proof = _committeeProof(digest, 2);

        assertTrue(committeeVerifier.verifyMint(digest, proof));

        EthereumWBTXBridge.MintParams memory mutated = _cloneParams(p);
        mutated.destinationChainId = block.chainid + 1;
        bytes32 mutatedDigest = bridge.mintDigest(mutated);
        assertTrue(mutatedDigest != digest);

        // See sourceChainId test above for why this is a fail-closed
        // false-or-revert check rather than a plain assertFalse.
        // GUARD: contracts/EthereumWBTXBridge.sol:mintDigest
        // — removing `params.destinationChainId` from the abi.encode would
        // make `mutatedDigest == digest`, letting a proof minted for one
        // destination chain replay on another.
        _assertVerifyMintFailsClosed(mutatedDigest, proof);

        // `_validateMintParams` independently rejects any non-block.chainid
        // value first (defense in depth).
        vm.expectRevert(EthereumWBTXBridge.WrongDestinationChain.selector);
        bridge.mint(mutated, proof);
        assertEq(token.totalSupply(), 0);

        bridge.mint(p, proof);
        assertEq(token.totalSupply(), 3 * SAT_SCALE);
    }

    function test_guardMutation_digestBinding_proofMode() public {
        EthereumWBTXBridge.MintParams memory p = _mintParamsCommittee(3, alice, keccak256("digest-proofmode"), 1);
        bytes memory proof = _committeeProof(bridge.mintDigest(p), 2);

        // POSITIVE CONTROL: the unmutated committee-mode mint succeeds.
        bridge.mint(p, proof);
        assertEq(token.totalSupply(), 3 * SAT_SCALE);

        // NEGATIVE: the SAME committee-signed proof replayed against a
        // params struct claiming EVX_LC mode (a different, but known/enabled,
        // mode + verifier) must not mint.
        // GUARD: contracts/EthereumWBTXBridge.sol:mintDigest
        // — removing `params.proofMode` (and the per-mode verifier lookup it
        // drives) from the digest would let a committee-signed proof be
        // replayed under a different proof mode.
        EthereumWBTXBridge.MintParams memory mutated =
            _mintParamsCommittee(3, alice, keccak256("digest-proofmode-2"), 1);
        mutated.proofMode = bridge.PROOF_MODE_EVX_LC();
        bytes32 mutatedKey =
            registry.mintKey(mutated.sourceChainId, mutated.sourceTxid, mutated.sourceVout, mutated.proofMode);

        vm.expectRevert();
        bridge.mint(mutated, proof);
        assertEq(token.totalSupply(), 3 * SAT_SCALE);
        assertEq(uint8(registry.state(mutatedKey)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    function test_guardMutation_digestBinding_verifierAddress() public {
        // POSITIVE CONTROL: a mint authorized under the currently-installed
        // COMMITTEE verifier succeeds.
        EthereumWBTXBridge.MintParams memory p1 = _mintParamsCommittee(3, alice, keccak256("digest-verifieraddr-1"), 1);
        bridge.mint(p1, _committeeProof(bridge.mintDigest(p1), 2));
        uint256 supplyAfterFirst = token.totalSupply();
        assertEq(supplyAfterFirst, 3 * SAT_SCALE);

        // Sign a proof for a FRESH outpoint while the ORIGINAL committee
        // verifier is still installed (so the digest embeds ITS address).
        EthereumWBTXBridge.MintParams memory p2 = _mintParamsCommittee(3, alice, keccak256("digest-verifieraddr-2"), 1);
        bytes32 digestBeforeRotation = bridge.mintDigest(p2);
        bytes memory proofBeforeRotation = _committeeProof(digestBeforeRotation, 2);

        // Rotate to a FRESH committee verifier contract with the SAME signer
        // set/threshold (same trust, different address) — legal since no
        // mint is queued and no redeem is pending.
        address[] memory sameSigners = new address[](3);
        sameSigners[0] = vm.addr(committeePk1);
        sameSigners[1] = vm.addr(committeePk2);
        sameSigners[2] = vm.addr(committeePk3);
        _sortAddrs(sameSigners);
        EthereumWBTXCommitteeVerifier freshCommittee = new EthereumWBTXCommitteeVerifier(admin, 0, sameSigners, 2);
        // `PROOF_MODE_COMMITTEE()` is read into a local BEFORE `vm.prank` —
        // `vm.prank` arms only the SINGLE next external call, and evaluating
        // it inline as a `setVerifier` argument would itself be an external
        // staticcall on `bridge` that consumes the prank before `setVerifier`
        // ever runs as `admin`.
        bytes32 committeeModeForRotation = bridge.PROOF_MODE_COMMITTEE();
        vm.prank(admin);
        bridge.setVerifier(committeeModeForRotation, freshCommittee);

        bytes32 key2 = registry.mintKey(p2.sourceChainId, p2.sourceTxid, p2.sourceVout, p2.proofMode);

        // NEGATIVE: the OLD proof (authorized under the OLD verifier's
        // address) must not mint after rotation, even though the new
        // verifier has an IDENTICAL signer set.
        // GUARD: contracts/EthereumWBTXBridge.sol:mintDigest
        // — removing `address(verifiers[params.proofMode])` from the
        // abi.encode would let a proof authorized under the OLD verifier's
        // identity replay after rotation to a new verifier contract.
        vm.expectRevert();
        bridge.mint(p2, proofBeforeRotation);
        assertEq(token.totalSupply(), supplyAfterFirst);
        assertEq(uint8(registry.state(key2)), uint8(BTXOutpointRegistry.SourceState.None));
    }

    // =========================================================================
    // 4. P2MR DESTINATION
    // =========================================================================

    function test_guardMutation_p2mrDestination_legacyP2wpkhRejected() public {
        _fundAliceForRedeem(10, keccak256("p2mr-guard-p2wpkh-fund"));

        // P2WPKH: OP_0 PUSH20 <20-byte hash> — 22 bytes, secp256k1-keyed.
        bytes memory legacy = new bytes(22);
        legacy[0] = 0x00;
        legacy[1] = 0x14;
        for (uint256 i = 2; i < legacy.length; i++) {
            legacy[i] = bytes1(uint8(0xaa));
        }

        uint256 pendingBefore = bridge.pendingRedeemWbtx();

        // GUARD: contracts/BTXP2MRDestinationLib.sol:validate
        // (called from EthereumWBTXBridge.sol:requestRedeem) — deleting this
        // call would accept a legacy secp256k1 P2WPKH destination, defeating
        // the bridge's post-quantum redeem custody.
        vm.prank(alice);
        vm.expectRevert(EthereumWBTXBridge.BadDestination.selector);
        bridge.requestRedeem(1 * SAT_SCALE, legacy);
        assertEq(bridge.pendingRedeemWbtx(), pendingBefore);

        // POSITIVE CONTROL: a real P2MR destination succeeds.
        bytes memory p2mr = abi.encodePacked(bytes1(0x52), bytes1(0x20), keccak256("p2mr-guard-p2wpkh-dest"));
        vm.prank(alice);
        bridge.requestRedeem(1 * SAT_SCALE, p2mr);
        assertEq(bridge.pendingRedeemWbtx(), pendingBefore + 1 * SAT_SCALE);
    }

    function test_guardMutation_p2mrDestination_p2trRejected() public {
        _fundAliceForRedeem(10, keccak256("p2mr-guard-p2tr-fund"));

        // P2TR: OP_1 PUSH32 <32-byte x-only pubkey> — 34 bytes (same length
        // as a valid P2MR script), but Schnorr secp256k1, not post-quantum.
        bytes memory p2tr = new bytes(34);
        p2tr[0] = 0x51;
        p2tr[1] = 0x20;
        for (uint256 i = 2; i < p2tr.length; i++) {
            p2tr[i] = bytes1(uint8(0xaa));
        }

        uint256 pendingBefore = bridge.pendingRedeemWbtx();

        // GUARD: contracts/BTXP2MRDestinationLib.sol:validate
        // — the `if (uint8(dest[0]) != OP_2) return false;` line specifically;
        // deleting it would accept a same-length Schnorr P2TR script.
        vm.prank(alice);
        vm.expectRevert(EthereumWBTXBridge.BadDestination.selector);
        bridge.requestRedeem(1 * SAT_SCALE, p2tr);
        assertEq(bridge.pendingRedeemWbtx(), pendingBefore);

        bytes memory p2mr = abi.encodePacked(bytes1(0x52), bytes1(0x20), keccak256("p2mr-guard-p2tr-dest"));
        vm.prank(alice);
        bridge.requestRedeem(1 * SAT_SCALE, p2mr);
        assertEq(bridge.pendingRedeemWbtx(), pendingBefore + 1 * SAT_SCALE);
    }

    function test_guardMutation_p2mrDestination_wrongLengthRejected() public {
        _fundAliceForRedeem(10, keccak256("p2mr-guard-wronglen-fund"));

        // 34 bytes required; this is 33 (root truncated by one byte).
        bytes memory tooShort = new bytes(33);
        tooShort[0] = 0x52;
        tooShort[1] = 0x20;
        tooShort[32] = 0xaa;

        uint256 pendingBefore = bridge.pendingRedeemWbtx();

        // GUARD: contracts/BTXP2MRDestinationLib.sol:validate
        // — the `if (dest.length != P2MR_SPK_LEN) return false;` line
        // specifically; deleting it would accept a wrong-length script.
        vm.prank(alice);
        vm.expectRevert(EthereumWBTXBridge.BadDestination.selector);
        bridge.requestRedeem(1 * SAT_SCALE, tooShort);
        assertEq(bridge.pendingRedeemWbtx(), pendingBefore);

        bytes memory p2mr = abi.encodePacked(bytes1(0x52), bytes1(0x20), keccak256("p2mr-guard-wronglen-dest"));
        vm.prank(alice);
        bridge.requestRedeem(1 * SAT_SCALE, p2mr);
        assertEq(bridge.pendingRedeemWbtx(), pendingBefore + 1 * SAT_SCALE);
    }

    // =========================================================================
    // 5. REFUND-WINDOW MUTUAL EXCLUSION
    // =========================================================================

    function test_guardMutation_refundWindow_fulfillAfterWindowOpenReverts() public {
        _fundAliceForRedeem(20, keccak256("refund-guard-fund"));

        // POSITIVE CONTROL: fulfilling strictly BEFORE refundAfter succeeds.
        bytes memory destOk = abi.encodePacked(bytes1(0x52), bytes1(0x20), keccak256("refund-guard-dest-ok"));
        vm.prank(alice);
        uint256 redeemIdOk = bridge.requestRedeem(5 * SAT_SCALE, destOk);
        (bytes32 payoutTxidOk, uint32 voutOk, uint64 expiryOk, bytes32 modeOk, bytes memory proofOk) =
            _fulfillmentDigestAndProof(redeemIdOk, "refund-guard-payout-ok");
        bridge.fulfillRedeem(redeemIdOk, payoutTxidOk, voutOk, expiryOk, modeOk, proofOk);
        (,,,,,, bool fulfilledOk,) = bridge.redeems(redeemIdOk);
        assertTrue(fulfilledOk);

        // NEGATIVE: once the window opens (block.timestamp >= refundAfter),
        // fulfillment must be rejected — otherwise an off-chain relayer's
        // fulfillment could race the user's self-refund and double-pay
        // (once on Ethereum, once on BTX).
        bytes memory destLate = abi.encodePacked(bytes1(0x52), bytes1(0x20), keccak256("refund-guard-dest-late"));
        vm.prank(alice);
        uint256 redeemIdLate = bridge.requestRedeem(5 * SAT_SCALE, destLate);
        // Redeem{from,amountWbtx,amountSat,destinationHash,requestedAt,
        // refundAfter,fulfilled,refunded} — refundAfter is field index 5.
        (,,,,, uint64 refundAfter,,) = bridge.redeems(redeemIdLate);
        // Precompute the digest/proof BEFORE warping and BEFORE
        // `vm.expectRevert` — `redeemFulfillmentDigest` is itself an
        // external staticcall, so building it inline after `expectRevert`
        // would consume the armed revert before `fulfillRedeem` ever runs.
        (bytes32 payoutTxidLate, uint32 voutLate, uint64 expiryLate, bytes32 modeLate, bytes memory proofLate) =
            _fulfillmentDigestAndProof(redeemIdLate, "refund-guard-payout-late");
        vm.warp(refundAfter);

        uint256 bridgeBalanceBefore = token.balanceOf(address(bridge));

        // GUARD: contracts/EthereumWBTXBridge.sol:fulfillRedeem
        // — removing `if (block.timestamp >= redeemRecord.refundAfter) revert
        // RefundWindowOpen();` would let this late fulfillment through,
        // enabling a double-pay race with the user's refund.
        vm.expectRevert(EthereumWBTXBridge.RefundWindowOpen.selector);
        bridge.fulfillRedeem(redeemIdLate, payoutTxidLate, voutLate, expiryLate, modeLate, proofLate);

        assertEq(token.balanceOf(address(bridge)), bridgeBalanceBefore);
        (,,,,,, bool fulfilledLate, bool refundedLate) = bridge.redeems(redeemIdLate);
        assertFalse(fulfilledLate);
        assertFalse(refundedLate);
    }

    // =========================================================================
    // 6. CLASS PINNING
    // =========================================================================

    function test_guardMutation_classPinning_wrongClassVerifierRejected() public {
        bytes32 committeeMode = bridge.PROOF_MODE_COMMITTEE();

        // NEGATIVE: an EVX_LC-class verifier cannot be installed into the
        // COMMITTEE slot.
        // GUARD: contracts/EthereumWBTXBridge.sol:_assertVerifierClass
        // — removing `if (actual != required) revert WrongVerifierClass();`
        // would let a wrong-class contract secure a mode it was never
        // designed to secure.
        vm.prank(admin);
        vm.expectRevert(EthereumWBTXBridge.WrongVerifierClass.selector);
        bridge.setVerifier(committeeMode, evxVerifier);
        assertEq(address(bridge.verifiers(committeeMode)), address(committeeVerifier));

        // POSITIVE CONTROL: a correct-class (COMMITTEE) verifier IS accepted.
        address[] memory freshSigners = new address[](3);
        freshSigners[0] = vm.addr(0xCAFE1);
        freshSigners[1] = vm.addr(0xCAFE2);
        freshSigners[2] = vm.addr(0xCAFE3);
        _sortAddrs(freshSigners);
        EthereumWBTXCommitteeVerifier freshCommittee = new EthereumWBTXCommitteeVerifier(admin, 0, freshSigners, 2);
        vm.prank(admin);
        bridge.setVerifier(committeeMode, freshCommittee);
        assertEq(address(bridge.verifiers(committeeMode)), address(freshCommittee));
    }

    // =========================================================================
    // 7. DUST FLOOR
    // =========================================================================

    function test_guardMutation_dustFloor_belowMinRedeemSatRejected() public {
        _fundAliceForRedeem(100, keccak256("dust-guard-fund"));

        vm.prank(admin);
        bridge.setMinRedeemSat(5);

        uint256 pendingBefore = bridge.pendingRedeemWbtx();
        bytes memory destBelow = abi.encodePacked(bytes1(0x52), bytes1(0x20), keccak256("dust-guard-dest-below"));

        // GUARD: contracts/EthereumWBTXBridge.sol:requestRedeem
        // — removing `if (sat < minRedeemSat) revert DustAmount();` would let
        // an uneconomical (dust) redeem escrow through.
        vm.prank(alice);
        vm.expectRevert(EthereumWBTXBridge.DustAmount.selector);
        bridge.requestRedeem(4 * SAT_SCALE, destBelow);
        assertEq(bridge.pendingRedeemWbtx(), pendingBefore);

        // POSITIVE CONTROL: an amount AT the floor succeeds.
        bytes memory destAtFloor = abi.encodePacked(bytes1(0x52), bytes1(0x20), keccak256("dust-guard-dest-at-floor"));
        vm.prank(alice);
        bridge.requestRedeem(5 * SAT_SCALE, destAtFloor);
        assertEq(bridge.pendingRedeemWbtx(), pendingBefore + 5 * SAT_SCALE);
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

    /// @dev Solidity memory-to-memory struct assignment (`b = a;`) creates a
    ///      REFERENCE/alias, not an independent copy — mutating a field on
    ///      the "copy" would silently mutate the original too. This makes a
    ///      genuinely independent copy so a test can mutate exactly one field
    ///      of `mutated` without corrupting `p`.
    function _cloneParams(EthereumWBTXBridge.MintParams memory p)
        internal
        pure
        returns (EthereumWBTXBridge.MintParams memory c)
    {
        c = EthereumWBTXBridge.MintParams({
            sourceChainId: p.sourceChainId,
            sourceTxid: p.sourceTxid,
            sourceVout: p.sourceVout,
            to: p.to,
            amountSat: p.amountSat,
            expiry: p.expiry,
            destinationChainId: p.destinationChainId,
            proofMode: p.proofMode
        });
    }

    /// @dev Asserts that `committeeVerifier.verifyMint(digest, proof)` does
    ///      NOT positively verify — either by returning `false` (no real
    ///      signer recovered) or by reverting (e.g. `NotOrdered`, when the
    ///      addresses recovered against the wrong digest happen to be
    ///      out-of-order). Recovering real signatures against a digest they
    ///      were never signed over yields effectively random recovered
    ///      addresses, so both outcomes are equally valid "does not verify"
    ///      evidence.
    function _assertVerifyMintFailsClosed(bytes32 digest, bytes memory proof) internal view {
        try committeeVerifier.verifyMint(digest, proof) returns (bool ok) {
            assertFalse(ok);
        } catch {
            // Reverting is also an acceptable fail-closed outcome.
        }
    }

    function _mintCommittee(uint64 amountSat, address to, bytes32 txid, uint32 vout) internal {
        EthereumWBTXBridge.MintParams memory p = _mintParamsCommittee(amountSat, to, txid, vout);
        bridge.mint(p, _committeeProof(bridge.mintDigest(p), 2));
    }

    /// @dev Mints `amountSat` of committee-mode wBTX to alice and approves the
    ///      bridge for `requestRedeem`, for tests that only exercise the
    ///      redeem side.
    function _fundAliceForRedeem(uint64 amountSat, bytes32 fixtureTxid) internal {
        _mintCommittee(amountSat, alice, fixtureTxid, 0);
        vm.prank(alice);
        token.approve(address(bridge), type(uint256).max);
    }

    /// @dev Computes the redeem-fulfillment digest and a valid committee
    ///      proof WITHOUT calling `fulfillRedeem`, so callers can arm
    ///      `vm.expectRevert`/`vm.warp` around the actual `fulfillRedeem`
    ///      call without an intervening external call consuming it.
    function _fulfillmentDigestAndProof(uint256 redeemId, bytes memory payoutSalt)
        internal
        view
        returns (bytes32 payoutTxid, uint32 vout, uint64 expiry, bytes32 proofMode, bytes memory proof)
    {
        payoutTxid = keccak256(payoutSalt);
        vout = 0;
        expiry = uint64(block.timestamp + 1 days);
        proofMode = bridge.PROOF_MODE_COMMITTEE();
        bytes32 digest = bridge.redeemFulfillmentDigest(redeemId, payoutTxid, vout, expiry, proofMode);
        proof = _committeeProof(digest, 2);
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

    function _validatorProof(bytes32 digest, uint256 n) internal view returns (bytes[] memory sigs) {
        sigs = new bytes[](n);
        for (uint256 i = 0; i < n; i++) {
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(validatorPks[i], digest);
            sigs[i] = abi.encodePacked(r, s, v);
        }
    }

    function _validatorSet(uint256 n) internal pure returns (uint256[] memory sortedPks, address[] memory sortedAddrs) {
        sortedPks = new uint256[](n);
        sortedAddrs = new address[](n);
        for (uint256 i = 0; i < n; i++) {
            sortedPks[i] = uint256(keccak256(abi.encode("guard-mutation-validator", i)));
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
